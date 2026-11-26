#ifndef SW_GATE_EVAL_H
#define SW_GATE_EVAL_H

#include <godot_cpp/classes/ref_counted.hpp>
#include <godot_cpp/variant/array.hpp>
#include <godot_cpp/variant/packed_int32_array.hpp>

#include <cstdint>
#include <vector>

namespace godot {

// 布尔网表求值器（热路径下沉到原生代码）。
//
// 与 GDScript 版 circuit/sw_signal_eval_cpu.gd 接口一一对应、语义逐行一致：
// 有原生类就用原生类，没有就用 GDScript 版兜底（SWSignalEvalCPU 只按接口调用）。
//
// 为什么必须下沉：机器人每拍要跑 2 次求值，GDScript 里「扁平 gate 表 + 逐层循环」
// 每条 gate 都要付解释器分派 + PackedArray 下标开销，实测 8kHz（一帧 148 拍）
// 单是物理步就 18.5ms，把主线程帧预算吃满、FPS 掉到 7。同样的循环在 C++ 里
// 是纯指针算术，预期降一个数量级。
//
// 数据结构（与 SWGateProgram 完全相同的扁平布局）：
//   gates[gi*8 + 0] = op，+1 = dst slot，+3 = 源个数，+4..+7 = 源 slot（最多 4 个）
//   level_starts / level_counts：拓扑层区间（gate 已按层排好序）
//   input_slots：源 comp slot（由 write_sources 写入）
//   reg_slots / reg_clk_slots / reg_d_slots：寄存器 Q 输出 slot 与 clk/d 输入 slot
//
// ⚠ 内部状态全部用 std::vector，不用 Packed*Array 成员：
//   PackedArray 的底层缓冲在赋值 / 写时复制时会迁移，跨调用缓存 ptrw() 指针
//   会变成悬空指针（详见 sw_expr_eval.h 与 sw_anim_batch.h 里记的实测崩溃）。
class SWGateEval : public RefCounted {
	GDCLASS(SWGateEval, RefCounted)

public:
	// 与 SWGateProgram.STRIDE 一致
	static constexpr int32_t STRIDE = 8;
	static constexpr int32_t OP_INPUT = 0;
	static constexpr int32_t OP_NOT = 1;
	static constexpr int32_t OP_AND = 2;
	static constexpr int32_t OP_REG = 3;
	static constexpr int32_t OP_ALIAS = 4;

protected:
	static void _bind_methods();

public:
	SWGateEval() {}
	~SWGateEval() {}

	// 一次性装表：之后每拍只走 write_sources / evaluate / readback。
	// ⚠ 参数打包成单个 Array 传过来（同 SWExprEval::upload）：packed array 形参一多
	// 会引发栈破坏（signal 11），这是本项目实测过的坑，别拆回多个形参。
	// 顺序：[gates, level_starts, level_counts, level_count,
	//        input_slots, reg_slots, reg_clk_slots, reg_d_slots, slot_count]
	void setup(const Array &p_tables);

	// 源电平按 input_slots 序写入本拍缓冲
	void write_sources(const PackedInt32Array &p_vals);

	// 兼容 GPU 引擎同名接口：本引擎无跨拍脏状态
	void clear_changed() {}

	// 一拍：组合求值 → 寄存器锁存 → （Q 翻了再算一遍组合）→ 滚动双缓冲
	void evaluate();

	// 拍前基线（读档时让第一拍的寄存器 D 采样与旧世界对齐）
	void init_prev(const PackedInt32Array &p_slots);
	void init_reg_state(const PackedInt32Array &p_q, const PackedInt32Array &p_last_clk);

	// 本拍 slot 值（= evaluate 之后滚动到 prev 的那一份）
	PackedInt32Array readback() const;
	// stride2: [q, last_clk]（last_clk < 0 = 首次，只对齐不采样）
	PackedInt32Array read_reg_state() const;

	int32_t get_slot_count() const { return slot_count; }
	int32_t get_reg_count() const { return (int32_t)reg_slots.size(); }

private:
	void _run_gates();

	// 静态表
	std::vector<int32_t> gates;
	std::vector<int32_t> lvl_starts;
	std::vector<int32_t> lvl_counts;
	std::vector<int32_t> in_slots;
	std::vector<int32_t> reg_slots;
	std::vector<int32_t> reg_clk;
	std::vector<int32_t> reg_d;
	int32_t level_count = 0;
	int32_t slot_count = 0;

	// 每拍状态（ping-pong）
	std::vector<int32_t> cur;
	std::vector<int32_t> prev;
	std::vector<int32_t> reg_state;
};

} // namespace godot

#endif // SW_GATE_EVAL_H
