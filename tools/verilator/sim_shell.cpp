// ============================================================================
// Verilator 模型的 C ABI 外壳模板
// ============================================================================
//
// 这个文件**不是**给 GDExtension 用的，而是给「每份生成出来的电路 DLL」用的：
//   verilator --cc big_circuit.v --top-module big_circuit --Mdir obj_dir
//   （然后由 tools/verilator/build_model.ps1 把 obj_dir/*.cpp + 本文件 + verilated.cpp
//     一起编成 big_circuit.dll）
//
// 端口表怎么来：build_model.ps1 会解析 Verilog 的 module 头，得到输入/输出端口
// 名与顺序，生成一段 `#define SWSIM_IN_COUNT n` / `SWSIM_OUT_COUNT m` 与两个
// 名字数组（见下面 SW_IN_NAMES / SW_OUT_NAMES 的用法）。顺序必须与
// GDScript 侧 SWBigCircuit.merge() 返回的 ports 完全一致——两边都由同一份
// module 头产生，所以天然对齐。
//
// 拍的语义（与引擎的 clk 口径一致）：
//   引擎一拍 = 一次上升沿。所以 tick 里做
//     clk=0; eval();   // 组合逻辑在低电平先稳定，保证寄存器 D 端拿到新值
//     clk=1; eval();   // 上升沿采样
//   等价于现有 GDScript 解释器 tick 里「摊源 -> tick -> 摊源 -> tick」两次求值。

#include "sim.h"

#include "Vbig_circuit.h"
#include "verilated.h"

#include <cstring>
#include <map>
#include <string>
#include <vector>

// Verilated 运行时在没有接入 SystemC 时会引用这个外部符号，必须由使用者提供，
// 否则链接阶段报 LNK2019 未解析的外部符号 ?sc_time_stamp。
double sc_time_stamp() { return 0; }

// 由 build_model.ps1 生成、并以 /FI 强制包含进来的端口表：
//   SWSIM_IN_COUNT / SWSIM_OUT_COUNT、SW_IN_NAMES[] / SW_OUT_NAMES[]、
//   _SWSIM_APPLY_IN(idx, v) 与 _SWSIM_CAPTURE_OUT()
// 这里不写 #include，因为 /FI 已经保证它在任何 #include 之前展开；
// 若有人脱离脚本单独编译本文件，下面这两个兜底定义让它至少不会报未声明。
#ifndef SWSIM_IN_COUNT
#define SWSIM_IN_COUNT 0
#define SWSIM_OUT_COUNT 0
extern const char *const SW_IN_NAMES[1];
extern const char *const SW_OUT_NAMES[1];
#define _SWSIM_APPLY_IN(idx, v) ((void)(idx), (void)(v))
#define _SWSIM_CAPTURE_OUT() ((void)0)
#endif

namespace {

struct Impl {
	Vbig_circuit *dut = nullptr;
	std::vector<int> in_vals;
	std::vector<int> out_vals;
	// 名字 -> 下标（两侧各一份）
	std::map<std::string, int> in_idx;
	std::map<std::string, int> out_idx;
};

Impl *as_impl(swsim_handle h) {
	return static_cast<Impl *>(h);
}

} // namespace

extern "C" {

SWSIM_EXPORT swsim_handle SWSIM_CALL swsim_create(void) {
	Verilated::commandArgs(0, (const char **)nullptr);
	Impl *im = new Impl();
	im->dut = new Vbig_circuit();
	im->in_vals.assign(SWSIM_IN_COUNT, 0);
	im->out_vals.assign(SWSIM_OUT_COUNT, 0);
	for (int i = 0; i < SWSIM_IN_COUNT; ++i) {
		im->in_idx[SW_IN_NAMES[i]] = i;
	}
	for (int i = 0; i < SWSIM_OUT_COUNT; ++i) {
		im->out_idx[SW_OUT_NAMES[i]] = i;
	}
	return static_cast<swsim_handle>(im);
}

SWSIM_EXPORT void SWSIM_CALL swsim_destroy(swsim_handle h) {
	Impl *im = as_impl(h);
	if (!im) {
		return;
	}
	delete im->dut;
	delete im;
}

SWSIM_EXPORT void SWSIM_CALL swsim_header(swsim_handle h, swsim_header *out) {
	(void)h;
	if (!out) {
		return;
	}
	out->abi_version = SWSIM_ABI_VERSION;
	out->in_count = SWSIM_IN_COUNT;
	out->out_count = SWSIM_OUT_COUNT;
	out->reserved = 0;
}

SWSIM_EXPORT int SWSIM_CALL swsim_port_index(swsim_handle h, const char *name, int is_output) {
	Impl *im = as_impl(h);
	if (!im || !name) {
		return -1;
	}
	const std::map<std::string, int> &m = is_output ? im->out_idx : im->in_idx;
	std::map<std::string, int>::const_iterator it = m.find(std::string(name));
	return it == m.end() ? -1 : it->second;
}

SWSIM_EXPORT void SWSIM_CALL swsim_reset(swsim_handle h) {
	Impl *im = as_impl(h);
	if (!im) {
		return;
	}
	// 上电态：输入全 0、时钟低，跑一次让组合逻辑收敛
	for (int i = 0; i < SWSIM_IN_COUNT; ++i) {
		im->in_vals[i] = 0;
	}
	im->dut->clk = 0;
	im->dut->eval();
}

SWSIM_EXPORT void SWSIM_CALL swsim_set_in(swsim_handle h, int idx, int val) {
	Impl *im = as_impl(h);
	if (!im || idx < 0 || idx >= SWSIM_IN_COUNT) {
		return;
	}
	const int v = val ? 1 : 0;
	im->in_vals[idx] = v;
	// 端口宏 _SWSIM_APPLY_IN 里用的是裸名 dut，这里给它一个函数内别名
	Vbig_circuit *dut = im->dut;
	switch (idx) {
		// clk 不在这里写：tick 自己驱动低 -> 高，外部写 clk 会被下一拍覆盖，
		// 所以 SW_IN_NAMES 里即使有 clk，也走下面 default 的「忽略」
		default:
			_SWSIM_APPLY_IN(idx, v);
			break;
	}
}

SWSIM_EXPORT int SWSIM_CALL swsim_get_out(swsim_handle h, int idx) {
	Impl *im = as_impl(h);
	if (!im || idx < 0 || idx >= SWSIM_OUT_COUNT) {
		return 0;
	}
	return im->out_vals[idx] ? 1 : 0;
}

SWSIM_EXPORT void SWSIM_CALL swsim_tick(swsim_handle h) {
	Impl *im = as_impl(h);
	if (!im) {
		return;
	}
	// 低电平：组合逻辑先稳定（寄存器 D 端拿到本拍的新值）
	// 端口宏里的裸名 dut / out_vals，这里给函数内别名
	Vbig_circuit *dut = im->dut;
	std::vector<int> &out_vals = im->out_vals;
	im->dut->clk = 0;
	im->dut->eval();
	// 上升沿：采寄存器
	im->dut->clk = 1;
	im->dut->eval();
	// 拍末把输出抓进缓冲（get_out 只读缓冲，避免每帧反复摸 dut 成员）
	_SWSIM_CAPTURE_OUT();
}

SWSIM_EXPORT int SWSIM_CALL swsim_get_api(int32_t abi_version, swsim_api *out) {
	if (!out) {
		return -1;
	}
	if (abi_version != SWSIM_ABI_VERSION) {
		return -1;
	}
	out->abi_version = SWSIM_ABI_VERSION;
	out->create = &swsim_create;
	out->destroy = &swsim_destroy;
	out->header = &swsim_header;
	out->port_index = &swsim_port_index;
	out->reset = &swsim_reset;
	out->set_in = &swsim_set_in;
	out->get_out = &swsim_get_out;
	out->tick = &swsim_tick;
	return 0;
}

} // extern "C"