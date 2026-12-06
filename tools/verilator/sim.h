#ifndef SW_VERILATOR_SIM_H
#define SW_VERILATOR_SIM_H

// ============================================================================
// Verilator 模型的 C ABI（跨 DLL 边界用，故意只用 C 类型）
// ============================================================================
//
// 为什么是 C ABI 而不是直接把 Verilator 生成的 C++ 类暴露给 godot-cpp：
//   1. Verilator 生成的 V<top>.h 依赖 verilated.h，而 verilated 运行时要和
//      模型一起编译；把它静态链进 sw_expr_eval.dll 意味着每改一次电路都要
//      重编整个 GDExtension（几十秒），开发期完全没法用。
//   2. C ABI 只有裸指针 + int，没有 C++ 对象跨模块析构 / CRT 不匹配
//      （/MT 与 /MD 混用会 LNK2038 或运行期崩）的问题。
//   3. 加载壳用 LoadLibrary/GetProcAddress 动态取符号，没有模型时游戏照常跑，
//      只是那台机器退回 GDScript 解释器（sw_signal_eval_cpu.gd）。
//
// 生成侧（`verilator --cc` 之后由 tools/verilator 下的模板生成）需要实现
// 下列 7 个函数，符号名必须完全一致（extern "C"，不要 name mangling）：
//
//   void* swsim_create(void)
//   void  swsim_destroy(void* h)
//   int   swsim_port_count(void* h, int is_output)
//   int   swsim_port_index(void* h, const char* name)
//   void  swsim_reset(void* h)
//   void  swsim_set_in(void* h, int idx, int val)
//   int   swsim_get_out(void* h, int idx)
//   void  swsim_tick(void* h)
//
// 端口下标口径：is_output=0 取输入，1 取输出；下标是**该侧单独编号**的，
// 与 GDScript 侧 SWBigCircuit.merge() 返回的 ports 顺序一一对应。

#include <stdint.h>

#ifdef _WIN32
#define SWSIM_EXPORT __declspec(dllexport)
#define SWSIM_CALL __cdecl
#else
#define SWSIM_EXPORT __attribute__((visibility("default")))
#define SWSIM_CALL
#endif

#ifdef __cplusplus
extern "C" {
#endif

#define SWSIM_ABI_VERSION 1

typedef void *swsim_handle;

// 结构体一次取回的握手信息：版本不符就让加载壳直接放弃，别硬用
typedef struct swsim_header {
	int32_t abi_version; // 必须 == SWSIM_ABI_VERSION
	int32_t in_count; // 输入端口数
	int32_t out_count; // 输出端口数
	int32_t reserved; // 对齐用，写 0
} swsim_header;

typedef struct swsim_api {
	int32_t abi_version;

	void *(SWSIM_CALL *create)(void);
	void (SWSIM_CALL *destroy)(swsim_handle h);

	// 取端口表的握手信息（create 之后调用一次）
	void (SWSIM_CALL *header)(swsim_handle h, swsim_header *out);

	// 名字 -> 下标，找不到返回 -1
	int (SWSIM_CALL *port_index)(swsim_handle h, const char *name, int is_output);

	void (SWSIM_CALL *reset)(swsim_handle h);

	// 写一个输入（is_output 恒为 0 的含义：这是模型输入）
	void (SWSIM_CALL *set_in)(swsim_handle h, int idx, int val);

	// 读一个输出
	int (SWSIM_CALL *get_out)(swsim_handle h, int idx);

	// 推一拍：内部做 clk 低 -> eval -> clk 高 -> eval
	void (SWSIM_CALL *tick)(swsim_handle h);
} swsim_api;

// 模型 DLL 必须导出这个函数，加载壳一次拿全所有入口。
// 返回 0 表示成功（*out 已填好）；返回 -1 表示 ABI 版本不符。
SWSIM_EXPORT int SWSIM_CALL swsim_get_api(int32_t abi_version, swsim_api *out);

#ifdef __cplusplus
}
#endif

#endif // SW_VERILATOR_SIM_H