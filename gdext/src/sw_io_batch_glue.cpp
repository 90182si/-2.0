#include "sw_io_batch_glue.h"

#include <godot_cpp/core/class_db.hpp>

#include <algorithm>
#include <cstring>

using namespace godot;

void SWIoBatchGlue::_bind_methods() {
	ClassDB::bind_method(D_METHOD("setup", "tables"), &SWIoBatchGlue::setup);
	ClassDB::bind_method(D_METHOD("tick_group", "planes", "steadies"), &SWIoBatchGlue::tick_group);
	ClassDB::bind_method(D_METHOD("tick_beat", "args"), &SWIoBatchGlue::tick_beat);
	ClassDB::bind_method(D_METHOD("extract_outputs", "args"), &SWIoBatchGlue::extract_outputs);
	ClassDB::bind_method(D_METHOD("is_ready"), &SWIoBatchGlue::is_ready);
}

static void _to_vec_i32(const Variant &p_v, std::vector<int32_t> &r_out) {
	const PackedInt32Array a = PackedInt32Array(p_v);
	const int32_t n = a.size();
	r_out.resize(n > 0 ? (size_t)n : 0);
	if (n > 0) {
		const int32_t *src = a.ptr();
		for (int32_t i = 0; i < n; ++i) {
			r_out[(size_t)i] = src[i];
		}
	}
}

static void _to_vec_u8(const Variant &p_v, std::vector<uint8_t> &r_out) {
	const PackedByteArray a = PackedByteArray(p_v);
	const int32_t n = a.size();
	r_out.resize(n > 0 ? (size_t)n : 0);
	if (n > 0) {
		const uint8_t *src = a.ptr();
		for (int32_t i = 0; i < n; ++i) {
			r_out[(size_t)i] = src[i];
		}
	}
}

int32_t SWIoBatchGlue::reg_count_at(int32_t p_i) const {
	if (p_i < 0 || p_i >= (int32_t)evals.size()) {
		return 0;
	}
	return evals[(size_t)p_i]->get_reg_count();
}

bool SWIoBatchGlue::setup(Array p_tables) {
	ready = false;
	if (p_tables.size() < 4) {
		ERR_PRINT("SWIoBatchGlue.setup: tables 至少需要 4 项");
		return false;
	}
	const Array ev = p_tables[0];
	const int32_t sub_count = (int32_t)ev.size();
	if (sub_count <= 0) {
		return false;
	}
	evals.clear();
	evals.resize((size_t)sub_count);
	for (int32_t i = 0; i < sub_count; ++i) {
		SWBitBatchEval *e = Object::cast_to<SWBitBatchEval>(static_cast<Object *>(ev[i]));
		if (e == nullptr || !e->is_ready() || !e->regs_ready()) {
			ERR_PRINT("SWIoBatchGlue.setup: 子电路求值器没就绪");
			return false;
		}
		evals[(size_t)i] = Ref<SWBitBatchEval>(e);
	}
	_to_vec_i32(p_tables[1], slot_counts);
	_to_vec_u8(p_tables[2], cascade);
	_to_vec_u8(p_tables[3], loop);
	if ((int32_t)slot_counts.size() != sub_count ||
			(int32_t)cascade.size() != sub_count ||
			(int32_t)loop.size() != sub_count) {
		ERR_PRINT("SWIoBatchGlue.setup: slot_counts/cascade/loop 长度与子电路数不符");
		return false;
	}
	for (int32_t i = 0; i < sub_count; ++i) {
		if (slot_counts[(size_t)i] <= 0) {
			return false;
		}
	}
	ready = true;
	return true;
}

void SWIoBatchGlue::_tick_all(int64_t *const *p64, uint8_t *const *p8, int32_t p_w,
		const uint8_t *p_steady, int32_t p_steady_n) {
	const int32_t subs = (int32_t)evals.size();
	auto is_steady = [&](int32_t sub) -> bool {
		return p_steady != nullptr && sub >= 0 && sub < p_steady_n && p_steady[sub] != 0;
	};
	auto tick_one = [&](int32_t i) -> bool {
		return evals[(size_t)i]->tick_raw(
				p64[(size_t)i * 6 + 0], p64[(size_t)i * 6 + 1], p64[(size_t)i * 6 + 2],
				p64[(size_t)i * 6 + 3], p64[(size_t)i * 6 + 4], p64[(size_t)i * 6 + 5],
				p8[(size_t)i * 3 + 0], p8[(size_t)i * 3 + 1], p8[(size_t)i * 3 + 2],
				p_w, slot_counts[(size_t)i], is_steady(i));
	};

	// 逐子电路：先整拍一次，再按 SWIoBatch.tick() 同序做级联 / 环收敛。
	// 级联确认轮可以省：tick 是确定性且幂等的（Q 不变 → 重跑必然同一结果），
	// 首轮 Q 没翻时再跑一轮只会得到相同 buf/reg_q，GDScript 版也会立即 break。
	for (int32_t i = 0; i < subs; ++i) {
		const bool q_ch = tick_one(i);
		const int32_t rn = evals[(size_t)i]->get_reg_count();
		const int32_t sc = slot_counts[(size_t)i];
		int64_t *reg_q = p64[(size_t)i * 6 + 2];
		int64_t *buf = p64[(size_t)i * 6 + 0];
		if (cascade[(size_t)i] != 0 && rn > 0 && q_ch) {
			const size_t rnw = (size_t)rn * (size_t)p_w;
			reg_snap.resize(rnw);
			for (int32_t it = 0; it < 12; ++it) {
				std::memcpy(reg_snap.data(), reg_q, rnw * sizeof(int64_t));
				tick_one(i);
				if (std::memcmp(reg_snap.data(), reg_q, rnw * sizeof(int64_t)) == 0) {
					break;
				}
			}
		}
		if (loop[(size_t)i] != 0) {
			const size_t scw = (size_t)sc * (size_t)p_w;
			buf_snap.resize(scw);
			for (int32_t li = 0; li < 6; ++li) {
				std::memcpy(buf_snap.data(), buf, scw * sizeof(int64_t));
				tick_one(i);
				if (std::memcmp(buf_snap.data(), buf, scw * sizeof(int64_t)) == 0) {
					break;
				}
			}
		}
	}
}

// 按值收 9*subs 张平面 + 校验尺寸，通过后 detach 全部 ptrw。
// 返回 false = 任一尺寸不符（调用方直接返回 fail，让 GDScript 走逐台兜底）。
// tick_group 与 tick_beat 共用：两条入口的校验与 detach 时序完全一致。
bool SWIoBatchGlue::_collect_planes(Array p_planes, std::vector<PackedInt64Array> &r_a64,
		std::vector<PackedByteArray> &r_a8, std::vector<int64_t *> &r_p64,
		std::vector<uint8_t *> &r_p8, int32_t &r_w) {
	const int32_t subs = (int32_t)evals.size();
	r_a64.assign((size_t)subs * 6, PackedInt64Array());
	r_a8.assign((size_t)subs * 3, PackedByteArray());
	r_p64.assign((size_t)subs * 6, nullptr);
	r_p8.assign((size_t)subs * 3, nullptr);
	int32_t w = 0;
	for (int32_t i = 0; i < subs; ++i) {
		const int32_t sc = slot_counts[(size_t)i];
		const int64_t base = (int64_t)i * 9;
		for (int32_t j = 0; j < 6; ++j) {
			r_a64[(size_t)i * 6 + (size_t)j] = PackedInt64Array(p_planes[base + j]);
		}
		for (int32_t j = 0; j < 3; ++j) {
			r_a8[(size_t)i * 3 + (size_t)j] = PackedByteArray(p_planes[base + 6 + j]);
		}
		const PackedInt64Array &buf = r_a64[(size_t)i * 6];
		if (buf.size() < sc || (buf.size() % sc) != 0) {
			return false;
		}
		const int32_t wi = (int32_t)(buf.size() / sc);
		if (wi <= 0 || (w > 0 && wi != w)) {
			return false;
		}
		w = wi;
		const int32_t rn = evals[(size_t)i]->get_reg_count();
		for (int32_t j = 1; j <= 4; ++j) {
			if (r_a64[(size_t)i * 6 + (size_t)j].size() < rn * w) {
				return false;
			}
		}
		if (r_a64[(size_t)i * 6 + 5].size() < sc * w) {
			return false;
		}
		for (int32_t j = 0; j < 3; ++j) {
			if (r_a8[(size_t)i * 3 + (size_t)j].size() < w) {
				return false;
			}
		}
		if (!evals[(size_t)i]->is_ready() || !evals[(size_t)i]->regs_ready()) {
			return false;
		}
	}
	// 校验过才 detach：每张平面一次 COW，整拍只此一次
	for (size_t i = 0; i < r_a64.size(); ++i) {
		r_p64[i] = r_a64[i].ptrw();
	}
	for (size_t i = 0; i < r_a8.size(); ++i) {
		r_p8[i] = r_a8[i].ptrw();
	}
	r_w = w;
	return true;
}

Array SWIoBatchGlue::tick_group(Array p_planes, PackedByteArray p_steadies) {
	Array fail;
	fail.push_back(false);
	const int32_t subs = (int32_t)evals.size();
	if (!ready || subs <= 0 || p_planes.size() < (int64_t)subs * 9) {
		return fail;
	}

	// 先按值收所有平面（引用计数 +1），任何 ptrw 之前完成尺寸校验。
	std::vector<PackedInt64Array> a64;
	std::vector<PackedByteArray> a8;
	std::vector<int64_t *> p64;
	std::vector<uint8_t *> p8;
	int32_t w = 0;
	if (!_collect_planes(p_planes, a64, a8, p64, p8, w)) {
		return fail;
	}
	const int32_t steady_n = p_steadies.size();
	_tick_all(p64.data(), p8.data(), w, steady_n > 0 ? p_steadies.ptr() : nullptr, steady_n);

	Array out;
	out.resize(1 + (int64_t)subs * 9);
	out[0] = true;
	for (int32_t i = 0; i < subs; ++i) {
		for (int32_t j = 0; j < 6; ++j) {
			out[1 + (int64_t)i * 9 + j] = a64[(size_t)i * 6 + (size_t)j];
		}
		for (int32_t j = 0; j < 3; ++j) {
			out[1 + (int64_t)i * 9 + 6 + j] = a8[(size_t)i * 3 + (size_t)j];
		}
	}
	return out;
}

Array SWIoBatchGlue::tick_beat(Array p_args) {
	Array fail;
	fail.push_back(false);
	const int32_t subs = (int32_t)evals.size();
	if (!ready || subs <= 0 || p_args.size() < 7) {
		return fail;
	}
	Array planes = p_args[0];
	if (planes.size() < (int64_t)subs * 9) {
		return fail;
	}
	const PackedByteArray steadies = PackedByteArray(p_args[1]);
	const PackedInt32Array offs = PackedInt32Array(p_args[2]);
	const PackedInt32Array pairs = PackedInt32Array(p_args[3]);
	const PackedInt32Array ebit = PackedInt32Array(p_args[4]);
	const PackedByteArray eled = PackedByteArray(p_args[5]);
	const int32_t clk_lv = (int32_t)(int64_t)p_args[6];
	const int32_t n = ebit.size();
	if (offs.size() < 8 || n <= 0) {
		return fail;
	}
	if (eled.size() < n) {
		return fail;
	}
	if (offs[0] < 0 || offs[7] > pairs.size()) {
		return fail;
	}
	// 段起点必须单调不减，否则下面 [b0,b1) 会反向越界
	for (int32_t k = 1; k < 8; ++k) {
		if (offs[k] < offs[k - 1]) {
			return fail;
		}
	}
	for (int32_t i = 0; i < n; ++i) {
		if (ebit[i] < 0) {
			return fail;
		}
	}

	std::vector<PackedInt64Array> a64;
	std::vector<PackedByteArray> a8;
	std::vector<int64_t *> p64;
	std::vector<uint8_t *> p8;
	int32_t w = 0;
	if (!_collect_planes(planes, a64, a8, p64, p8, w)) {
		return fail;
	}
	const int32_t *pr = pairs.ptr();
	const int32_t *ob = offs.ptr();
	const int32_t *eb = ebit.ptr();
	const uint8_t *el = eled.ptr();

	// 名字段 → 写一位：与 SWIoBatch.write_level 同语义（段内每个 (sub,base) 都写）；
	// 平面里本台那一位就是唯一真相，不做 _lvl 缓存早退 —— 无条件写值不变时零开销。
	auto write_named = [&](int32_t name_idx, int32_t bit, int32_t v) {
		const int32_t wi = bit >> 6;
		const int32_t sh = bit & 63;
		const int64_t m = (int64_t)1 << sh;
		const int32_t b0 = ob[name_idx];
		const int32_t b1 = ob[name_idx + 1];
		for (int32_t k = b0; k + 1 < b1; k += 2) {
			const int32_t sub = pr[k];
			if (sub < 0 || sub >= subs) {
				continue;
			}
			const int32_t o = pr[k + 1] + wi;
			if (o < 0 || o >= slot_counts[(size_t)sub] * w) {
				continue;
			}
			int64_t *buf = p64[(size_t)sub * 6];
			if (v != 0) {
				buf[o] |= m;
			} else {
				buf[o] &= ~m;
			}
		}
	};
	// 名字段 → 读一位：与 SWIoBatch.read_level 同语义（段内任一为 1 即 1）
	auto read_named = [&](int32_t name_idx, int32_t bit) -> int32_t {
		const int32_t wi = bit >> 6;
		const int32_t sh = bit & 63;
		const int32_t b0 = ob[name_idx];
		const int32_t b1 = ob[name_idx + 1];
		for (int32_t k = b0; k + 1 < b1; k += 2) {
			const int32_t sub = pr[k];
			if (sub < 0 || sub >= subs) {
				continue;
			}
			const int32_t o = pr[k + 1] + wi;
			if (o < 0 || o >= slot_counts[(size_t)sub] * w) {
				continue;
			}
			const int64_t *buf = p64[(size_t)sub * 6];
			if (((buf[o] >> sh) & 1) != 0) {
				return 1;
			}
		}
		return 0;
	};

	// ① clk：全部台写同电平（等价 p1 的 b.set_input("clk", 1) / io_low 的 0）
	for (int32_t i = 0; i < n; ++i) {
		write_named(0, eb[i], clk_lv);
	}
	// ② 求值（级联/环收敛与 tick_group 同一份实现）
	const int32_t steady_n = steadies.size();
	_tick_all(p64.data(), p8.data(), w, steady_n > 0 ? steadies.ptr() : nullptr, steady_n);

	PackedInt32Array ret;
	ret.resize((int64_t)n * 2);
	int32_t *rp = ret.ptrw();
	// ③ 读输出：data_out 全部台都要（右邻推格要读），color 只 LED 台算
	for (int32_t i = 0; i < n; ++i) {
		const int32_t bit = eb[i];
		rp[(size_t)i * 2 + 1] = read_named(1, bit);
		if (el[i] != 0) {
			const int32_t l0 = read_named(2, bit);
			const int32_t l1 = read_named(3, bit);
			const int32_t l2 = read_named(4, bit);
			const int32_t b3 = l0 | (l1 << 1) | (l2 << 2);
			// 与 ACTIONS.led_color_index 同序：位 0→色分量 2，位 1→分量 1，位 2→分量 0
			rp[(size_t)i * 2 + 0] = ((b3 & 1) << 2) | (b3 & 2) | ((b3 & 4) >> 2);
		} else {
			rp[(size_t)i * 2 + 0] = -1;
		}
	}

	Array out;
	out.resize(2 + (int64_t)subs * 9);
	out[0] = true;
	out[1] = ret;
	for (int32_t i = 0; i < subs; ++i) {
		for (int32_t j = 0; j < 6; ++j) {
			out[2 + (int64_t)i * 9 + j] = a64[(size_t)i * 6 + (size_t)j];
		}
		for (int32_t j = 0; j < 3; ++j) {
			out[2 + (int64_t)i * 9 + 6 + j] = a8[(size_t)i * 3 + (size_t)j];
		}
	}
	return out;
}

PackedInt32Array SWIoBatchGlue::extract_outputs(Array p_args) {
	PackedInt32Array out;
	if (p_args.size() < 3) {
		return out;
	}
	const PackedInt64Array masks = PackedInt64Array(p_args[0]);
	const PackedInt32Array bits = PackedInt32Array(p_args[1]);
	const int32_t n = (int32_t)p_args[2];
	if (masks.size() < 4 || n <= 0 || n > bits.size()) {
		return out;
	}
	const int64_t *m = masks.ptr();
	const int32_t *b = bits.ptr();
	const int64_t m0 = m[0], m1 = m[1], m2 = m[2], md = m[3];
	out.resize((int64_t)n * 2);
	int32_t *dst = out.ptrw();
	for (int32_t i = 0; i < n; ++i) {
		const int32_t bit = b[i];
		int32_t color = 0;
		int32_t data = 0;
		if (bit >= 0 && bit < 64) {
			const int32_t sh = bit;
			const int32_t l0 = (int32_t)((m0 >> sh) & 1);
			const int32_t l1 = (int32_t)((m1 >> sh) & 1);
			const int32_t l2 = (int32_t)((m2 >> sh) & 1);
			const int32_t b3 = l0 | (l1 << 1) | (l2 << 2);
			color = ((b3 & 1) << 2) | (b3 & 2) | ((b3 & 4) >> 2);
			data = (int32_t)((md >> sh) & 1);
		}
		dst[(size_t)i * 2] = color;
		dst[(size_t)i * 2 + 1] = data;
	}
	return out;
}