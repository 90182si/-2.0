#ifndef SW_CIRCUIT_JIT_H
#define SW_CIRCUIT_JIT_H

#include <godot_cpp/classes/ref_counted.hpp>
#include <godot_cpp/variant/array.hpp>
#include <godot_cpp/variant/packed_byte_array.hpp>
#include <godot_cpp/variant/packed_int32_array.hpp>
#include <godot_cpp/variant/string.hpp>

#include <cstdint>
#include <string>
#include <utility>
#include <vector>

namespace godot {

// 电路 → x64 机器码 JIT。
//
// 把整张电路编译成一段机器码：每个 slot 是缓冲里的一个字节，AND/NOT/ALIAS 各 1~3 条
// 指令。一个 clk 周期 = 两次 CALL 进这段代码（低相位 clk=0 / 高相位 clk=1）。
// 与 SWGateEval 的解释式求值相比，省掉了逐门的分派与查表。
//
// 语义（与 gdext/src/sw_gate_eval.cpp 对齐）：
//   * 门按表序求值；OP_NOT dst=!a；OP_AND dst=a&..&d（源数<=0 → 恒 0）；
//     OP_ALIAS dst=a；多源 AND 编译期折成两两 AND（临时 slot 追加在 slot_count 之后）。
//   * 时钟上升沿（快照里 clk==0 且本拍 clk==1）时 REG 锁存 prev[D]。
//   * 计数器在同一个沿二进制自增。
//   * 快照 = 每拍门组结束时的 slot 值。
//
// 只支持 Windows x64；其他平台 compile() 返回 ERR_UNAVAILABLE。

class SWCircuitJit : public RefCounted {
	GDCLASS(SWCircuitJit, RefCounted)

public:
	SWCircuitJit();
	~SWCircuitJit();

	// 编译。所有表打包成一个 Array（拆成多个 packed array 形参会坏栈）：
	//   [0] gates        每条门 8 个 int32：[op, dst, level, nsrc, s0, s1, s2, s3]
	//   [1] op_count     门条数（<=0 时按 gates.size()/8）
	//   [2] slot_count
	//   [3] in_slots     INPUT 目标 slot
	//   [4] out_slots    OUTPUT 源 slot
	//   [5] reg_q        REG 的 Q slot
	//   [6] reg_d        REG 的 D slot
	//   [7] reg_c        REG 的 CLK slot
	//   [8] clk_slots    CLOCK 写的 slot
	//   [9] cntr_dst     计数器位 slot（低位在前，整体一张表）
	//   [10] cntr_off    每个计数器在 cntr_dst 里的起点
	//   [11] cntr_len    每个计数器的位宽
	//   [12] alu_ops     ALU 节点运算码（必须按依赖序）
	//   [13] alu_dst
	//   [14] alu_off
	//   [15] alu_n
	//   [16] alu_src
	Error compile(const Array &tables);
	int64_t rd64(int64_t p_base, int32_t p_off) const; // 调试（收尾删）
	void wr64(int64_t p_base, int32_t p_off, int64_t p_val) const; // 调试（收尾删）

	bool is_ready() const { return ready; }
	int32_t get_code_size() const { return (int32_t)code.size(); }

	// 跑 n 个完整 clk 周期
	int32_t run(int32_t p_cycles, const PackedByteArray &p_inputs = PackedByteArray());
	// 跑 n 个半拍（单次求值），逐拍核对用
	int32_t run_phases(int32_t p_phases, const PackedByteArray &p_inputs = PackedByteArray());

	PackedByteArray get_state() const;
	// 只取 OUT 端口区（每个输出元件 1 字节，顺序同 out_slots），供主线程每帧刷新 LED。
	// 不碰 slot 表，开销 = 输出个数。
	PackedByteArray get_outputs() const;
	int32_t get_output_count() const { return (int32_t)out_slots.size(); }
	int32_t get_input_count() const { return (int32_t)in_slots.size(); }
	void set_state(const PackedByteArray &p_state);
	void reset_state();
	bool copy_state_from(const Ref<SWCircuitJit> &p_other);

	// 机器码 hex 转储
	PackedByteArray dump_code_bytes() const;
	Array self_test();
	String describe_layout() const;
	// 调试：读 JIT 镜像里 inp / param 区（只读，给无头探针用）
	PackedByteArray debug_inp() const;
	PackedByteArray debug_param() const;
	int64_t debug_timeimg(int64_t p_mem, int32_t p_n, int64_t p_entry); // 调试（收尾删）
	int64_t debug_imgptr() const; // 调试（收尾删）
	void debug_write(int64_t p_dst, const PackedByteArray &p_src); // 调试（收尾删）
	Variant call(const String &p_name, const Array &p_args) const; // 调试（收尾删）
	int64_t debug_imagemalloc(int64_t p_src, int64_t p_n); // 调试（收尾删）
	int64_t debug_movecode(int64_t p_src, int64_t p_n, int64_t p_dst, int32_t p_shift); // 调试（收尾删）
	void debug_set_field(int32_t p_which, int64_t p_val); // 调试（收尾删）
	PackedInt32Array debug_diff_run(int32_t p_cycles, const PackedByteArray &p_inputs = PackedByteArray());
	PackedInt32Array debug_diff_run2(int32_t p_cycles, const PackedByteArray &p_inputs);
	// 子线程模式：镜像尺寸查询（bind_external_buf 已废弃，保留接口以免旧脚本调用报错）
	int32_t get_region_size() const;
	int32_t get_data_size() const;
	bool bind_external_buf(int64_t p_ptr) const;
	void unbind_external_buf() const;
	// 子线程用镜像：返回入口（FnTy），配 region_data/region_inp/region_out/region_param
	int64_t alloca_region() const;
	void free_region(int64_t p_fn) const;
	int64_t region_data(int64_t p_fn) const;
	int64_t region_inp(int64_t p_fn) const;
	int64_t region_out(int64_t p_fn) const;
	int64_t region_param(int64_t p_fn) const;
	// 诊断：int3 等价物（让进程以断点异常退出，抓挂在 run 内部的死循环）
	void debug_trap(int32_t p_code) const;
	// 带护栏的运行：只搬镜像（entry 来自 alloca_region，数据指针由 region_* 提供），
	// 本对象不跑代码。返回 [0]=执行后 RSP 变化  依次 8 个普通寄存器
	// 其次是 8 个 XMM 寄存器：[1..8]=rsp,rax,rbx,rcx,rdx,rsi,rdi,rbp
	// 再是 [9..16]=r8..r15 的低 16 字节指纹：[17..24]=xmm0..xmm7 低 16 字节指纹
	Array debug_guard_run(int64_t p_entry, int32_t p_cycles, const PackedByteArray &p_inputs);
	// 自造一块对齐裸内存（子线程用，不受 COW/引用计数影响）
	int64_t alloca_data_buf() const;
	void free_data_buf() const;
	String get_errors() const { return current_errors; }
	// 调试（收尾删）：实验镜像（compile 后随即用，本对象只做纯 CPU 数据）
	int32_t dbg_image_code() const { return image_code_cached; }
	int32_t dbg_data_size() const { return data_size; }
	int32_t dbg_region_size() const { return region_size; }
	int32_t dbg_inp_ofs() const { return rp_inp_ofs; }
	int32_t dbg_out_ofs() const { return rp_out_ofs; }
	int32_t dbg_param_ofs() const { return rp_param_ofs; }
	int32_t dbg_state_size() const { return _state_size(); }
	int32_t dbg_in_count() const { return (int32_t)in_slots.size(); }
	int32_t dbg_out_count() const { return (int32_t)out_slots.size(); }
	bool dbg_need_state() const { return need_state; }
	PackedInt32Array dbg_prev_slots() const { PackedInt32Array r; r.resize((int)prev_slots.size()); for (size_t i = 0; i < prev_slots.size(); i++) r.set((int)i, prev_slots[i]); return r; }

	static constexpr int32_t OP_NOT = 1;
	static constexpr int32_t OP_AND = 2;
	static constexpr int32_t OP_REG = 3;
	static constexpr int32_t OP_ALIAS = 4;
	static constexpr int32_t EX_NOT = 1;
	static constexpr int32_t EX_AND = 2;
	static constexpr int32_t EX_CONST = 3;
	static constexpr int32_t EX_ALIAS = 4;
	static constexpr int32_t EX_OR = 5;
	static constexpr int32_t EX_XOR = 6;
	static constexpr int32_t EX_MUX = 7;
	static constexpr int32_t MAX_SLOTS = 262144;

	static constexpr int32_t MAX_CYCLES = 1 << 24;
	static constexpr int32_t MAX_PHASES = 1 << 24;

protected:
	static void _bind_methods();

private:
	// 原语种类
	enum : int32_t { PI_INPUT = -1, PI_GATE = 0, PI_OUTPUT = -2, PI_REG = -3, PI_CLOCK = -4, PI_COUNTER = -5 };

	struct Prim {
		int32_t kind = 0;
		int32_t ex_op = 0;
		int32_t st = -1;
		std::vector<int32_t> slots;
	};

	typedef void *(__cdecl *FnTy)(void *sret, const void *inp, void *out, const void *param);

	Error _normalize(const Array &t);
	Error _build_prims();
	Error _emit_program();
	void _fail(const String &m);
	void _flush_errors();
	void _reset_native();
	int32_t _state_size() const;
	int32_t st_out_ofs() const;
	int32_t st_prev_ofs() const;
	uint8_t *_runtime_buf() const;
	void _set_buf_base(int32_t base);

	// 规范化后的电路
	int32_t slot_count = 0;
	int32_t final_slot_count = 0;
	std::vector<int32_t> gates;
	int32_t gate_count = 0;
	std::vector<int32_t> in_slots, out_slots;
	std::vector<int32_t> reg_q, reg_d, reg_c, clk_slots;
	std::vector<int32_t> cntr_flat, cntr_off, cntr_len;
	std::vector<int32_t> alu_ops, alu_dst, alu_off, alu_n, alu_src;
	std::vector<Prim> prims;
	std::vector<int32_t> state_kind;
	std::vector<int32_t> state_owner;
	int32_t reg_count = 0;
	int32_t cntr_count = 0;
	int32_t state_count = 0;
	int32_t state_words = 0;
	bool has_clock = false;
	// 有寄存器/计数器/显式 CLOCK 才需要 prev 快照与两相位；纯组合只要一个相位
	bool need_state = false;
	// prev 只需要这几个槽：寄存器/计数器的 clk 与 D。快照量从 slot_count 降到寄存器数。
	std::vector<int32_t> prev_slots;

	// 代码与数据
	std::vector<uint8_t> code;
	std::vector<std::pair<size_t, int32_t>> fixups;
	size_t fn_body = 0;
	size_t fn_raise = 0;
	int32_t buf_off = 0;
	int32_t rp_inp_ofs = 0;
	int32_t rp_out_ofs = 0;
	int32_t rp_param_ofs = 0;
	int32_t rp_debug_bytes = 16; // 调试期 param 区可读长度
	int32_t image_code_cached = 0; // 调试（收尾删）
	int32_t buf_shape_cached = 0; // 调试（收尾删）
	int32_t idata_cached = 0; // 调试（收尾删）
	int32_t odata_cached = 0; // 调试（收尾删）
	void *debug_cached[2] = { nullptr, nullptr }; // 调试（收尾删）
	uint8_t *debug_fn_override = nullptr; // 调试（收尾删）
	int32_t data_size = 0;
	int32_t region_size = 0;
	void *_region = nullptr;
	// 外部数据缓冲区（子线程模式）：非空时状态/输入/输出/参数全落在它里面，
	// 代码仍在 _region。指针必须 8 字节对齐且容量 >= max(region_size, data_size)。
	uint8_t *ext_buf = nullptr;
	bool ready = false;
	std::vector<std::string> errors;
	String current_errors;
};

} // namespace godot

#endif // SW_CIRCUIT_JIT_H
