#include "sw_beat_act.h"

#include <godot_cpp/core/class_db.hpp>

#include <algorithm>
#include <vector>

using namespace godot;

namespace {
// 结果位标记（与 GDScript 侧常量一一对应）
constexpr uint8_t FLAG_ROTATED = 1;
constexpr uint8_t FLAG_MOVED = 2;
constexpr uint8_t FLAG_ACTED = 4;
constexpr uint8_t FLAG_PUSHED = 8;

inline int32_t _hi(int64_t p_v) {
	return (int32_t)(p_v >> 32);
}
inline int32_t _lo(int64_t p_v) {
	return (int32_t)(p_v & 0xffffffffLL);
}
inline int64_t _pack(int32_t p_x, int32_t p_y) {
	return ((int64_t)p_x << 32) | (uint32_t)p_y;
}
} // namespace

void SWBeatAct::_bind_methods() {
	ClassDB::bind_method(D_METHOD("setup", "tables"), &SWBeatAct::setup);
	ClassDB::bind_method(D_METHOD("apply_deltas", "tables"), &SWBeatAct::apply_deltas);
	ClassDB::bind_method(D_METHOD("apply", "tables"), &SWBeatAct::apply);
	ClassDB::bind_method(D_METHOD("dump_cells"), &SWBeatAct::dump_cells);
	ClassDB::bind_method(D_METHOD("is_ready"), &SWBeatAct::is_ready);
	ClassDB::bind_method(D_METHOD("item_at", "key"), &SWBeatAct::item_at);
	ClassDB::bind_method(D_METHOD("has_cell", "key"), &SWBeatAct::has_cell);
	ClassDB::bind_method(D_METHOD("get_cell_count"), &SWBeatAct::get_cell_count);
}

bool SWBeatAct::setup(Array p_tables) {
	if (p_tables.size() < 5) {
		return false;
	}
	dir4 = PackedInt64Array(p_tables[0]);
	kind_ids = PackedInt32Array(p_tables[1]);
	// 4 个方向偏移必须齐；动作表为空时无法解码掩码（调用方会退回 GDScript）
	if (dir4.size() < 4 || kind_ids.is_empty()) {
		ready = false;
		return false;
	}
	kind_rotate = (int32_t)p_tables[2];
	kind_move = (int32_t)p_tables[3];
	kind_push = (int32_t)p_tables[4];
	ready = true;
	return true;
}

void SWBeatAct::apply_deltas(Array p_tables) {
	if (p_tables.size() < 2) {
		return;
	}
	const PackedInt64Array keys = PackedInt64Array(p_tables[0]);
	const PackedInt64Array vals = PackedInt64Array(p_tables[1]);
	const int32_t n = std::min(keys.size(), vals.size());
	if (n <= 0) {
		return;
	}
	const int64_t *kp = keys.ptr();
	const int64_t *vp = vals.ptr();
	for (int32_t i = 0; i < n; ++i) {
		const int64_t v = vp[i];
		if (v < 0) {
			cells.clear();
		} else if (v == 0) {
			cells.erase(kp[i]);
		} else {
			cells[kp[i]] = v;
		}
	}
}

int32_t SWBeatAct::item_at(int64_t p_key) const {
	const auto it = cells.find(p_key);
	if (it == cells.end()) {
		return 0;
	}
	return (it->second & 1) ? 2 : 1;
}

bool SWBeatAct::has_cell(int64_t p_key) const {
	return cells.find(p_key) != cells.end();
}

Array SWBeatAct::apply(Array p_tables) {
	Array empty;
	if (!ready || p_tables.size() < 5) {
		return empty;
	}
	const int32_t n = (int32_t)p_tables[0];
	// 上界只是防呆：正常一拍最多几千台
	if (n < 0 || n > (1 << 22)) {
		return empty;
	}
	const PackedInt64Array uids = PackedInt64Array(p_tables[1]);
	const PackedInt64Array pos_in = PackedInt64Array(p_tables[2]);
	const PackedByteArray dirs_in = PackedByteArray(p_tables[3]);
	const PackedInt32Array masks = PackedInt32Array(p_tables[4]);
	// 打包数组按容量预分配，尾部是陈旧数据：长度不足 n 说明调用方写错了，
	// 此时绝不能动镜像（返回空 Array 让上层走 GDScript 兜底）
	if (uids.size() < n || pos_in.size() < n || dirs_in.size() < n || masks.size() < n) {
		return empty;
	}

	PackedInt64Array out_pos;
	PackedByteArray out_dir;
	PackedByteArray flags;
	PackedByteArray rot_times;
	out_pos.resize(n);
	out_dir.resize(n);
	flags.resize(n);
	rot_times.resize(n);

	int64_t *op = out_pos.ptrw();
	uint8_t *dp = out_dir.ptrw();
	uint8_t *fp = flags.ptrw();
	uint8_t *rp = rot_times.ptrw();
	const int64_t *up = uids.ptr();
	const int64_t *pp = pos_in.ptr();
	const uint8_t *ip = dirs_in.ptr();
	const int32_t *mp = masks.ptr();
	const int64_t *d4 = dir4.ptr();
	const int32_t *kp = kind_ids.ptr();
	const int32_t kn = kind_ids.size();

	std::vector<int64_t> pu, pf, pt;
	int32_t moved_n = 0;

	for (int32_t i = 0; i < n; ++i) {
		// 默认原样返回：GDScript 只在 flags 有位的台上做写回
		op[i] = pp[i];
		dp[i] = ip[i] & 3;
		fp[i] = 0;
		rp[i] = 0;

		const int64_t uid = up[i];
		const int32_t mask = mp[i];
		// uid <= 0 的台不参与（占格镜像里 0 是「删除」，写进去会把整格抹掉）
		if (uid <= 0 || mask == 0) {
			continue;
		}
		int32_t x = _hi(pp[i]);
		int32_t y = _lo(pp[i]);
		int32_t dir = ip[i] & 3;
		uint8_t fl = 0;
		int32_t rots = 0;

		// 与 GDScript 完全同序：按动作表位序逐位执行（rotation 在 move 之前，
		// 所以「同拍先转再走」走的是转完的新朝向）
		for (int32_t r = 0; r < kn; ++r) {
			if ((mask & (1 << r)) == 0) {
				continue;
			}
			const int32_t kind = kp[r];
			if (kind == kind_rotate) {
				dir = (dir + 1) & 3;
				++rots;
				fl |= FLAG_ROTATED | FLAG_ACTED;
				continue;
			}
			if (kind != kind_move && kind != kind_push) {
				continue;
			}
			const int64_t off = d4[dir & 3];
			const int32_t tx = x + _hi(off);
			const int32_t ty = y + _lo(off);
			const int64_t to_key = _pack(tx, ty);
			const auto it = cells.find(to_key);

			if (kind == kind_move) {
				if (it == cells.end()) {
					// 空格：直接进
					cells.erase(_pack(x, y));
					cells[to_key] = (uid << 1);
					x = tx;
					y = ty;
					fl |= FLAG_MOVED | FLAG_ACTED;
					++moved_n;
				} else if (it->second & 1) {
					// 正前方是箱子：箱前空闲才推得动，推成机器人跟到箱子原格
					const int64_t box_val = it->second;
					const int64_t box_to = _pack(tx + _hi(off), ty + _lo(off));
					if (cells.find(box_to) == cells.end()) {
						cells.erase(to_key);
						cells[box_to] = box_val;
						cells.erase(_pack(x, y));
						cells[to_key] = (uid << 1);
						x = tx;
						y = ty;
						fl |= FLAG_MOVED | FLAG_ACTED | FLAG_PUSHED;
						++moved_n;
						pu.push_back(box_val >> 1);
						pf.push_back(to_key);
						pt.push_back(box_to);
					}
					// 箱前被占：整次移动失败，两者都不动
				}
				// 正前方是别的机器人：不动
			} else {
				// push 动作：只推箱，机器人自己不动
				if (it != cells.end() && (it->second & 1)) {
					const int64_t box_val = it->second;
					const int64_t box_to = _pack(tx + _hi(off), ty + _lo(off));
					if (cells.find(box_to) == cells.end()) {
						cells.erase(to_key);
						cells[box_to] = box_val;
						fl |= FLAG_ACTED | FLAG_PUSHED;
						pu.push_back(box_val >> 1);
						pf.push_back(to_key);
						pt.push_back(box_to);
					}
				}
			}
		}

		op[i] = _pack(x, y);
		dp[i] = (uint8_t)dir;
		rp[i] = (uint8_t)rots;
		fp[i] = fl;
	}

	PackedInt64Array out_pu, out_pf, out_pt;
	const int32_t pn = (int32_t)pu.size();
	out_pu.resize(pn);
	out_pf.resize(pn);
	out_pt.resize(pn);
	int64_t *pup = out_pu.ptrw();
	int64_t *pfp = out_pf.ptrw();
	int64_t *ptp = out_pt.ptrw();
	for (int32_t i = 0; i < pn; ++i) {
		pup[i] = pu[(size_t)i];
		pfp[i] = pf[(size_t)i];
		ptp[i] = pt[(size_t)i];
	}

	Array out;
	out.resize(9);
	out[0] = true;
	out[1] = out_pos;
	out[2] = out_dir;
	out[3] = flags;
	out[4] = rot_times;
	out[5] = moved_n;
	out[6] = out_pu;
	out[7] = out_pf;
	out[8] = out_pt;
	return out;
}

Array SWBeatAct::dump_cells() {
	Array out;
	out.resize(2);
	PackedInt64Array keys;
	PackedInt64Array vals;
	const int32_t n = (int32_t)cells.size();
	keys.resize(n);
	vals.resize(n);
	int64_t *kp = keys.ptrw();
	int64_t *vp = vals.ptrw();
	int32_t i = 0;
	for (const auto &kv : cells) {
		kp[i] = kv.first;
		vp[i] = kv.second;
		++i;
	}
	out[0] = keys;
	out[1] = vals;
	return out;
}
