#include "sw_bit_batch_glue.h"

#include <godot_cpp/core/class_db.hpp>

#include <algorithm>

using namespace godot;

void SWBitBatchGlue::_bind_methods() {
	ClassDB::bind_method(D_METHOD("setup", "tables"), &SWBitBatchGlue::setup);
	ClassDB::bind_method(D_METHOD("transpose_dir", "bufs", "n"), &SWBitBatchGlue::transpose_dir);
	ClassDB::bind_method(D_METHOD("step_high", "planes", "codes", "n", "steadies"), &SWBitBatchGlue::step_high);
	ClassDB::bind_method(D_METHOD("is_ready"), &SWBitBatchGlue::is_ready);
}

static void _to_vec(const Variant &p_v, std::vector<int32_t> &r_out) {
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

bool SWBitBatchGlue::setup(Array p_tables) {
	ready = false;
	if (p_tables.size() < 10) {
		ERR_PRINT("SWBitBatchGlue.setup: tables 至少需要 10 项");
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
		// 与 SWRobotBeat::setup 相同的 Object* 转换写法（多 packed array 形参坏栈）
		SWBitBatchEval *e = Object::cast_to<SWBitBatchEval>(static_cast<Object *>(ev[i]));
		if (e == nullptr || !e->is_ready() || !e->regs_ready()) {
			ERR_PRINT("SWBitBatchGlue.setup: 子电路求值器没就绪");
			return false;
		}
		evals[(size_t)i] = Ref<SWBitBatchEval>(e);
	}
	_to_vec(p_tables[1], slot_counts);
	if ((int32_t)slot_counts.size() != sub_count) {
		ERR_PRINT("SWBitBatchGlue.setup: slot_counts 长度与子电路数不符");
		return false;
	}
	for (int32_t i = 0; i < sub_count; ++i) {
		if (slot_counts[(size_t)i] <= 0) {
			return false;
		}
	}
	_to_vec(p_tables[2], res_offs);
	_to_vec(p_tables[3], res_pairs);
	_to_vec(p_tables[4], clk_pairs);
	_to_vec(p_tables[5], dir_offs);
	_to_vec(p_tables[6], dir_pairs);
	_to_vec(p_tables[7], act_offs);
	_to_vec(p_tables[8], act_pairs);
	bit_base = (int32_t)p_tables[9];
	if (res_offs.size() < 2 || dir_offs.size() < 2 || act_offs.size() < 2) {
		return false;
	}
	ready = true;
	return true;
}

// 位平面 -> 每台一个 int：第 j 位 = 第 j 个名字的任一目标 slot 为 1。
// 与 GDScript 版 _transpose 的慢路径逐位一致（快路径只是把 3x1 的情况展开成词级）。
PackedInt32Array SWBitBatchGlue::make_masks(const std::vector<const int64_t *> &p_bufs,
		const std::vector<int32_t> &p_offs, const std::vector<int32_t> &p_pairs,
		int32_t p_words, int32_t p_n) {
	PackedInt32Array out;
	if (p_n <= 0 || p_words <= 0) {
		return out;
	}
	out.resize(p_n);
	int32_t *dst = out.ptrw();
	const int32_t names = (int32_t)p_offs.size() - 1;
	const int32_t subs = (int32_t)p_bufs.size();
	const int32_t pair_n = (int32_t)p_pairs.size();
	for (int32_t k = 0; k < p_n; ++k) {
		const int32_t o = k >> 6;
		const int32_t sh = k & 63;
		const int64_t bit = (int64_t)(1ULL << sh);
		int32_t mask = 0;
		for (int32_t j = 0; j < names; ++j) {
			const int32_t from = p_offs[(size_t)j];
			const int32_t to = p_offs[(size_t)j + 1];
			if (from < 0 || to > pair_n) {
				continue;
			}
			for (int32_t p = from; p + 1 < to; p += 2) {
				const int32_t sub = p_pairs[(size_t)p];
				const int32_t slot = p_pairs[(size_t)p + 1];
				if (sub < 0 || sub >= subs || p_bufs[(size_t)sub] == nullptr) {
					continue;
				}
				if (slot < 0 || slot >= slot_counts[(size_t)sub]) {
					continue;
				}
				if ((p_bufs[(size_t)sub][slot * p_words + o] & bit) != 0) {
					mask |= 1 << j;
					break;
				}
			}
		}
		dst[k] = mask;
	}
	return out;
}

PackedInt32Array SWBitBatchGlue::transpose_dir(Array p_bufs, int32_t p_n) {
	if (!ready || p_n <= 0 || p_bufs.size() < (int64_t)evals.size()) {
		return PackedInt32Array();
	}
	std::vector<PackedInt64Array> keep((size_t)evals.size());
	std::vector<const int64_t *> ptrs((size_t)evals.size(), nullptr);
	int32_t w = 0;
	for (size_t i = 0; i < evals.size(); ++i) {
		keep[i] = PackedInt64Array(p_bufs[(int64_t)i]);
		const int32_t sc = slot_counts[i];
		if (sc <= 0 || keep[i].size() < sc) {
			return PackedInt32Array();
		}
		const int32_t wi = keep[i].size() / sc;
		if (wi <= 0 || (w > 0 && wi != w)) {
			return PackedInt32Array();
		}
		w = wi;
		ptrs[i] = keep[i].ptr();   // 只读：不触发 COW detach
	}
	return make_masks(ptrs, dir_offs, dir_pairs, w, p_n);
}

Array SWBitBatchGlue::step_high(Array p_planes, PackedInt32Array p_codes,
		int32_t p_n, PackedByteArray p_steadies) {
	Array fail;
	fail.push_back(false);
	const int32_t subs = (int32_t)evals.size();
	if (!ready || subs <= 0 || p_n < 0 || p_planes.size() < (int64_t)subs * 9) {
		return fail;
	}

	// 先把所有平面按值收进来（引用计数 +1），任何 ptrw 之前完成尺寸校验。
	std::vector<PackedInt64Array> a64((size_t)subs * 6);  // buf/d_snap/reg_q/reg_clk/reg_valid/_wsnap
	std::vector<PackedByteArray> a8((size_t)subs * 3);   // _wact/_wdirty/_wchg
	std::vector<int64_t *> p64((size_t)subs * 6, nullptr);
	std::vector<uint8_t *> p8((size_t)subs * 3, nullptr);
	int32_t w = 0;
	for (int32_t i = 0; i < subs; ++i) {
		const int32_t sc = slot_counts[(size_t)i];
		const int64_t base = (int64_t)i * 9;
		for (int32_t j = 0; j < 6; ++j) {
			a64[(size_t)i * 6 + (size_t)j] = PackedInt64Array(p_planes[base + j]);
		}
		for (int32_t j = 0; j < 3; ++j) {
			a8[(size_t)i * 3 + (size_t)j] = PackedByteArray(p_planes[base + 6 + j]);
		}
		const PackedInt64Array &buf = a64[(size_t)i * 6];
		if (buf.size() < sc || (buf.size() % sc) != 0) {
			return fail;
		}
		const int32_t wi = buf.size() / sc;
		if (wi <= 0 || (w > 0 && wi != w)) {
			return fail;
		}
		w = wi;
		// 其余平面尺寸：GDScript 侧分配时是 reg_count*w（无寄存器的子电路是 0）、
		// slot_count*w / w。tick_raw 不做边界检查，调用前必须挡住脏数据。
		const int32_t rn = evals[(size_t)i]->get_reg_count();
		for (int32_t j = 1; j <= 4; ++j) {
			if (a64[(size_t)i * 6 + (size_t)j].size() < rn * w) {
				return fail;
			}
		}
		if (a64[(size_t)i * 6 + 5].size() < sc * w) {
			return fail;
		}
		for (int32_t j = 0; j < 3; ++j) {
			if (a8[(size_t)i * 3 + (size_t)j].size() < w) {
				return fail;
			}
		}
		if (!evals[(size_t)i]->is_ready() || !evals[(size_t)i]->regs_ready()) {
			return fail;
		}
	}
	// 校验过才 detach：每张平面一次 COW，整拍只此一次
	for (size_t i = 0; i < a64.size(); ++i) {
		p64[i] = a64[i].ptrw();
	}
	for (size_t i = 0; i < a8.size(); ++i) {
		p8[i] = a8[i].ptrw();
	}
	const int32_t steady_n = p_steadies.size();
	auto is_steady = [&](int32_t sub) -> bool {
		return sub >= 0 && sub < steady_n && p_steadies[sub] != 0;
	};
	auto buf_of = [&](int32_t sub) -> int64_t * {
		return p64[(size_t)sub * 6];
	};

	// ---- 1) flush_res_codes：每台 8 位检测码先摊成「每个 res 名字 w 个字」的临时平面 ----
	const int32_t names = (int32_t)res_offs.size() - 1;
	res_tmp.assign((size_t)names * (size_t)w, 0);
	const int32_t code_n = std::min((int32_t)p_codes.size(), p_n);
	const int32_t *codes = p_codes.ptr();
	const int32_t pair_n = (int32_t)res_pairs.size();
	if (code_n > 0 && codes != nullptr) {
		for (int32_t b = 0; b < code_n; ++b) {
			const int32_t c = codes[b];
			if (c == 0) {
				continue;   // 大多数机器人前方空地，整台跳过 8 次位判断
			}
			const int32_t o = b >> 6;
			const int64_t m = (int64_t)(1ULL << (b & 63));
			for (int32_t i = 0; i < names; ++i) {
				const int32_t shift = bit_base - i;
				if (shift < 0 || shift > 31) {
					continue;
				}
				if (((c >> shift) & 1) != 0) {
					res_tmp[(size_t)i * (size_t)w + (size_t)o] |= m;
				}
			}
		}
	}
	// 整字拷进各子电路平面；直写绕过了 write_slot_bit，真变了才补记脏
	for (int32_t i = 0; i < names; ++i) {
		const int32_t from = res_offs[(size_t)i];
		const int32_t to = res_offs[(size_t)i + 1];
		if (from < 0 || to > pair_n) {
			continue;
		}
		for (int32_t p = from; p + 1 < to; p += 2) {
			const int32_t sub = res_pairs[(size_t)p];
			const int32_t slot = res_pairs[(size_t)p + 1];
			if (sub < 0 || sub >= subs || slot < 0 || slot >= slot_counts[(size_t)sub]) {
				continue;
			}
			int64_t *dst = buf_of(sub) + slot * w;
			uint8_t *wact = p8[(size_t)sub * 3];
			uint8_t *wdirty = p8[(size_t)sub * 3 + 1];
			const bool steady = is_steady(sub);
			for (int32_t x = 0; x < w; ++x) {
				const int64_t nv = res_tmp[(size_t)i * (size_t)w + (size_t)x];
				if (steady && dst[x] != nv) {
					wdirty[x] = 1;
					wact[x] = 1;
				}
				dst[x] = nv;
			}
		}
	}

	// ---- 2) clk 填充：整组同值，clk 写不记脏（全局每拍都翻）----
	auto fill_clk = [&](int64_t v) {
		const int32_t cn = (int32_t)clk_pairs.size();
		for (int32_t p = 0; p + 1 < cn; p += 2) {
			const int32_t sub = clk_pairs[(size_t)p];
			const int32_t slot = clk_pairs[(size_t)p + 1];
			if (sub < 0 || sub >= subs || slot < 0 || slot >= slot_counts[(size_t)sub]) {
				continue;
			}
			int64_t *dst = buf_of(sub) + slot * w;
			for (int32_t x = 0; x < w; ++x) {
				dst[x] = v;
			}
		}
	};
	auto tick_all = [&]() {
		for (int32_t i = 0; i < subs; ++i) {
			evals[(size_t)i]->tick_raw(
					p64[(size_t)i * 6 + 0], p64[(size_t)i * 6 + 1], p64[(size_t)i * 6 + 2],
					p64[(size_t)i * 6 + 3], p64[(size_t)i * 6 + 4], p64[(size_t)i * 6 + 5],
					p8[(size_t)i * 3 + 0], p8[(size_t)i * 3 + 1], p8[(size_t)i * 3 + 2],
					w, slot_counts[(size_t)i], is_steady(i));
		}
	};
	fill_clk(0);
	tick_all();
	fill_clk(-1);
	tick_all();

	// ---- 3) 动作位图：拍末 buf 转置成「每台一个 int」----
	std::vector<const int64_t *> buf_ptrs((size_t)subs, nullptr);
	for (int32_t i = 0; i < subs; ++i) {
		buf_ptrs[(size_t)i] = p64[(size_t)i * 6];
	}
	PackedInt32Array act_masks = make_masks(buf_ptrs, act_offs, act_pairs, w, p_n);

	Array out;
	out.resize(2 + (int64_t)subs * 9);
	out[0] = true;
	out[1] = act_masks;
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
