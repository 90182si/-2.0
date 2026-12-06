// 测试用的假 Verilator 模型：不依赖 verilator，只有 C ABI 的 swsim_* 符号。
// 行为：一个带寄存器的电路 —— out0 = NOT(in0)，out1 = 上一拍的 out0（寄存器）。

#include "sim.h"

extern "C" {

static struct State {
	int in0;
	int q0;
} g_state;

SWSIM_EXPORT swsim_handle SWSIM_CALL swsim_create(void) {
	State *s = new State();
	s->in0 = 0;
	s->q0 = 0;
	return (swsim_handle)s;
}

SWSIM_EXPORT void SWSIM_CALL swsim_destroy(swsim_handle h) {
	delete (State *)h;
}

SWSIM_EXPORT void SWSIM_CALL swsim_header(swsim_handle, swsim_header *out) {
	out->abi_version = SWSIM_ABI_VERSION;
	out->in_count = 3; // in0, in1, clk
	out->out_count = 2; // out0, out1
	out->reserved = 0;
}

static const char *const INN[3] = { "in0", "in1", "clk" };
static const char *const OUTN[2] = { "out0", "out1" };

SWSIM_EXPORT int SWSIM_CALL swsim_port_index(swsim_handle, const char *name, int is_output) {
	const int n = is_output ? 2 : 3;
	const char *const *tab = is_output ? OUTN : INN;
	for (int i = 0; i < n; ++i) {
		const char *a = tab[i];
		const char *b = name;
		while (*a && *a == *b) {
			++a;
			++b;
		}
		if (*a == 0 && *b == 0) {
			return i;
		}
	}
	return -1;
}

SWSIM_EXPORT void SWSIM_CALL swsim_reset(swsim_handle h) {
	State *s = (State *)h;
	s->in0 = 0;
	s->q0 = 0;
}

SWSIM_EXPORT void SWSIM_CALL swsim_set_in(swsim_handle h, int idx, int val) {
	State *s = (State *)h;
	if (idx == 0) {
		s->in0 = val ? 1 : 0;
	}
}

SWSIM_EXPORT int SWSIM_CALL swsim_get_out(swsim_handle h, int idx) {
	State *s = (State *)h;
	if (idx == 0) {
		return s->in0 ? 0 : 1; // NOT
	}
	if (idx == 1) {
		return s->q0; // 寄存器的 Q
	}
	return 0;
}

SWSIM_EXPORT void SWSIM_CALL swsim_tick(swsim_handle h) {
	State *s = (State *)h;
	// 上升沿：寄存器采上一拍的 NOT(in0)
	s->q0 = s->in0 ? 0 : 1;
}

SWSIM_EXPORT int SWSIM_CALL swsim_get_api(int32_t abi_version, swsim_api *out) {
	if (!out || abi_version != SWSIM_ABI_VERSION) {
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