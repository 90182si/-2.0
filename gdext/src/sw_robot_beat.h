#ifndef SW_ROBOT_BEAT_H
#define SW_ROBOT_BEAT_H

#include <godot_cpp/classes/ref_counted.hpp>
#include <godot_cpp/variant/array.hpp>
#include <godot_cpp/variant/packed_int32_array.hpp>

#include <vector>

using namespace godot;

class SWExprEval;

// 一台机器人的「一整拍」（高相位 + 低相位）原生实现。
//
// 为什么要它：8kHz 下逐台单拍在 GDScript 侧实测 33us，构成是
//   ~6.5us  detect 8 格（8 次占格字典查 + 每次新建临时 Array）
//   ~5.9us  tick_fast x2（两次跨语言 + 每次都整表 get_values() 拷回）
//   ~2.8us  write_input_bits（8 次「名字 -> slot」字典查）
//   ~2.0us  _read_sig_dir（3 次同上）
//   ~1.8us  read_output_bits（3 次同上）
//   ~1.9us  set_input("clk") x2
//    3.4us  真正的移动/转向
// 也就是说 90% 是字符串查表 + 跨语言 + 临时分配，不是业务计算。
// 本类把这些全部收进 C++：每拍只跨两次语言（read_sig_dir / step_high / step_low），
// 入参与返回值都是 int。
//
// 内部组合一个 SWExprEval（已有的原生表达式求值器），**直接读写它的 values**，
// 不再经过 GDScript 的值数组。语义与 SWLogicRuntime.tick_fast 逐位一致：
//   源电平全量摊进 values -> tick_once() -> 再摊 -> tick_once()
//
// 槽位口径：
//   - src[i]      ：第 i 个源的电平（与 SWLogicRuntime.src_levels 同序）
//   - in_slot[i]  ：第 i 个源在 values 里的下标（= prog.input_slots）
//   - clk_src     ：clk 的**源序号**（不是 slot），-1 = 没有 clk 口
//   - sig_off/flat：detect_sig_0..2 各自的输出 slot 组（CSR，多 net 按 OR 汇聚）
//   - res_src[i]  ：detect_res_i 的**源序号**，-1 = 未连接
//   - act_off/flat：各动作名的输出 slot 组（CSR，第 i 组对应 ACTION_NAMES[i]）
class SWRobotBeat : public RefCounted {
	GDCLASS(SWRobotBeat, RefCounted)

	Ref<SWExprEval> expr;

	std::vector<int32_t> src;
	std::vector<int32_t> in_slot;
	int32_t clk_src = -1;
	std::vector<int32_t> sig_off;
	std::vector<int32_t> sig_flat;
	std::vector<int32_t> res_src;
	std::vector<int32_t> act_off;
	std::vector<int32_t> act_flat;
	int32_t slot_count = 0;
	bool ready = false;

	// 把 src 全量摊进 expr->values（与 tick_fast 里那段 for 同口径）
	void _flush_sources();

protected:
	static void _bind_methods();

public:
	// tables[0..9] 依次为：
	//   expr        (SWExprEval) —— **已有的**原生求值器，必须已经 upload 过
	//                 表达式表与 lock 表；本类与 SWLogicRuntime 共用同一个实例，
	//                 所以寄存器/值缓冲天然一致，不需要两边同步
	//   in_slot     (PackedInt32Array) —— 源序号 -> values 下标
	//   src_init    (PackedInt32Array) —— 源初始电平
	//   clk_src     (int)              —— clk 的源序号，-1 = 无
	//   sig_off     (PackedInt32Array) —— detect_sig_* 的 CSR 偏移
	//   sig_flat    (PackedInt32Array) —— detect_sig_* 的 slot 扁平表
	//   res_src     (PackedInt32Array) —— detect_res_* 的源序号
	//   act_off     (PackedInt32Array) —— 动作名的 CSR 偏移
	//   act_flat    (PackedInt32Array) —— 动作名的 slot 扁平表
	//   slot_count  (int)
	//
	// ⚠ 只用一个 Array 形参：见 SWExprEval::upload 的注释——多个 packed array
	//   形参经过绑定层会在 x64 上破坏调用栈（实测 signal 11）。
	bool setup(const Array &p_tables);

	// 读方向码（0..7，相对朝向）：sig_0 权重 4 / sig_1 权重 2 / sig_2 权重 1。
	// 读的是**上一拍**的输出电平（必须在本次 step_high 之前调用）。
	int32_t read_sig_dir() const;

	// 高相位：写 8 位检测码 -> clk=0 摊源+tick -> clk=1 摊源+tick -> 读动作位图。
	// 返回动作位图（第 i 位 = ACTION_NAMES[i] 的电平）。
	int32_t step_high(int32_t p_code);

	// 低相位：只把 clk 回落成 0（**不 tick**，与 set_input("clk", 0) 同口径）
	void step_low();

	// 只读当前动作位图（不改状态；排障 / 对拍用）
	int32_t read_action_mask() const;

	// 灌寄存器初值（读档 / reset 后调用一次）
	void init_reg_state(const PackedInt32Array &p_q, const PackedInt32Array &p_last_clk);
	// 灌拍前槽位基线（读档时让第一拍的 D 采样与旧世界对齐）
	void init_prev(const PackedInt32Array &p_slots);
	// 回到上电态（源全 0、Q 全 0、时钟相位未对齐）
	void reset();

	PackedInt32Array get_values() const;
	PackedInt32Array get_lock_state() const;
	int32_t get_src_level(int32_t p_i) const;
	// 改一个源电平（玩家拨开关 / 面板写输入口时用；clk 由 step_high/step_low 自己驱动）
	void set_src(int32_t p_i, int32_t p_level);
	int32_t get_slot_count() const { return slot_count; }
	bool is_ready() const { return ready; }
};

#endif // SW_ROBOT_BEAT_H
