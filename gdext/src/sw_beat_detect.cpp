#include "sw_beat_detect.h"

#include <godot_cpp/classes/object.hpp>
#include <godot_cpp/core/class_db.hpp>
#include <godot_cpp/variant/dictionary.hpp>
#include <godot_cpp/variant/vector2i.hpp>

#include <algorithm>

using namespace godot;

void SWBeatDetect::_bind_methods() {
	ClassDB::bind_method(D_METHOD("detect_codes", "tables"), &SWBeatDetect::detect_codes);
	ClassDB::bind_method(D_METHOD("apply_deltas", "tables"), &SWBeatDetect::apply_deltas);
	ClassDB::bind_method(D_METHOD("set_cell_source", "act"), &SWBeatDetect::set_cell_source);
}

void SWBeatDetect::set_cell_source(const Ref<SWBeatAct> &p_src) {
	cell_src = p_src;
}

void SWBeatDetect::apply_deltas(Array p_tables) {
	if (p_tables.size() < 2) {
		return;
	}
	const PackedInt64Array keys = PackedInt64Array(p_tables[0]);
	const PackedInt32Array codes = PackedInt32Array(p_tables[1]);
	const int32_t n = std::min(keys.size(), codes.size());
	if (n <= 0) {
		return;
	}
	const int64_t *kp = keys.ptr();
	const int32_t *cp = codes.ptr();
	for (int32_t i = 0; i < n; ++i) {
		const int32_t c = cp[i];
		if (c < 0) {
			cells.clear();
		} else if (c == 0) {
			cells.erase(kp[i]);
		} else {
			cells[kp[i]] = c;
		}
	}
}

static inline int32_t _hi(int64_t p_v) {
	return (int32_t)(p_v >> 32);
}
static inline int32_t _lo(int64_t p_v) {
	return (int32_t)(p_v & 0xffffffffLL);
}

Array SWBeatDetect::detect_codes(Array p_tables) {
	Array empty;
	if (p_tables.size() < 13) {
		return empty;
	}
	// [0] 保留：占格表已通过 apply_deltas 增量同步进 cells，这里不再碰 Dictionary
	const PackedInt64Array pos = PackedInt64Array(p_tables[1]);
	const PackedByteArray dirs = PackedByteArray(p_tables[2]);
	const PackedInt32Array bits = PackedInt32Array(p_tables[3]);
	const PackedInt32Array gids = PackedInt32Array(p_tables[4]);
	const Array masks = p_tables[5];
	const PackedInt64Array offsets = PackedInt64Array(p_tables[6]);
	// [7] 保留：GRID_SIZE 已经烘进 offsets（GDScript 侧构造时做过分量乘）
	const int32_t group_n = (int32_t)p_tables[8];
	const PackedInt32Array code_sizes = PackedInt32Array(p_tables[9]);
	const int32_t item_bits = (int32_t)p_tables[10];
	// [11]/[12] 保留：物品码现在由 apply_deltas 直接灌进 cells
	(void)p_tables[11];
	(void)p_tables[12];
	if (group_n <= 0 || group_n > 256 || offsets.size() < 8 ||
			(int32_t)code_sizes.size() < group_n || masks.size() < group_n) {
		return empty;
	}

	// 每组一张 codes 平面：长度与 GDScript 侧 _codes 一致（含未分配槽位的 0）
	std::vector<PackedInt32Array> codes((size_t)group_n);
	std::vector<int32_t *> dst((size_t)group_n, nullptr);
	for (int32_t g = 0; g < group_n; ++g) {
		const int32_t n = code_sizes[g];
		if (n < 0) {
			return empty;
		}
		codes[(size_t)g].resize(n);
		dst[(size_t)g] = codes[(size_t)g].ptrw();
		for (int32_t i = 0; i < n; ++i) {
			dst[(size_t)g][i] = 0;
		}
	}
	// 方向位图只读
	std::vector<PackedInt32Array> dm((size_t)group_n);
	std::vector<const int32_t *> mp((size_t)group_n, nullptr);
	std::vector<int32_t> mn((size_t)group_n, 0);
	for (int32_t g = 0; g < group_n; ++g) {
		dm[(size_t)g] = PackedInt32Array(masks[(int64_t)g]);
		mn[(size_t)g] = dm[(size_t)g].size();
		mp[(size_t)g] = dm[(size_t)g].ptr();
	}

	int32_t n = std::min({pos.size(), dirs.size(), bits.size(), gids.size()});
	// [13] = 本拍打包进去的台数（打包数组按容量预分配，尾部是上一拍的陈旧数据）
	if (p_tables.size() > 13) {
		n = std::min(n, (int32_t)p_tables[13]);
	}
	const int64_t *pp = pos.ptr();
	const uint8_t *dp = dirs.ptr();
	const int32_t *bp = bits.ptr();
	const int32_t *gp = gids.ptr();
	const int64_t *op = offsets.ptr();
	for (int32_t i = 0; i < n; ++i) {
		const int32_t g = gp[i];
		const int32_t bit = bp[i];
		if (g < 0 || g >= group_n || bit < 0 || bit >= code_sizes[g]) {
			continue;
		}
		// 方向位图：sig_0 权重 4 / sig_1 权重 2 / sig_2 权重 1（编号小的在左）
		int32_t m = (bit < mn[(size_t)g] && mp[(size_t)g] != nullptr) ? mp[(size_t)g][bit] : 0;
		const int32_t dir = ((m & 1) << 2) | (m & 2) | ((m & 4) >> 2);
		const int32_t a = (dp[i] * 2 + dir) & 7;
		const int32_t x = _hi(pp[i]) + _hi(op[a]);
		const int32_t y = _lo(pp[i]) + _lo(op[a]);
		const int64_t key = ((int64_t)(int32_t)x << 32) | (uint32_t)y;
		int32_t item = 0;
		if (cell_src.is_valid()) {
			item = cell_src->item_at(key);
		} else {
			const auto it = cells.find(key);
			if (it != cells.end()) {
				item = it->second;
			}
		}
		dst[(size_t)g][bit] = (dir << item_bits) | item;
	}

	Array out;
	out.resize(group_n);
	for (int32_t g = 0; g < group_n; ++g) {
		out[(int64_t)g] = codes[(size_t)g];
	}
	return out;
}
