#include "sw_io_batch_glue.h"

#include <godot_cpp/core/class_db.hpp>

#include <algorithm>
#include <cstring>

using namespace godot;

void SWIoBatchGlue::_bind_methods() {
	ClassDB::bind_method(D_METHOD("setup", "tables"), &SWIoBatchGlue::setup);
	ClassDB::bind_method(D_METHOD("tick_group", "planes", "steadies"), &SWIoBatchGlue::tick_group);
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

Array SWIoBatchGlue::tick_group(Array p_planes, PackedByteArray p_steadies) {
	Array fail;
	fail.push_back(false);
	const int32_t subs = (int32_t)evals.size();
	if (!ready || subs <= 0 || p_planes.size() < (int64_t)subs * 9) {
		return fail;
	}

	// 先按值收所有平面（引用计数 +1），任何 ptrw 之前完成尺寸校验。
	std::vector<PackedInt64Array> a64((size_t)subs * 6);
	std::vector<PackedByteArray> a8((size_t)subs * 3);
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
	const uint8_t *steady_ptr = steady_n > 0 ? p_steadies.ptr() : nullptr;
	auto is_steady = [&](int32_t sub) -> bool {
		return steady_ptr != nullptr && sub >= 0 && sub < steady_n && steady_ptr[sub] != 0;
	};
	auto tick_one = [&](int32_t i) {
		evals[(size_t)i]->tick_raw(
				p64[(size_t)i * 6 + 0], p64[(size_t)i * 6 + 1], p64[(size_t)i * 6 + 2],
				p64[(size_t)i * 6 + 3], p64[(size_t)i * 6 + 4], p64[(size_t)i * 6 + 5],
				p8[(size_t)i * 3 + 0], p8[(size_t)i * 3 + 1], p8[(size_t)i * 3 + 2],
				w, slot_counts[(size_t)i], is_steady(i));
	};

	// 逐子电路：先整拍一次，再按 SWIoBatch.tick() 同序做级联 / 环收敛。
	for (int32_t i = 0; i < subs; ++i) {
		tick_one(i);
		const int32_t rn = evals[(size_t)i]->get_reg_count();
		const int32_t sc = slot_counts[(size_t)i];
		int64_t *reg_q = p64[(size_t)i * 6 + 2];
		int64_t *buf = p64[(size_t)i * 6 + 0];
		if (cascade[(size_t)i] != 0 && rn > 0) {
			const size_t rnw = (size_t)rn * (size_t)w;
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
			const size_t scw = (size_t)sc * (size_t)w;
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