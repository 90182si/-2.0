#include "sw_expr_eval.h"

#include <godot_cpp/core/class_db.hpp>

using namespace godot;

void SWExprEval::_bind_methods() {
	ClassDB::bind_method(D_METHOD("upload", "tables"), &SWExprEval::upload);
	ClassDB::bind_method(D_METHOD("set_values", "vals"), &SWExprEval::set_values);
	ClassDB::bind_method(D_METHOD("evaluate"), &SWExprEval::evaluate);
	ClassDB::bind_method(D_METHOD("get_values"), &SWExprEval::get_values);
	ClassDB::bind_method(D_METHOD("get_slot_value", "slot"), &SWExprEval::get_slot_value);
	ClassDB::bind_method(D_METHOD("get_expr_count"), &SWExprEval::get_expr_count);
	ClassDB::bind_method(D_METHOD("get_seg_count"), &SWExprEval::get_seg_count);
	// 寄存器锁存 + 批量推进（寄存器挪到 C++）
	ClassDB::bind_method(D_METHOD("upload_lock", "lock"), &SWExprEval::upload_lock);
	ClassDB::bind_method(D_METHOD("set_lock_state", "q", "last_clk"), &SWExprEval::set_lock_state);
	ClassDB::bind_method(D_METHOD("get_lock_state"), &SWExprEval::get_lock_state);
	ClassDB::bind_method(D_METHOD("apply_q"), &SWExprEval::apply_q);
	ClassDB::bind_method(D_METHOD("latch"), &SWExprEval::latch);
	ClassDB::bind_method(D_METHOD("tick_once"), &SWExprEval::tick_once);
	ClassDB::bind_method(D_METHOD("run_ticks", "n", "clk_slot"), &SWExprEval::run_ticks);
	ClassDB::bind_method(D_METHOD("get_lock_count"), &SWExprEval::get_lock_count);
}

SWExprEval::SWExprEval() {}
SWExprEval::~SWExprEval() {}

bool SWExprEval::upload(Array p_tables) {
	// 展开打包参数（见头文件注释：单 Array 传参，避开多 packed array 形参的栈问题）
	if (p_tables.size() < 14) {
		ERR_PRINT("SWExprEval.upload: tables 至少需要 14 项");
		return false;
	}
	// 显式转换而非隐式赋值：Variant -> PackedInt32Array / int32_t 的隐式转换
	// 在某些 godot-cpp 版本上会走非预期的转换路径（实测可能在后续调用时崩溃）。
	seg_op = PackedInt32Array(p_tables[0]);
	seg_start = PackedInt32Array(p_tables[1]);
	seg_count = PackedInt32Array(p_tables[2]);
	seg_dst = PackedInt32Array(p_tables[3]);
	seg_src0 = PackedInt32Array(p_tables[4]);
	seg_src1 = PackedInt32Array(p_tables[5]);
	seg_n = PackedInt32Array(p_tables[6]);
	seg_off = PackedInt32Array(p_tables[7]);
	seg_const = PackedInt32Array(p_tables[8]);
	src_flat = PackedInt32Array(p_tables[9]);
	extra_start = PackedInt32Array(p_tables[10]);
	extra_dst = PackedInt32Array(p_tables[11]);
	primary = PackedInt32Array(p_tables[12]);
	expr_count = static_cast<int32_t>(p_tables[13]);
	seg_total = seg_op.size();
	uploaded = true;
	return true;
}

void SWExprEval::set_values(const PackedInt32Array &p_vals) {
	const int32_t n = p_vals.size();
	values.resize(n);
	const int32_t *src = p_vals.ptr();
	for (int32_t i = 0; i < n; ++i) {
		values[i] = src[i];
	}
}

void SWExprEval::evaluate() {
	if (!uploaded || expr_count == 0 || values.empty()) {
		return;
	}
	// 执行表完整性检查：缺任何一个表都直接返回，避免用空指针对下标越界崩溃。
	// （实测：测试套件里出现过 upload 后成员表被 GC 掉的竞态，裸指针变悬空 → signal 11）
	if (seg_op.is_empty() || seg_start.is_empty() || seg_count.is_empty() ||
			seg_dst.is_empty() || seg_src0.is_empty()) {
		return;
	}
	// 每次求值开头从成员取指针：PackedInt32Array 的底层缓冲在复制/写时复制时可能迁移，
	// 不能跨调用缓存（实测缓存会导致段错误）。
	const int32_t *m_seg_op = seg_op.ptr();
	const int32_t *m_seg_start = seg_start.ptr();
	const int32_t *m_seg_count = seg_count.ptr();
	const int32_t *m_seg_dst = seg_dst.ptr();
	const int32_t *m_seg_src0 = seg_src0.ptr();
	const int32_t *m_seg_src1 = seg_src1.ptr();
	const int32_t *m_seg_n = seg_n.ptr();
	const int32_t *m_seg_off = seg_off.ptr();
	const int32_t *m_seg_const = seg_const.ptr();
	const int32_t *m_src_flat = src_flat.ptr();
	const int32_t *m_extra_start = extra_start.ptr();
	const int32_t *m_extra_dst = extra_dst.ptr();
	const int32_t *m_primary = primary.ptr();
	// 段循环的安全上限取所有相关表长度的最小值：
	// 之前只校验了 seg_* 里的几项，seg_start / seg_count 比 seg_op 短时会越界读。
	const int32_t seg_cnt = MIN(seg_op.size(),
			MIN(seg_start.size(), MIN(seg_count.size(), MIN(seg_dst.size(), seg_src0.size()))));
	const int32_t seg_n_size = seg_n.size();
	const int32_t seg_off_size = seg_off.size();
	const int32_t seg_const_size = seg_const.size();
	const int32_t seg_src1_size = seg_src1.size();
	const int32_t dst_size = seg_dst.size();
	const int32_t s0_size = seg_src0.size();
	const int32_t src_flat_size = src_flat.size();
	const int32_t extra_start_size = extra_start.size();
	const int32_t extra_dst_size = extra_dst.size();
	const int32_t primary_size = primary.size();
	// 取可写裸指针（原地改写）
	int32_t *v = values.data();
	const int32_t vcount = (int32_t)values.size();

	// ---- 主循环：按 op 分段，段内一条紧凑循环 ----
	// 所有下标都做边界检查：宁可少算一个 slot 也绝不越界崩溃。
	// （正常编译出的执行表不会越界；这里的检查是防御测试环境下的竞态/脏数据。）
	// 注意每张表都要单独判长度：曾经只校验 seg_dst/seg_src0，
	// 而 seg_n / seg_const / seg_src1 更短时仍会越界读 → signal 11。
	for (int32_t seg = 0; seg < seg_cnt; ++seg) {
		const int32_t kind = m_seg_op[seg];
		const int32_t base = m_seg_start[seg];
		const int32_t end = base + m_seg_count[seg];
		if (base < 0 || end > dst_size || end > s0_size) {
			continue;
		}
		if (kind == EX_NOT) {
			for (int32_t k = base; k < end; ++k) {
				const int32_t d = m_seg_dst[k];
				const int32_t s = m_seg_src0[k];
				if (d >= 0 && d < vcount && s >= 0 && s < vcount) {
					v[d] = 1 - v[s];
				}
			}
		} else if (kind == EX_AND) {
			if (end > seg_n_size) {
				continue;
			}
			for (int32_t k = base; k < end; ++k) {
				const int32_t d = m_seg_dst[k];
				if (d < 0 || d >= vcount) {
					continue;
				}
				const int32_t ln = m_seg_n[k];
				if (ln == 2) {
					if (k >= seg_src1_size) {
						continue;
					}
					const int32_t a = m_seg_src0[k];
					const int32_t b = m_seg_src1[k];
					if (a >= 0 && a < vcount && b >= 0 && b < vcount) {
						v[d] = v[a] & v[b];
					}
				} else if (ln == 1) {
					const int32_t a = m_seg_src0[k];
					if (a >= 0 && a < vcount) {
						v[d] = v[a];
					}
				} else if (ln == 0) {
					// 空输入 AND = 常量 0（悬空 net 为低电平）
					v[d] = 0;
				} else {
					if (k >= seg_off_size) {
						continue;
					}
					const int32_t off = m_seg_off[k];
					if (off < 0 || off + ln > src_flat_size) {
						continue;
					}
					int32_t acc = 1;
					for (int32_t j = 0; j < ln; ++j) {
						const int32_t s = m_src_flat[off + j];
						if (s >= 0 && s < vcount) {
							acc = acc & v[s];
						}
					}
					v[d] = acc;
				}
			}
		} else if (kind == EX_ALIAS) {
			for (int32_t k = base; k < end; ++k) {
				const int32_t d = m_seg_dst[k];
				const int32_t s = m_seg_src0[k];
				if (d >= 0 && d < vcount && s >= 0 && s < vcount) {
					v[d] = v[s];
				}
			}
		} else { // EX_CONST
			if (end > seg_const_size) {
				continue;
			}
			for (int32_t k = base; k < end; ++k) {
				const int32_t d = m_seg_dst[k];
				if (d >= 0 && d < vcount) {
					v[d] = m_seg_const[k];
				}
			}
		}
	}

	// ---- 附加写目标：同一表达式服务多个 slot 时补写 ----
	// extra_start 的约定长度是 expr_count + 1（CSR 前缀和）。
	//
	// ⚠ 这里曾崩过：直接用 `for i < expr_count: m_extra_start[i+1]`，
	//   但没校验 extra_start 的实际长度。当调用方传的 extra_start 比
	//   expr_count + 1 短时，i+1 就越界读 → ASan 报 heap-buffer-overflow，
	//   非 ASan 版则表现为随机段错误（signal 11，崩溃地址落在指令中间）。
	//   修法：循环上界取 min(expr_count, extra_start.size() - 1)。
	const int32_t extra_loop = MIN(expr_count, extra_start_size - 1);
	if (extra_loop > 0) {
		for (int32_t i = 0; i < extra_loop; ++i) {
			const int32_t s = m_extra_start[i];
			const int32_t e = m_extra_start[i + 1];
			if (s == e || s < 0 || e > extra_dst_size) {
				continue;
			}
			if (i >= primary_size) {
				continue;
			}
			const int32_t v2 = v[m_primary[i]];
			for (int32_t k = s; k < e; ++k) {
				const int32_t dst = m_extra_dst[k];
				if (dst >= 0 && dst < vcount) {
					v[dst] = v2;
				}
			}
		}
	}
}

// ==========================================================================
// 寄存器锁存（从 SWExprProgram.apply_q / latch 搬过来，逐位同语义）
// ==========================================================================

bool SWExprEval::upload_lock(Array p_lock) {
	if (p_lock.size() < 3) {
		ERR_PRINT("SWExprEval.upload_lock: 至少需要 3 项 [q_slot, clk_slot, d_slot]");
		return false;
	}
	// 显式转换而非隐式赋值（同 upload 的理由）
	lock_q_slot = PackedInt32Array(p_lock[0]);
	lock_clk_slot = PackedInt32Array(p_lock[1]);
	lock_d_slot = PackedInt32Array(p_lock[2]);
	const PackedInt32Array init_q = p_lock.size() > 3 ? PackedInt32Array(p_lock[3]) : PackedInt32Array();
	const PackedInt32Array init_clk = p_lock.size() > 4 ? PackedInt32Array(p_lock[4]) : PackedInt32Array();

	const int32_t rn = (int32_t)lock_q_slot.size();
	lock_state.assign((size_t)rn * 2, 0);
	for (int32_t i = 0; i < rn; ++i) {
		lock_state[i * 2] = i < init_q.size() ? init_q[i] : 0;
		lock_state[i * 2 + 1] = i < init_clk.size() ? init_clk[i] : -1;
	}
	lock_ready = rn > 0;
	return true;
}

void SWExprEval::set_lock_state(const PackedInt32Array &p_q, const PackedInt32Array &p_last_clk) {
	const int32_t rn = (int32_t)lock_q_slot.size();
	if (rn <= 0) {
		return;
	}
	lock_state.resize((size_t)rn * 2);
	for (int32_t i = 0; i < rn; ++i) {
		lock_state[i * 2] = i < p_q.size() ? p_q[i] : 0;
		lock_state[i * 2 + 1] = i < p_last_clk.size() ? p_last_clk[i] : -1;
	}
	lock_ready = true;
}

PackedInt32Array SWExprEval::get_lock_state() const {
	PackedInt32Array out;
	const int32_t n = (int32_t)lock_state.size();
	out.resize(n);
	if (n <= 0) {
		return out;
	}
	int32_t *dst = out.ptrw();
	for (int32_t i = 0; i < n; ++i) {
		dst[i] = lock_state[i];
	}
	return out;
}

void SWExprEval::apply_q() {
	if (!lock_ready || values.empty()) {
		return;
	}
	const int32_t vcount = (int32_t)values.size();
	const int32_t rn = MIN((int32_t)lock_q_slot.size(), (int32_t)(lock_state.size() / 2));
	if (rn <= 0) {
		return;
	}
	const int32_t *qs = lock_q_slot.ptr();
	for (int32_t i = 0; i < rn; ++i) {
		const int32_t d = qs[i];
		if (d >= 0 && d < vcount) {
			values[d] = lock_state[i * 2];
		}
	}
}

bool SWExprEval::latch() {
	if (!lock_ready || values.empty()) {
		return false;
	}
	const int32_t vcount = (int32_t)values.size();
	const int32_t pcount = (int32_t)prev_vals.size();
	const int32_t rn = MIN((int32_t)lock_q_slot.size(),
			MIN((int32_t)lock_clk_slot.size(), MIN((int32_t)lock_d_slot.size(),
					(int32_t)(lock_state.size() / 2))));
	if (rn <= 0) {
		return false;
	}
	const int32_t *cs = lock_clk_slot.ptr();
	const int32_t *ds = lock_d_slot.ptr();
	bool changed = false;
	for (int32_t i = 0; i < rn; ++i) {
		const int32_t last_clk = lock_state[i * 2 + 1];
		const int32_t cslot = cs[i];
		const int32_t dslot = ds[i];
		// clk 读本拍值，D 读拍前快照（同拍内所有寄存器同时采样）
		const int32_t cur_clk = (cslot >= 0 && cslot < vcount) ? values[cslot] : 0;
		const int32_t cur_d = (dslot >= 0 && dslot < pcount) ? prev_vals[dslot] : 0;
		if (last_clk < 0) {
			// 首次：只对齐时钟相位，不锁存（避免上电瞬间凭空锁一个值）
			lock_state[i * 2 + 1] = cur_clk;
		} else if (last_clk == 0 && cur_clk == 1) {
			if (lock_state[i * 2] != cur_d) {
				changed = true;
			}
			lock_state[i * 2] = cur_d;
			lock_state[i * 2 + 1] = cur_clk;
		} else {
			lock_state[i * 2 + 1] = cur_clk;
		}
	}
	return changed;
}

void SWExprEval::tick_once() {
	if (values.empty()) {
		return;
	}
	// 拍前快照：apply_q 之前拷贝，与 SWExprProgram.tick() 的 vals.duplicate() 同口径
	prev_vals.assign(values.begin(), values.end());
	apply_q();
	evaluate();
	// Q 真的翻了 → 立刻用新 Q 再算一遍组合，下游（LED/连线）当拍即亮
	if (latch()) {
		apply_q();
		evaluate();
	}
}

void SWExprEval::run_ticks(int32_t p_n, int32_t p_clk_slot) {
	if (p_n <= 0 || values.empty()) {
		return;
	}
	const int32_t vcount = (int32_t)values.size();
	const bool drive = (p_clk_slot >= 0 && p_clk_slot < vcount);
	if (!drive) {
		for (int32_t k = 0; k < p_n; ++k) {
			tick_once();
		}
		return;
	}
	// 起始相位取调用方写入的 clk 电平：批量推进必须等价于「连续 2n 次逐拍 dispatch」，
	// 而逐拍路径里每次 dispatch 的时钟电平由时钟元件当时的 curSig 决定
	// （sys.tick 先 onPressed 翻一次，_buildInputVals 再把翻后的值写进 values）。
	// 固定从 0 起手会与逐拍差一个相位：起点 clk=0 时每周期多一次上升沿，计数器多跳 1。
	// 交替 0/1 跑 n 个完整周期，结束时电平与 2n 次逐拍 dispatch 后完全一致。
	const int32_t v0 = values[p_clk_slot] != 0 ? 1 : 0;
	for (int32_t k = 0; k < p_n; ++k) {
		values[p_clk_slot] = v0;
		tick_once();
		values[p_clk_slot] = 1 - v0;
		tick_once();
	}
}
