#ifndef SW_BIT_BATCH_EVAL_H
#define SW_BIT_BATCH_EVAL_H

#include <godot_cpp/classes/ref_counted.hpp>
#include <godot_cpp/variant/array.hpp>
#include <godot_cpp/variant/packed_byte_array.hpp>
#include <godot_cpp/variant/packed_int32_array.hpp>
#include <godot_cpp/variant/packed_int64_array.hpp>

#include <cstdint>
#include <memory>
#include <vector>

using namespace godot;

// 位切片机器码编译器（定义在 .cpp：头文件不暴露 x64 编码细节）。
// 把本类的段表编译成**一相位一条直线函数**，全字模式下一次调用跑完所有字。
class SWBitSliceJit;

// 位平面批量求值器：同一份表达式段表上同时跑 N 个实例（每 64 位字的第 b 位 = 第 b 台）。
//
// 与 GDScript 版 SWBitBatch._eval() 语义逐位一致，只是把「段 → 条 → 字」三重循环
// 搬到 C++。GDScript 解释器里实测 31ns/槽，原生纯指针算术约 2ns/槽（~15 倍）。
//
// 缓冲所有权约定：buf 仍归 GDScript（实体层 flush_res_codes / fill_flat / _transpose
// 都直接读写 bb.buf，不能收进 C++）。每次 eval 按值收 buf、原地求值后返回：
// PackedInt64Array 写时复制，ptrw() 触发一次整块 detach（每遍一次 memcpy），
// 返回值在 GDScript 侧 `buf = ...` 只是引用交换，不再拷贝。
//
// ⚠ 段表内部全部用 std::vector 存副本，不缓存 PackedArray 裸指针：
//   PackedArray 底层缓冲在赋值/写时复制时迁移，跨调用缓存指针会悬空
//   （sw_expr_eval.h 里记过实测段错误）。
class SWBitBatchEval : public RefCounted {
	GDCLASS(SWBitBatchEval, RefCounted)

	// 运算类型（与 SWExprProgram 的 EX_* 一致）
	enum {
		EX_NOT = 1,
		EX_AND = 2,
		EX_CONST = 3,
		EX_ALIAS = 4,
	};

	// 分段执行表（upload 时拷成 std::vector，生命周期自持）
	std::vector<int32_t> seg_kind;
	std::vector<int32_t> seg_start;
	std::vector<int32_t> seg_count;
	std::vector<int32_t> seg_dst;
	std::vector<int32_t> seg_src0;
	std::vector<int32_t> seg_src1;
	std::vector<int32_t> seg_n;
	std::vector<int32_t> seg_off;
	std::vector<int32_t> seg_const;
	std::vector<int32_t> src_flat;
	// 附加写目标：同一表达式服务的其余 slot 跟着主目标走
	std::vector<int32_t> extra_start;
	std::vector<int32_t> extra_dst;
	std::vector<int32_t> primary;
	int32_t expr_count = 0;
	bool uploaded = false;
	// 寄存器元数据（upload_regs 灌入）：每寄存器 [q_slot, clk_slot, d_slot]，-1 = 无
	std::vector<int32_t> reg_meta;
	int32_t reg_count = 0;
	bool regs_uploaded = false;
	// 全字模式的下标表（0..words-1），复用避免每遍分配
	std::vector<int32_t> all_words;
	// 整拍内部的活跃字列表（稳态跳过）：锁存翻 Q 的被跳过字会补进来，
	// 第二遍组合要用更新后的列表（与 GDScript 版 _wl 语义一致）
	std::vector<int32_t> work_words;

protected:
	static void _bind_methods();

public:
	// unique_ptr<SWBitSliceJit> 需要在 .cpp 里看到完整类型（MSVC 对 inline 构造/析构
	// 也会生成删除路径，前向声明不够）——构造与析构都放 .cpp。
	SWBitBatchEval();
	~SWBitBatchEval();

	// 灌入执行表（编译期一次）。tables 布局与 SWExprEval::upload 完全一致：
	//   [0..12] = seg_kind, seg_start, seg_count, seg_dst, seg_src0, seg_src1,
	//             seg_n, seg_off, seg_const, src_flat, extra_start, extra_dst, primary
	//   [13]    = expr_count（int）
	// ⚠ 只用一个 Array 形参：13 个 packed array 形参经绑定层会坏栈（signal 11，
	//   见 SWExprEval::upload 注释）。按值传 Array，不用 const Array &。
	bool upload(Array p_tables);

	// 灌入寄存器元数据（整拍 tick_planes 用）：[q_slots, clk_slots, d_slots]，
	// 三张等长 PackedInt32Array，按寄存器序号对齐；-1 = 该口不存在。
	// 同样单 Array 传参（多 packed array 形参坏栈）。
	bool upload_regs(Array p_regs);

	// 整拍下沉：D 快照 → Q 写回 → 组合 → 不动点比对 → 锁存（Q 翻了再跑一遍）
	// → 稳态簿记，与 GDScript 版 SWBitBatch.tick() 逐位一致。
	// p_planes 布局（进/出同序，按值收、ptrw 各触发一次 COW detach，接回即引用交换）：
	//   [0] buf      [1] d_snap   [2] reg_q    [3] reg_clk  [4] reg_valid
	//   [5] _wsnap   [6] _wact   [7] _wdirty  [8] _wchg
	// p_words/p_slot_count：平面尺寸；p_steady：字级稳态跳过开关。
	// 平面所有权仍归 GDScript（write_slot_bit/clear_bit/flush 直写等入口不变）。
	// ⚠ p_steady=false 时 _wsnap 平面不参与求值，内部也不会对它 ptrw()：
	//   调用方传原数组即可，不会白白 detach 一份 buf 大小的拷贝。
	Array tick_planes(Array p_planes, int32_t p_words, int32_t p_slot_count, bool p_steady);

	// 整拍打包：clk 整字写 0 → 走一遍整拍 → clk 整字写 1 → 再走一遍。
	// 一次跨语言调用跑完两个相位，语义与「clk=0 tick_planes(); clk=1 tick_planes()」
	// 逐位一致（test_bit_batch_multi 对拍把关）。省的是每拍第二次 Array 往返与
	// 九张平面的二次 detach —— 上千台时这一份搬运能占到每拍成本的一半。
	// p_clk_slot 必须是真正的时钟源 slot（写 clk 不记脏，与组层 fill_flat 同口径）。
	Array tick_beat(Array p_planes, int32_t p_words, int32_t p_slot_count, bool p_steady,
			int32_t p_clk_slot);

	// 裸指针版整拍：给组级胶水（SWBitBatchGlue）在**同一次跨语言调用**里
	// 连跑多条子电路用，避免 C++ 内部再走一次 Array 打包 + COW detach。
	// 参数与 tick_planes 的九张平面一一对应，调用方保证尺寸足够。
	// 返回 true = 本拍锁存翻了 Q（级联胶水用它决定要不要跑确认轮：
	// Q 未变时重复求值必然得到同一结果，确认轮可省）。
	bool tick_raw(int64_t *buf, int64_t *dsnap, int64_t *rq, int64_t *rclk,
			int64_t *rvalid, int64_t *wsnap, uint8_t *wact, uint8_t *wdirty,
			uint8_t *wchg, int32_t p_words, int32_t p_slot_count, bool p_steady);

	// 一遍组合求值（不含快照/Q 写回/锁存，那些仍由 GDScript 侧做）。
	// p_buf    : slot_count * words 的位平面（按值收，ptrw 触发一次 COW detach）
	// p_words  : 每 slot 的字数
	// p_active : 活跃字下标（稳态跳过用）；**空 = 全部字**
	// 返回求值后的 buf，调用方 `buf = ev.eval(buf, words, active)` 接回。
	PackedInt64Array eval(PackedInt64Array p_buf, int32_t p_words, PackedInt32Array p_active);

	bool is_ready() const { return uploaded; }
	bool regs_ready() const { return regs_uploaded; }
	int32_t get_expr_count() const { return expr_count; }
	int32_t get_reg_count() const { return reg_count; }

	// 位切片 JIT 开关（默认开）。关闭后全走解释器 eval_pass，
	// 供测试做「机器码 vs 解释器」逐位对拍，不改变产品路径。
	void set_jit_enabled(bool p_on) { jit_off = !p_on; }
	bool is_jit_enabled() const { return !jit_off; }
	// 已编译机器码字节数（0 = 本对象还没编译）。诊断/面板用。
	int32_t get_jit_code_bytes() const;

private:
	friend class SWBitSliceJit;
	// 一遍组合求值（裸指针版，eval 与 tick_planes 共用）：
	// wx/wn = 本遍要算的字列表；slot_cap = buf 容量（slot 数）
	void eval_pass(int64_t *buf, int32_t w, int32_t slot_cap, const int32_t *wx, int32_t wn);

	// 全字模式的机器码就绪判定（懒编译：(w, sc) 变了才重编）。
	// 返回 false → 本遍走解释器（partial 活跃字 / 编译失败 / 显式关闭）。
	bool _jit_ready(int32_t w, int32_t sc);

	std::unique_ptr<SWBitSliceJit> jit_;
	int32_t jit_w = 0;
	int32_t jit_sc = 0;
	bool jit_dead = false; // 编译失败（内存不足/代码过大）后永久回退解释器
	bool jit_off = false;  // set_jit_enabled(false)：对拍/诊断用
};

#endif // SW_BIT_BATCH_EVAL_H