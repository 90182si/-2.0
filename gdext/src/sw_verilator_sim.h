#ifndef SW_VERILATOR_SIM_H
#define SW_VERILATOR_SIM_H

#include <godot_cpp/classes/ref_counted.hpp>
#include <godot_cpp/variant/array.hpp>
#include <godot_cpp/variant/string.hpp>
#include <godot_cpp/variant/packed_int32_array.hpp>
#include <godot_cpp/variant/packed_string_array.hpp>

#include <cstdint>
#include <string>
#include <vector>

using namespace godot;

// Verilator 模型的动态加载壳。
//
// 设计要点（为什么不静态链 Verilator）：
//   1. 每份电路都是一个独立 DLL（tools/verilator/build_model.ps1 产出），
//      电路改了只重编那一个模型，不碰 GDExtension（后者几十秒起步）。
//   2. 没装 Verilator 的机器上游戏照常跑：本类 detach 后 is_ready() 为 false，
//      调用方退回 GDScript 解释器（sw_signal_eval_cpu.gd），不会崩。
//   3. C ABI 只有裸指针和 int，没有跨模块 C++ 对象析构 / CRT 不匹配问题
//      （/MT 与 /MD 混用会 LNK2038 或运行期崩）。
//
// ABI 契约见 tools/verilator/sim.h（abi_version == 1）。本壳在 attach 时
// 校验版本号，不符直接放弃而不是硬用。
//
// 端口下标口径：输入/输出**各自**从 0 编号，顺序与 Verilog module 头的端口
// 出现顺序一致，也就是与 SWBigCircuit.merge() 返回的 ports 顺序一致。
class SWVerilatorSim : public RefCounted {
	GDCLASS(SWVerilatorSim, RefCounted)

	void *module = nullptr; // LoadLibrary 句柄

	// 函数指针（与 tools/verilator/sim.h 的 swsim_* 一一对应；
	// 存成 void* 是为了不让这个头文件把 sim.h 拉进 include 路径）
	void *fn_create = nullptr;
	void *fn_destroy = nullptr;
	void *fn_header = nullptr;
	void *fn_port_index = nullptr;
	void *fn_reset = nullptr;
	void *fn_set_in = nullptr;
	void *fn_get_out = nullptr;
	void *fn_tick = nullptr;

	void *sim = nullptr; // 模型实例
	int32_t in_count = 0;
	int32_t out_count = 0;
	String path;
	String last_error;

	// 每拍复用的输入缓冲，避免反复分配（值按端口下标存）
	std::vector<int32_t> in_vals;
	std::vector<int32_t> out_vals;

	void _detach();

protected:
	static void _bind_methods();

public:
	SWVerilatorSim() {}
	~SWVerilatorSim();

	// 加载模型 DLL。返回 bool：true = 可仿真。
	// 失败时 get_last_error() 给出原因，调用方应退回解释器。
	bool attach(const String &p_path);
	void detach();

	bool is_ready() const { return sim != nullptr; }
	int32_t get_in_count() const { return in_count; }
	int32_t get_out_count() const { return out_count; }
	String get_path() const { return path; }
	String get_last_error() const { return last_error; }

	// 名字 -> 下标，找不到返回 -1
	int32_t port_index(const String &p_name, bool p_is_output) const;

	// 上电态：输入全 0，跑一次组合收敛
	void reset();

	// 写一个输入并立即 eval 一次（低相位），供 tick 之前用。
	// 只写不 eval 的版本是 set_in_quiet：批量写输入后由 tick 统一 eval。
	void set_in(int32_t p_idx, int32_t p_val);
	void set_in_quiet(int32_t p_idx, int32_t p_val);

	// 推一拍：clk 低 eval -> clk 高 eval（与引擎一拍 = 一个上升沿一致）
	void tick();

	// 直问模型取输出（组合输出随 set_in 立刻生效，所以不读缓存）
	int32_t get_out(int32_t p_idx);

	// 批量入口（跨语言只走一次，热路径用）：
	//   vals 按端口下标排列，长度不足的补 0；写完后推一拍，返回全部输出
	PackedInt32Array step(const PackedInt32Array &p_in_vals);

	// 一次取回全部输出电平（不打拍）
	PackedInt32Array read_outputs() const;
};

#endif // SW_VERILATOR_SIM_H