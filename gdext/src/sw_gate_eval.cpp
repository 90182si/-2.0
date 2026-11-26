#include "sw_gate_eval.h"

#include <godot_cpp/core/class_db.hpp>

#include <cstring>
#include <utility>

using namespace godot;

void SWGateEval::_bind_methods() {
	ClassDB::bind_method(D_METHOD("setup", "tables"), &SWGateEval::setup);
	ClassDB::bind_method(D_METHOD("write_sources", "vals"), &SWGateEval::write_sources);
	ClassDB::bind_method(D_METHOD("clear_changed"), &SWGateEval::clear_changed);
	ClassDB::bind_method(D_METHOD("evaluate"), &SWGateEval::evaluate);
	ClassDB::bind_method(D_METHOD("init_prev", "slots"), &SWGateEval::init_prev);
	ClassDB::bind_method(D_METHOD("init_reg_state", "q", "last_clk"), &SWGateEval::init_reg_state);
	ClassDB::bind_method(D_METHOD("readback"), &SWGateEval::readback);
	ClassDB::bind_method(D_METHOD("read_reg_state"), &SWGateEval::read_reg_state);
	ClassDB::bind_method(D_METHOD("get_slot_count"), &SWGateEval::get_slot_count);
	ClassDB::bind_method(D_METHOD("get_reg_count"), &SWGateEval::get_reg_count);
}

// 把 PackedInt32Array 整个拷进 std::vector（之后不再碰原数组，
// 避免 PackedArray 写时复制迁移底层缓冲带来的悬空指针）
static void copy_in(std::vector<int32_t> &dst, const PackedInt32Array &src) {
	const int32_t n = (int32_t)src.size();
	dst.resize(n);
	if (n > 0) {
		std::memcpy(dst.data(), src.ptr(), (size_t)n * sizeof(int32_t));
	}
}

void SWGateEval::setup(const Array &p_tables) {
	copy_in(gates, p_tables[0]);
	copy_in(lvl_starts, p_tables[1]);
	copy_in(lvl_counts, p_tables[2]);
	level_count = (int32_t)p_tables[3];
	copy_in(in_slots, p_tables[4]);
	copy_in(reg_slots, p_tables[5]);
	copy_in(reg_clk, p_tables[6]);
	copy_in(reg_d, p_tables[7]);
	slot_count = (int32_t)p_tables[8];

	cur.assign((size_t)slot_count, 0);
	prev.assign((size_t)slot_count, 0);
	const size_t rn = reg_slots.size();
	reg_state.assign(rn * 2, 0);
	// last_clk = -1：首次只对齐不采样（与 GDScript 版一致）
	for (size_t i = 0; i < rn; i++) {
		reg_state[i * 2 + 1] = -1;
	}
}

void SWGateEval::init_prev(const PackedInt32Array &p_slots) {
	const int32_t n = (int32_t)p_slots.size();
	const int32_t cnt = n < slot_count ? n : slot_count;
	if (cnt <= 0) {
		return;
	}
	const int32_t *src = p_slots.ptr();
	std::memcpy(cur.data(), src, (size_t)cnt * sizeof(int32_t));
	std::memcpy(prev.data(), src, (size_t)cnt * sizeof(int32_t));
}

void SWGateEval::init_reg_state(const PackedInt32Array &p_q, const PackedInt32Array &p_last_clk) {
	const int32_t rn = (int32_t)reg_slots.size();
	const int32_t qn = (int32_t)p_q.size();
	const int32_t cn = (int32_t)p_last_clk.size();
	const int32_t *q = qn > 0 ? p_q.ptr() : nullptr;
	const int32_t *lc = cn > 0 ? p_last_clk.ptr() : nullptr;
	for (int32_t i = 0; i < rn; i++) {
		reg_state[(size_t)i * 2] = (q != nullptr && i < qn) ? q[i] : 0;
		reg_state[(size_t)i * 2 + 1] = (lc != nullptr && i < cn) ? lc[i] : -1;
	}
}

void SWGateEval::write_sources(const PackedInt32Array &p_vals) {
	const int32_t n = (int32_t)in_slots.size();
	const int32_t vn = (int32_t)p_vals.size();
	const int32_t cnt = n < vn ? n : vn;
	if (cnt <= 0) {
		return;
	}
	const int32_t *v = p_vals.ptr();
	int32_t *c = cur.data();
	for (int32_t i = 0; i < cnt; i++) {
		const int32_t s = in_slots[(size_t)i];
		if (s >= 0 && s < slot_count) {
			c[s] = v[i];
		}
	}
}

// 组合逐层求值（写 cur）：Kahn 拓扑层保证跨层依赖，层内顺序无关。
// 与 sw_signal_eval_cpu.gd::_run_gates 逐行对应，别在这里"优化"判据：
// GDScript 那边已实测过「按层跳过未受影响层」反而更慢，语义也必须完全一致。
void SWGateEval::_run_gates() {
	int32_t *c = cur.data();
	const int32_t *g = gates.data();
	const int32_t *ls = lvl_starts.data();
	const int32_t *lc = lvl_counts.data();
	for (int32_t lv = 0; lv < level_count; lv++) {
		const int32_t start = ls[lv];
		if (start < 0) {
			continue;
		}
		const int32_t end = start + lc[lv];
		for (int32_t gi = start; gi < end; gi++) {
			const int32_t base = gi * STRIDE;
			const int32_t op = g[base];
			const int32_t dst = g[base + 1];
			if (op == OP_NOT) {
				c[dst] = 1 - c[g[base + 4]];
			} else if (op == OP_ALIAS) {
				// CSE 产物：直接复用已算出的公共子表达式结果
				c[dst] = c[g[base + 4]];
			} else if (op == OP_AND) {
				const int32_t sc = g[base + 3];
				int32_t v = 1;
				if (sc <= 0) {
					v = 0; // 空驱动 AND = 恒 0（悬空低电平，与 eval shader 一致）
				} else {
					for (int32_t si = 0; si < sc; si++) {
						v &= c[g[base + 4 + si]];
						if (v == 0) {
							break;
						}
					}
				}
				c[dst] = v;
			}
			// OP_INPUT / OP_REG：无组合操作（源已由 write_sources 写入；寄存器在尾部锁存）
		}
	}
}

void SWGateEval::evaluate() {
	_run_gates();
	// 寄存器锁存（组合之后执行：clk 读本拍值，D 读拍前快照 → 同拍内同时采样）
	const int32_t rn = (int32_t)reg_slots.size();
	bool q_changed = false;
	int32_t *c = cur.data();
	int32_t *rs = reg_state.data();
	for (int32_t i = 0; i < rn; i++) {
		const int32_t last_clk = rs[(size_t)i * 2 + 1];
		const int32_t clk_slot = reg_clk[(size_t)i];
		const int32_t d_slot = reg_d[(size_t)i];
		const int32_t cur_clk = clk_slot < 0 ? 0 : c[clk_slot];
		const int32_t cur_d = d_slot < 0 ? 0 : prev[(size_t)d_slot];
		if (last_clk < 0) {
			rs[(size_t)i * 2 + 1] = cur_clk;
		} else if (last_clk == 0 && cur_clk == 1) {
			if (rs[(size_t)i * 2] != cur_d) {
				q_changed = true;
			}
			rs[(size_t)i * 2] = cur_d;
			rs[(size_t)i * 2 + 1] = cur_clk;
		} else {
			rs[(size_t)i * 2 + 1] = cur_clk;
		}
		c[reg_slots[(size_t)i]] = rs[(size_t)i * 2];
	}
	// Q 本拍真的翻了 → 用新 Q 再算一遍组合，下游（LED/连线）当拍即亮；
	// 否则下游要等到下一拍，表现为「寄存器贴图变了、灯泡却要等下一次信号变化」
	if (q_changed) {
		_run_gates();
	}
	// 本拍值滚动为下一拍基线（readback 读 prev = 本拍结果）
	std::swap(cur, prev);
}

PackedInt32Array SWGateEval::readback() const {
	PackedInt32Array out;
	const int32_t n = (int32_t)prev.size();
	out.resize(n);
	if (n > 0) {
		std::memcpy(out.ptrw(), prev.data(), (size_t)n * sizeof(int32_t));
	}
	return out;
}

PackedInt32Array SWGateEval::read_reg_state() const {
	PackedInt32Array out;
	const int32_t n = (int32_t)reg_state.size();
	out.resize(n);
	if (n > 0) {
		std::memcpy(out.ptrw(), reg_state.data(), (size_t)n * sizeof(int32_t));
	}
	return out;
}
