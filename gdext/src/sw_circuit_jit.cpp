#include "sw_circuit_jit.h"

// 调试（收尾删）：镜像内部偏移，供 ExecTest 跳板
namespace {
int32_t n_fn_end = 0;
int32_t n_ret_cell = 0;
int32_t n_pc = 0;
int32_t n_entry = 0;
int32_t n_inp = 0;
int32_t n_out = 0;
int32_t n_st = 0;
}

#include <godot_cpp/core/class_db.hpp>
#include <godot_cpp/variant/utility_functions.hpp>

#ifdef _WIN32
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#endif

#include <algorithm>
#include <cstdio>
#include <cstring>
#include <string>
#include <unordered_map>

namespace godot {

namespace {
#ifdef _WIN32
} // 临时闭合匿名命名空间（SEH 辅助函数用不到内部类型）

// 调试期专用：捕获执行 JIT 代码时的硬件异常并打印 RVA。
static int _seh_call(void *(__cdecl *fn)(void *, const void *, void *, const void *),
		void *a, const void *b, void *c, const void *d) {
	__try {
		fn(a, b, c, d);
	} __except (EXCEPTION_EXECUTE_HANDLER) {
		return (int)GetExceptionCode();
	}
	return 0;
}

namespace {
#endif

enum : uint8_t {
	R_AX = 0, R_CX = 1, R_DX = 2, R_BX = 3, R_SP = 4, R_BP = 5, R_SI = 6, R_DI = 7,
	R_8 = 8, R_9 = 9, R_10 = 10, R_11 = 11, R_12 = 12, R_13 = 13, R_14 = 14, R_15 = 15,
};

// ============================================================================
// x64 编码器（Microsoft x64 ABI，只覆盖本 JIT 需要的子集）
//
// 每个操作数携带自己的寄存器号与「是否是内存操作数」：REX 的 R 位只看 reg 字段，
// B 位只看 r/m 字段（寄存器操作数的 rm 是寄存器号，内存操作数的 rm 是基址寄存器）。
// 之前那版只按操作数号一半乱拼 REX，导致高位寄存器全错位（rsp/rax 混用）。
// ============================================================================
struct ROp {
	uint8_t r = 0;
	bool mem = false;
};
inline ROp Rr(uint8_t r) { ROp o; o.r = r; o.mem = false; return o; }
inline ROp M(uint8_t base) { ROp o; o.r = base; o.mem = true; return o; }

// 内存 [base + disp32]（大数组一律用 disp32，保证编码唯一且长度固定）
struct MemOp {
	uint8_t base = 0;
	int32_t disp = 0;
};

class X64Gen {
public:
	std::vector<uint8_t> code;
	std::vector<std::pair<size_t, int32_t>> fixups; // (rel32 字段偏移, 目标字节偏移)

	size_t pos() const { return code.size(); }
	void b8(uint8_t v) { code.push_back(v); }
	void b32(uint32_t v) {
		for (int i = 0; i < 4; i++) code.push_back((uint8_t)((v >> (8 * i)) & 0xFF));
	}
	static uint8_t modrm(uint8_t mod, uint8_t reg, uint8_t rm) {
		return (uint8_t)(((mod & 3) << 6) | ((reg & 7) << 3) | (rm & 7));
	}
	static void rex(std::vector<uint8_t> &out, uint8_t w, bool r, bool x, bool bb, bool force) {
		uint8_t v = 0x40;
		if (w) v |= 0x08;
		if (r) v |= 0x04;
		if (x) v |= 0x02;
		if (bb) v |= 0x01;
		if (v != 0x40 || force) out.push_back(v);
	}

	// op r/m, reg  —— 调用约定：第一个参数是 r/m 侧（目标），第二个是 reg 侧（源）。
	// 注意 ModRM 的字段顺序是 (reg, rm)：目的地必须落在 rm 的位置上，
	// 之前写成 (reg=dst, rm=src) 会让 `add rax, rcx` 编成 `add rax, rax`。
	void modrm_rr(uint8_t op, ROp rm, ROp reg, bool force_rex = false) {
		rex(code, true, reg.r & 8, false, rm.r & 8, force_rex);
		b8(op);
		if (rm.mem) {
			b8(modrm(2, reg.r, rm.r));
			b32(0);
		} else {
			b8(modrm(3, reg.r, rm.r));
		}
	}
	// op reg, r/m
	void reg_rm(uint8_t op, ROp reg, ROp rm) {
		rex(code, true, reg.r & 8, false, rm.r & 8, false);
		b8(op);
		if (rm.mem) {
			b8(modrm(2, reg.r, rm.r));
			b32(0);
		} else {
			b8(modrm(3, reg.r, rm.r));
		}
	}

	// 发出 [base + disp32] 的 ModRM(+SIB) 与位移。
	// ⚠ base 低 3 位为 100（rsp/r12）时 ModRM 的 rm=100 表示「后面跟 SIB」，
	// 必须再补一个 SIB：scale=00 index=100(无) base=100。漏了它整条指令错位，
	// 后续字节全乱——这正是 run() 崩在 signal 11 的根因。
	// 位移宽度按大小选 disp8 / disp32：槽位号大多在 ±128 内，用 disp8 能省 3 字节/条，
	// 直接减少 I-cache 占用与解码带宽——这是每门 1.6ns 的主要来源之一。
	void emit_mem_disp32(uint8_t reg, uint8_t base, int32_t disp) {
		const bool has_sib = ((base & 7) == 4);
		int32_t mod = 2;
		if (disp == 0 && !has_sib) {
			mod = 0;
		} else if (disp >= -128 && disp <= 127) {
			mod = 1;
		}
		if (has_sib) {
			b8(modrm(mod, reg, 4));
			b8(0x24); // SIB: scale=0, index=none(100), base=rsp/r12(100)
		} else {
			b8(modrm(mod, reg, base));
		}
		if (mod == 1) b8((uint8_t)(disp & 0xFF));
		else if (mod == 2) b32((uint32_t)disp);
	}
	// op r/m, [base+disp32]
	void modrm_rm_disp32(uint8_t op, uint8_t reg, uint8_t base, int32_t disp, bool byte_op = false) {
		// ⚠ 两个 bool 含义不同：W=!byte_op（字节操作 W=0），force=byte_op（8 位操作数必须带 REX，
		// 否则 rax..rdi 的「第 8 位」无从表达，且 al..dil 需要 REX 才算正确编码）。
		// 曾经把 byte_op 同时传进 W 和 REX 的 **X 位**：st8 变成 64 位存储（`41 88 40 07` 写 8 字节），
		// 直接把 slot 缓冲区后面的 prev/state/out 区踩烂——random 电路第 2 拍就 ACCESS_VIOLATION。
		rex(code, !byte_op, reg & 8, false, base & 8, byte_op);
		b8(op);
		emit_mem_disp32(reg, base, disp);
	}
	// movzx r64, byte [base+disp32]
	void movzx_disp32(uint8_t dst, uint8_t base, int32_t disp) {
		rex(code, true, dst & 8, false, base & 8, false);
		b8(0x0F);
		b8(0xB6);
		emit_mem_disp32(dst, base, disp);
	}
	// [base + index] 无位移（mod=00，SIB）
	void sib_modrm(uint8_t op, uint8_t reg, uint8_t base, uint8_t index, bool byte_op = false) {
		rex(code, !byte_op, reg & 8, index & 8, base & 8, byte_op);
		b8(op);
		b8(modrm(0, reg, 4));
		b8((uint8_t)((index << 3) | (base & 7)));
	}

	// ---- 三条基本 load ----
	// 目标 = 8 位字节（memory / 寄存器 / 来自 rip 的数据）
	void ld8_mem(uint8_t dst, const MemOp &m) { movzx_disp32(dst, m.base, m.disp); }
	// mov r32, [mem]（0x8B /r）—— 32 位零扩展，用于读拍数
	void ld32_mem(uint8_t dst, const MemOp &m) {
		// 位序 rex(W,R,X,B)：mov 只设 R=reg、B=base，X 恒 0。
		// base∈r8..r15 且低 3 位为 4(rsp/r12) 时 emit_mem_disp32 会自动补 SIB，
		// 以前把 base 位错填进 X：base 为 r8-r15 时读出来恒为 0。
		rex(code, false, dst & 8, false, m.base & 8, false);
		code.push_back(0x8B);
		emit_mem_disp32(dst & 7, m.base, m.disp);
	}
	void ld8_reg(uint8_t dst, uint8_t src) {
		rex(code, true, dst & 8, false, src & 8, false);
		b8(0x0F);
		b8(0xB6);
		b8(modrm(3, dst, src));
	}
	void ld8_rip(uint8_t dst, size_t target) {
		rex(code, true, dst & 8, false, false, false);
		b8(0x0F);
		b8(0xB6);
		b8(modrm(0, dst, 5));
		fixups.push_back({ code.size(), (int32_t)target });
		b32(0);
	}
	// 存 8 位（只取源寄存器的低 8 位）
	void st8_mem(uint8_t src, const MemOp &m) {
		// byte_op 不能再强发 REX：source ModRM 的 REX.R 是 reg=src、B 是 r/m=base，
		// 由 modrm_rm_disp32 自己按位拼；这里额外发一个 REX 只会错位。
		modrm_rm_disp32(0x88, src, m.base, m.disp, true);
	}
	void st8_idx(uint8_t src, uint8_t base, uint8_t index) {
		sib_modrm(0x88, src, base, index, true);
	}
	void ld8_idx(uint8_t dst, uint8_t base, uint8_t index) {
		/* movzx r64, byte [base+index] */
		rex(code, true, dst & 8, index & 8, base & 8, false);
		b8(0x0F);
		b8(0xB6);
		b8(modrm(0, dst, 4));
		b8((uint8_t)((index << 3) | (base & 7)));
	}
	void st8_rip(uint8_t src, size_t target) {
		rex(code, false, src & 8, false, false, true);
		b8(0x88);
		b8(modrm(0, src, 5));
		fixups.push_back({ code.size(), (int32_t)target });
		b32(0);
	}
	// ---- 8 位寄存器 <-- 8 位内存 的 ALU：省掉一条 movzx ----
	// and al,[m8] / or al,[m8] / xor al,[m8]（opcode r/m8 <- r8 方向：22 / 0A / 32）。
	// 2 源门因此从 4 条指令（movzx,movzx,and,mov）降到 3 条，代码体积显著变小；
	// 而实测瓶颈正是取指带宽（ns/门 与代码字节数几乎成正比）。
	void alu8_mem(uint8_t opcode, uint8_t reg8, const MemOp &m) {
		const uint8_t rm8 = (uint8_t)(reg8 & 7);
		// REX.R=reg&8、REX.B=base&8、force=true；X 位必须为 0（以前把 base&8 塞进 X，base>=r8 时解码全错）
		rex(code, false, rm8 & 8, false, m.base & 8, true);
		b8(opcode);
		emit_mem_disp32(rm8, m.base, m.disp);
	}
	// 存 32 位立即数
	void st32_imm_mem(uint8_t base, int32_t disp, int32_t imm) {
		// ⚠ 必须发 REX.B：base 是 r8..r15 时缺了它会把 [r12+disp] 编成 [rsp+disp]
		rex(code, false, false, false, base & 8, false);
		b8(0xC7);
		emit_mem_disp32(0, base, disp);
		b32((uint32_t)imm);
	}

	// ---- 寄存器 / 立即数 ----
	void mov_rr(uint8_t dst, uint8_t src) { modrm_rr(0x89, Rr(dst), Rr(src)); }
	// movzx r32, r8（0F B6 /r）
	void movzx_low(uint8_t dst, uint8_t src8) {
		rex(code, true, dst & 8, false, src8 & 8, false);
		b8(0x0F);
		b8(0xB6);
		b8(modrm(3, dst, src8));
	}

	void mov_load64(uint8_t dst, uint8_t base, int32_t disp) {
		rex(code, true, dst & 8, false, base & 8, false);
		b8(0x8B);
		emit_mem_disp32(dst, base, disp);
	}
	void mov_store64(uint8_t base, int32_t disp, uint8_t src) {
		rex(code, true, src & 8, false, base & 8, false);
		b8(0x89);
		emit_mem_disp32(src, base, disp);
	}
	void lea_rip(uint8_t dst, size_t target) {
		rex(code, true, dst & 8, false, false, false);
		b8(0x8D);
		b8(modrm(0, dst, 5));
		fixups.push_back({ code.size(), (int32_t)target });
		b32(0);
	}

	void add_rr(uint8_t dst, uint8_t src) { modrm_rr(0x01, Rr(dst), Rr(src)); /* op r/m(dst), reg(src) */ }
	void and_rr(uint8_t dst, uint8_t src) { modrm_rr(0x21, Rr(dst), Rr(src)); /* op r/m(dst), reg(src) */ }
	void or_rr(uint8_t dst, uint8_t src) { modrm_rr(0x09, Rr(dst), Rr(src)); /* op r/m(dst), reg(src) */ }
	void xor_rr(uint8_t dst, uint8_t src) { modrm_rr(0x31, Rr(dst), Rr(src)); /* op r/m(dst), reg(src) */ }
	void op_imm32(uint8_t ext, uint8_t rm, int32_t imm, uint8_t opcode = 0x81) {
		rex(code, true, false, false, rm & 8, false);
		b8(opcode);
		b8(modrm(3, ext, rm));
		b32((uint32_t)imm);
	}
	void add_imm32(uint8_t rm, int32_t imm) { op_imm32(0, rm, imm); }
	void sub_imm32(uint8_t rm, int32_t imm) { op_imm32(5, rm, imm); }
	void cmp_imm32(uint8_t rm, int32_t imm) { op_imm32(7, rm, imm); }
	void and_imm32(uint8_t rm, int32_t imm) { op_imm32(4, rm, imm); }
	void xor_imm8(uint8_t rm, uint8_t imm) {
		rex(code, true, false, false, rm & 8, false);
		b8(0x83);
		b8(modrm(3, 6, rm));
		b8(imm);
	}
	void grp(uint8_t ext, uint8_t rm) { // FF /ext
		rex(code, true, false, false, rm & 8, false);
		b8(0xFF);
		b8(modrm(3, ext, rm));
	}
	void inc_r(uint8_t rm) { grp(0, rm); }
	void dec_r(uint8_t rm) { grp(1, rm); }
	void test_rr(uint8_t a, uint8_t b) { modrm_rr(0x85, Rr(a), Rr(b)); }
	// 置 8 位（setcc r/m8，0F 9x）：只用 AL..BL（r10b 走 REX），不碰高位零扩展语义。
	void setcc(uint8_t cc, uint8_t rm8) {
		rex(code, false, false, false, rm8 & 8, true);
		b8(0x0F);
		b8((uint8_t)(0x90 | cc));
		b8(modrm(3, 0, rm8));
	}

	void push_r(uint8_t r) { if (r & 8) b8(0x41); b8((uint8_t)(0x50 + (r & 7))); }
	void pop_r(uint8_t r) { if (r & 8) b8(0x41); b8((uint8_t)(0x58 + (r & 7))); }
	void call_r(uint8_t r) { if (r & 8) b8(0x41); b8(0xFF); b8(modrm(3, 2, r)); }
	void ret() { b8(0xC3); }

	size_t jcc(uint8_t cc) { b8(0x0F); b8((uint8_t)(0x80 | cc)); const size_t at = code.size(); b32(0); return at; }
	size_t jmp32() { b8(0xE9); const size_t at = code.size(); b32(0); return at; }
	void patch32(size_t disp_at, size_t target) {
		const int32_t d = (int32_t)target - (int32_t)(disp_at + 4);
		code[disp_at + 0] = (uint8_t)((uint32_t)d & 0xFF);
		code[disp_at + 1] = (uint8_t)(((uint32_t)d >> 8) & 0xFF);
		code[disp_at + 2] = (uint8_t)(((uint32_t)d >> 16) & 0xFF);
		code[disp_at + 3] = (uint8_t)(((uint32_t)d >> 24) & 0xFF);
	}
	void resolve() {
		for (auto &fx : fixups) patch32(fx.first, (size_t)fx.second);
		fixups.clear();
	}
};
// 临时调试：run() 里抓栈用（收尾删除）
static uintptr_t *g_debug_sp = nullptr;
inline bool slot_ok(int32_t s, int32_t n) { return s >= 0 && s < n; }

PackedInt32Array as_i32(const Array &t, int32_t idx) {
	if (idx < 0 || idx >= t.size()) return PackedInt32Array();
	const Variant v = t[idx];
	switch (v.get_type()) {
		case Variant::PACKED_INT32_ARRAY: return v;
		case Variant::PACKED_INT64_ARRAY: {
			PackedInt64Array src = v;
			PackedInt32Array out;
			out.resize(src.size());
			for (int32_t i = 0; i < src.size(); i++) out[i] = (int32_t)src[i];
			return out;
		}
		case Variant::ARRAY: {
			Array a = v;
			PackedInt32Array out;
			out.resize(a.size());
			for (int32_t i = 0; i < a.size(); i++) out[i] = (int32_t)a[i];
			return out;
		}
		default: return PackedInt32Array();
	}
}
// PackedInt32Array → std::vector<int32_t> 拷贝（Packed 的 operator= 不接受 std::vector）
inline void copy_in(std::vector<int32_t> &dst, const PackedInt32Array &src) {
	const int32_t n = src.size();
	dst.resize((size_t)n);
	if (n > 0) std::memcpy(dst.data(), src.ptr(), (size_t)n * sizeof(int32_t));
}

int32_t as_int(const Array &t, int32_t idx) {
	if (idx < 0 || idx >= t.size()) return 0;
	Variant v = t[idx];
	switch (v.get_type()) {
		case Variant::INT: return (int32_t)(int64_t)v;
		case Variant::FLOAT: return (int32_t)(double)v;
		case Variant::BOOL: return (bool)v ? 1 : 0;
		default: return 0;
	}
}

enum : int32_t {
	T_GATES = 0, T_OPCOUNT = 1, T_SLOTS = 2, T_IN = 3, T_OUT = 4,
	T_REGQ = 5, T_REGD = 6, T_REGC = 7, T_CLK = 8,
	T_CNT_DST = 9, T_CNT_OFF = 10, T_CNT_LEN = 11,
	T_ALU_OP = 12, T_ALU_DST = 13, T_ALU_OFF = 14, T_ALU_N = 15, T_ALU_SRC = 16,
};

enum : int32_t { SK_CLOCK = 0, SK_REG = 1, SK_CNT = 2 };

// f 的寄存器（叶子函数：不用栈、不碰 callee-saved）
constexpr uint8_t FG = R_8;
constexpr uint8_t FPREV = R_10;
constexpr uint8_t FSTAT = R_12;
constexpr uint8_t FINP = R_9;
constexpr uint8_t FOUT = R_11;
constexpr uint8_t FPARAM = R_14;
constexpr uint8_t FCLK = R_13;
constexpr uint8_t FVAL = R_AX;
constexpr uint8_t FTMP = R_CX;
constexpr uint8_t FVAL2 = R_DX;
constexpr uint8_t FSCR = R_DI;

} // namespace

// ============================================================================
// 生命周期 / 绑定
// ============================================================================
SWCircuitJit::SWCircuitJit() { _reset_native(); }
SWCircuitJit::~SWCircuitJit() { _reset_native(); }

void SWCircuitJit::_reset_native() {
	ready = false;
	if (_region) {
#ifdef _WIN32
		VirtualFree(_region, 0, MEM_RELEASE);
#endif
		_region = nullptr;
	}
	code.clear();
	fixups.clear();
	errors.clear();
	ext_buf = nullptr;
}

void SWCircuitJit::_fail(const String &m) {
	errors.push_back(std::string(m.utf8().get_data()));
}

void SWCircuitJit::_flush_errors() {
	current_errors = "";
	for (auto &s : errors) {
		current_errors += String(s.c_str());
		current_errors += "\n";
	}
}

int32_t SWCircuitJit::_state_size() const {
	return final_slot_count + slot_count + (int32_t)out_slots.size() + state_count;
}

int32_t SWCircuitJit::st_out_ofs() const { return final_slot_count + slot_count; }

int32_t SWCircuitJit::st_prev_ofs() const { return final_slot_count; }

void SWCircuitJit::_set_buf_base(int32_t base) {
	buf_off = base;
	rp_inp_ofs = base + _state_size();
	rp_out_ofs = rp_inp_ofs + (int32_t)in_slots.size() + 1;
	rp_param_ofs = rp_out_ofs + (int32_t)out_slots.size() + 8;
}

uint8_t *SWCircuitJit::_runtime_buf() const {
	if (ext_buf) return ext_buf + (size_t)buf_off;
	return (uint8_t *)_region + (size_t)buf_off;
}


void SWCircuitJit::_bind_methods() {
	UtilityFunctions::print("DBG bm0");
	ClassDB::bind_method(D_METHOD("compile", "tables"), &SWCircuitJit::compile);
	UtilityFunctions::print("DBG bm1");
	ClassDB::bind_method(D_METHOD("is_ready"), &SWCircuitJit::is_ready);
	ClassDB::bind_method(D_METHOD("get_code_size"), &SWCircuitJit::get_code_size);
	ClassDB::bind_method(D_METHOD("run", "cycles", "inputs"), &SWCircuitJit::run, DEFVAL(PackedByteArray()));
	ClassDB::bind_method(D_METHOD("run_phases", "phases", "inputs"), &SWCircuitJit::run_phases, DEFVAL(PackedByteArray()));
	ClassDB::bind_method(D_METHOD("get_state"), &SWCircuitJit::get_state);
	ClassDB::bind_method(D_METHOD("set_state", "state"), &SWCircuitJit::set_state);
	ClassDB::bind_method(D_METHOD("reset_state"), &SWCircuitJit::reset_state);
	ClassDB::bind_method(D_METHOD("get_outputs"), &SWCircuitJit::get_outputs);
	ClassDB::bind_method(D_METHOD("get_output_count"), &SWCircuitJit::get_output_count);
	ClassDB::bind_method(D_METHOD("get_input_count"), &SWCircuitJit::get_input_count);
	ClassDB::bind_method(D_METHOD("copy_state_from", "other"), &SWCircuitJit::copy_state_from);
	ClassDB::bind_method(D_METHOD("dump_code_bytes"), &SWCircuitJit::dump_code_bytes);
	ClassDB::bind_method(D_METHOD("debug_inp"), &SWCircuitJit::debug_inp);
	ClassDB::bind_method(D_METHOD("get_data_size"), &SWCircuitJit::get_data_size);
	ClassDB::bind_method(D_METHOD("get_region_size"), &SWCircuitJit::get_region_size);
	// 只绑定不带默认参数的方法（带 DEFVAL 的绑定让 Godot 记录签名形态 B，绝对不能用）
	ClassDB::bind_method(D_METHOD("bind_external_buf", "ptr"), &SWCircuitJit::bind_external_buf);
	ClassDB::bind_method(D_METHOD("unbind_external_buf"), &SWCircuitJit::unbind_external_buf);
	ClassDB::bind_method(D_METHOD("alloca_data_buf"), &SWCircuitJit::alloca_data_buf);
	ClassDB::bind_method(D_METHOD("free_data_buf"), &SWCircuitJit::free_data_buf);
	ClassDB::bind_method(D_METHOD("alloca_region"), &SWCircuitJit::alloca_region);
	ClassDB::bind_method(D_METHOD("free_region", "ptr"), &SWCircuitJit::free_region);
	ClassDB::bind_method(D_METHOD("region_data", "ptr"), &SWCircuitJit::region_data);
	ClassDB::bind_method(D_METHOD("region_inp", "ptr"), &SWCircuitJit::region_inp);
	ClassDB::bind_method(D_METHOD("region_out", "ptr"), &SWCircuitJit::region_out);
	ClassDB::bind_method(D_METHOD("region_param", "ptr"), &SWCircuitJit::region_param);
	ClassDB::bind_method(D_METHOD("debug_param"), &SWCircuitJit::debug_param);

	ClassDB::bind_method(D_METHOD("debug_imgptr"), &SWCircuitJit::debug_imgptr);
	ClassDB::bind_method(D_METHOD("debug_write", "dst", "src"), &SWCircuitJit::debug_write);
	// 调试（收尾删）：kernel32 直调桥
	ClassDB::bind_method(D_METHOD("call", "name", "args"), &SWCircuitJit::call);
	ClassDB::bind_method(D_METHOD("debug_set_field", "which", "val"), &SWCircuitJit::debug_set_field);
	ClassDB::bind_method(D_METHOD("debug_imagemalloc", "src", "n"), &SWCircuitJit::debug_imagemalloc);
	ClassDB::bind_method(D_METHOD("debug_movecode", "src", "n", "dst", "shift"), &SWCircuitJit::debug_movecode);
	ClassDB::bind_method(D_METHOD("debug_diff_run", "cycles", "inputs"), &SWCircuitJit::debug_diff_run, DEFVAL(PackedByteArray()));
	// ⚠ 上面这条带 DEFVAL 的绑定正是崩溃源，见下方 debug_diff_run2
	ClassDB::bind_method(D_METHOD("self_test"), &SWCircuitJit::self_test);
	ClassDB::bind_method(D_METHOD("describe_layout"), &SWCircuitJit::describe_layout);
	// ⚠ 下面几个是「构造/销毁侧」接口：带默认参数时 GDVIRTUAL 会把它们编成
	//   BaseRecord*(方法)(Self*,Arg1,Arg2) 的普通函数指针，而方法表里登记的
	//   MethodBind*<Arg1,Arg2,Default=...> 调用时会多传一个 Variant* 默认值参数。
	//   两者 ABI 不兼容：调用方多给的那个指针被当成 arg2 覆盖掉，随后拿
	//   arg1(Array/PackedByteArray 副本) 去析构非 POD 值 → 进程在退出期或
	//   下一次调用时 SIGSEGV。这里一律用无默认参数的重载，杜绝这种错配。
	ClassDB::bind_method(D_METHOD("debug_diff_run2", "cycles", "inputs"), &SWCircuitJit::debug_diff_run);
	ClassDB::bind_method(D_METHOD("get_errors"), &SWCircuitJit::get_errors);

	BIND_CONSTANT(OP_NOT);
	BIND_CONSTANT(OP_AND);
	BIND_CONSTANT(OP_REG);
	BIND_CONSTANT(OP_ALIAS);
	BIND_CONSTANT(EX_NOT);
	BIND_CONSTANT(EX_AND);
	BIND_CONSTANT(EX_CONST);
	BIND_CONSTANT(EX_ALIAS);
	BIND_CONSTANT(EX_OR);
	BIND_CONSTANT(EX_XOR);
	BIND_CONSTANT(EX_MUX);
	BIND_CONSTANT(MAX_CYCLES);
	BIND_CONSTANT(MAX_PHASES);
}

// ============================================================================
// 编译
// ============================================================================
Error SWCircuitJit::compile(const Array &tables) {
	_reset_native();
	Error e = _normalize(tables);
	if (e != OK) { _flush_errors(); return e; }
	e = _build_prims();
	if (e != OK) { _flush_errors(); return e; }
	e = _emit_program();
	if (e != OK) { _flush_errors(); return e; }
	current_errors = "";
	return OK;
}

Error SWCircuitJit::_normalize(const Array &t) {
	slot_count = as_int(t, T_SLOTS);
	if (slot_count < 0) { _fail("slot_count 不能为负"); return ERR_INVALID_DATA; }

	PackedInt32Array gin = as_i32(t, T_GATES);
	int32_t op_count = as_int(t, T_OPCOUNT);
	if (op_count <= 0) op_count = (int32_t)(gin.size() / 8);
	const int32_t raw_n = op_count;
	if (raw_n < 0 || (int32_t)gin.size() < raw_n * 8) {
		_fail(vformat("门表太短：需要 %d 个 int32，实际 %d", raw_n * 8, (int32_t)gin.size()));
		return ERR_INVALID_DATA;
	}

	copy_in(in_slots, as_i32(t, T_IN));
	copy_in(out_slots, as_i32(t, T_OUT));
	copy_in(reg_q, as_i32(t, T_REGQ));
	copy_in(reg_d, as_i32(t, T_REGD));
	copy_in(reg_c, as_i32(t, T_REGC));
	copy_in(clk_slots, as_i32(t, T_CLK));
	copy_in(cntr_flat, as_i32(t, T_CNT_DST));
	copy_in(cntr_off, as_i32(t, T_CNT_OFF));
	copy_in(cntr_len, as_i32(t, T_CNT_LEN));
	copy_in(alu_ops, as_i32(t, T_ALU_OP));
	copy_in(alu_dst, as_i32(t, T_ALU_DST));
	copy_in(alu_off, as_i32(t, T_ALU_OFF));
	copy_in(alu_n, as_i32(t, T_ALU_N));
	copy_in(alu_src, as_i32(t, T_ALU_SRC));

	reg_count = (int32_t)reg_d.size();
	cntr_count = (int32_t)cntr_off.size();
	has_clock = !clk_slots.empty();
	need_state = has_clock || reg_count > 0 || cntr_count > 0;
	// prev 的消费者只有 PI_REG / PI_COUNTER：读 prev[c] 判沿、读 prev[d] 取数据。
	// 其它槽的快照没人读，整表 memcpy 纯属浪费（10000 门电路里可能只有 2 个槽有用）。
	prev_slots.clear();
	for (size_t i = 0; i < reg_c.size() && i < reg_d.size(); i++) {
		prev_slots.push_back(reg_c[i]);
		prev_slots.push_back(reg_d[i]);
	}
	for (int32_t c : clk_slots) prev_slots.push_back(c);
	std::sort(prev_slots.begin(), prev_slots.end());
	prev_slots.erase(std::unique(prev_slots.begin(), prev_slots.end()), prev_slots.end());
	const int32_t alu_nodes = (int32_t)alu_ops.size();

	if ((int32_t)reg_q.size() != reg_count || (int32_t)reg_c.size() != reg_count) {
		_fail(vformat("reg_q(%d) / reg_d(%d) / reg_c(%d) 长度不一致",
				(int32_t)reg_q.size(), reg_count, (int32_t)reg_c.size()));
		return ERR_INVALID_DATA;
	}
	if ((int32_t)cntr_len.size() != cntr_count) {
		_fail(vformat("cntr_off(%d) / cntr_len(%d) 长度不一致", cntr_count, (int32_t)cntr_len.size()));
		return ERR_INVALID_DATA;
	}
	if ((int32_t)alu_dst.size() < alu_nodes || (int32_t)alu_off.size() < alu_nodes ||
			(int32_t)alu_n.size() < alu_nodes) {
		_fail(vformat("ALU 表长度不一致：ops=%d dst=%d off=%d n=%d",
				alu_nodes, (int32_t)alu_dst.size(), (int32_t)alu_off.size(), (int32_t)alu_n.size()));
		return ERR_INVALID_DATA;
	}

	auto chk = [&](int32_t s, const char *what) -> bool {
		if (!slot_ok(s, slot_count)) {
			_fail(vformat("%s 引用了越界 slot %d（slot_count=%d）", String(what), s, slot_count));
			return false;
		}
		return true;
	};
	for (int32_t i = 0; i < (int32_t)in_slots.size(); i++) if (!chk(in_slots[i], "INPUT")) return ERR_INVALID_DATA;
	for (int32_t i = 0; i < (int32_t)out_slots.size(); i++) if (!chk(out_slots[i], "OUTPUT")) return ERR_INVALID_DATA;
	for (int32_t i = 0; i < reg_count; i++) {
		if (!chk(reg_q[i], "REG.Q") || !chk(reg_d[i], "REG.D") || !chk(reg_c[i], "REG.CLK")) return ERR_INVALID_DATA;
	}
	for (int32_t i = 0; i < (int32_t)clk_slots.size(); i++) if (!chk(clk_slots[i], "CLOCK")) return ERR_INVALID_DATA;
	for (int32_t i = 0; i < (int32_t)cntr_flat.size(); i++) if (!chk(cntr_flat[i], "COUNTER")) return ERR_INVALID_DATA;
	for (int32_t i = 0; i < alu_nodes; i++) if (!chk(alu_dst[i], "ALU.dst")) return ERR_INVALID_DATA;
	for (int32_t i = 0; i < cntr_count; i++) {
		if (cntr_off[i] < 0 || cntr_len[i] <= 0 || cntr_off[i] + cntr_len[i] > (int32_t)cntr_flat.size()) {
			_fail(vformat("COUNTER #%d 区间越界（off=%d len=%d）", i, cntr_off[i], cntr_len[i]));
			return ERR_INVALID_DATA;
		}
	}

	for (int32_t a = 0; a < alu_nodes; a++) {
		const int32_t op = alu_ops[a], n = alu_n[a], off = alu_off[a];
		if (off < 0 || n < 0 || off + n > (int32_t)alu_src.size()) {
			_fail(vformat("ALU #%d 源区间越界", a));
			return ERR_INVALID_DATA;
		}
		if ((op == EX_NOT || op == EX_ALIAS || op == EX_CONST) && n != 1) {
			_fail(vformat("ALU #%d：运算码 %d 要求 1 个源", a, op));
			return ERR_INVALID_DATA;
		}
		if ((op == EX_AND || op == EX_OR || op == EX_XOR) && (n < 1 || n > 4)) {
			_fail(vformat("ALU #%d：源个数 %d 超出 1..4", a, n));
			return ERR_INVALID_DATA;
		}
		if (op == EX_MUX && n != 3) {
			_fail(vformat("ALU #%d：MUX 要求 3 个源", a));
			return ERR_INVALID_DATA;
		}
		if (op < EX_NOT || op > EX_MUX) {
			_fail(vformat("ALU #%d：运算码 %d 未知", a, op));
			return ERR_INVALID_DATA;
		}
	}

	// ---- 规范化门表 ----
	gates.clear();
	final_slot_count = slot_count;
	std::vector<int32_t> owner(slot_count, -1);
	for (int32_t i = 0; i < (int32_t)clk_slots.size(); i++) {
		if (owner[clk_slots[i]] != -1) { _fail(vformat("slot %d 被重复驱动（CLOCK）", clk_slots[i])); return ERR_INVALID_DATA; }
		owner[clk_slots[i]] = -2;
	}
	for (int32_t i = 0; i < (int32_t)cntr_flat.size(); i++) {
		if (owner[cntr_flat[i]] != -1) { _fail(vformat("slot %d 被重复驱动（COUNTER）", cntr_flat[i])); return ERR_INVALID_DATA; }
		owner[cntr_flat[i]] = -2;
	}
	for (int32_t i = 0; i < reg_count; i++) {
		if (owner[reg_q[i]] != -1) { _fail(vformat("slot %d 被重复驱动（REG.Q）", reg_q[i])); return ERR_INVALID_DATA; }
		owner[reg_q[i]] = -3;
	}

	auto ga = [&](int32_t g, int32_t k) { return gin[g * 8 + k]; };
	int32_t tmp_next = slot_count;
	for (int32_t g = 0; g < raw_n; g++) {
		const int32_t op = ga(g, 0), dst = ga(g, 1), nsrc = ga(g, 3);
		if (op == OP_REG) continue;
		if (op != OP_NOT && op != OP_AND && op != OP_ALIAS) {
			_fail(vformat("门 %d：运算码 %d 未知", g, op));
			return ERR_INVALID_DATA;
		}
		if (!chk(dst, "门.dst")) return ERR_INVALID_DATA;
		if (owner[dst] != -1) {
			_fail(vformat("slot %d 被多个来源驱动（门 %d）", dst, g));
			return ERR_INVALID_DATA;
		}
		owner[dst] = g;
		if (op != OP_AND) {
			const int32_t s0 = ga(g, 4);
			if (!chk(s0, "门.src")) return ERR_INVALID_DATA;
			gates.insert(gates.end(), { op, dst, 0, 1, s0, 0, 0, 0 });
			continue;
		}
		if (nsrc <= 0) {
			gates.insert(gates.end(), { OP_AND, dst, 0, 0, 0, 0, 0, 0 });
			continue;
		}
		if (nsrc > 4) {
			_fail(vformat("门 %d：%d 源 AND 超过上限 4", g, nsrc));
			return ERR_INVALID_DATA;
		}
		int32_t src[4] = { 0, 0, 0, 0 };
		for (int32_t k = 0; k < nsrc; k++) {
			src[k] = ga(g, 4 + k);
			if (!chk(src[k], "门.src")) return ERR_INVALID_DATA;
		}
		if (nsrc == 1) {
			gates.insert(gates.end(), { OP_ALIAS, dst, 0, 1, src[0], 0, 0, 0 });
		} else if (nsrc == 2) {
			gates.insert(gates.end(), { OP_AND, dst, 0, 2, src[0], src[1], 0, 0 });
		} else {
			int32_t acc = tmp_next++;
			final_slot_count = tmp_next;
			gates.insert(gates.end(), { OP_AND, acc, 0, 2, src[0], src[1], 0, 0 });
			for (int32_t k = 2; k < nsrc - 1; k++) {
				const int32_t nx = tmp_next++;
				final_slot_count = tmp_next;
				gates.insert(gates.end(), { OP_AND, nx, 0, 2, acc, src[k], 0, 0 });
				acc = nx;
			}
			gates.insert(gates.end(), { OP_AND, dst, 0, 2, acc, src[nsrc - 1], 0, 0 });
		}
	}
	gate_count = (int32_t)gates.size() / 8;

	{
		std::vector<int32_t> gpos(slot_count, INT32_MAX);
		for (int32_t k = 0; k < gate_count; k++) {
			const int32_t d = gates[k * 8 + 1];
			if (slot_ok(d, slot_count)) gpos[d] = k;
		}
		for (int32_t k = 0; k < gate_count; k++) {
			const int32_t n = gates[k * 8 + 3];
			for (int32_t s = 0; s < n; s++) {
				const int32_t src = gates[k * 8 + 4 + s];
				if (!slot_ok(src, slot_count)) continue;
				if (gpos[src] != INT32_MAX && gpos[src] >= k) {
					_fail(vformat("组合环：门 %d 读 slot %d，而它要到门 %d 才写", k, src, gpos[src]));
					return ERR_INVALID_DATA;
				}
			}
		}
	}

	state_kind.clear();
	state_owner.clear();
	if (has_clock) { state_kind.push_back(SK_CLOCK); state_owner.push_back(0); }
	for (int32_t i = 0; i < reg_count; i++) { state_kind.push_back(SK_REG); state_owner.push_back(i); }
	for (int32_t i = 0; i < cntr_count; i++) {
		for (int32_t k = 0; k < cntr_len[i]; k++) { state_kind.push_back(SK_CNT); state_owner.push_back(i); }
	}
	state_count = (int32_t)state_kind.size();
	state_words = (state_count + 7) / 8;
	// ⚠ 缓冲布局必须在第一个 final_slot_count 存在时就定下来：
	// _state_size() = final_slot_count + slot_count + out + state，而 N 源 AND 会追加临时槽
	// 把 final_slot_count 撑大。若等到编译尾声才算偏移，run() 写的 inp 会落进临时槽区。
	_set_buf_base(0);

	// 槽位上限：缓冲 = 3*slot + out + state，每个槽 1 字节，disp32 寻址 ±2GB 无压力。
	// 早期取 32000 只是为了先跑通；这里放宽到 262144（约 1MB 缓冲，对 JIT 完全没问题）。
	if (final_slot_count > MAX_SLOTS) {
		_fail(vformat("slot 数 %d 过大（上限 %d）", final_slot_count, MAX_SLOTS));
		return ERR_INVALID_DATA;
	}
	return OK;
}

Error SWCircuitJit::_build_prims() {
	prims.clear();

	for (int32_t i = 0; i < (int32_t)in_slots.size(); i++) {
		Prim p;
		p.kind = PI_INPUT;
		p.slots.push_back(in_slots[i]);
		prims.push_back(p);
	}

	{
		std::unordered_map<int32_t, int32_t> alu_of;
		for (int32_t a = 0; a < (int32_t)alu_ops.size(); a++) alu_of[alu_dst[a]] = a;
		for (int32_t a = 0; a < (int32_t)alu_ops.size(); a++) {
			for (int32_t k = 0; k < alu_n[a]; k++) {
				const int32_t s = alu_src[alu_off[a] + k];
				if (!slot_ok(s, slot_count)) continue;
				auto it = alu_of.find(s);
				if (it != alu_of.end() && it->second >= a) {
					_fail(vformat("ALU #%d 依赖 #%d：节点必须按依赖序排列", a, it->second));
					return ERR_INVALID_DATA;
				}
			}
		}
	}
	for (int32_t a = 0; a < (int32_t)alu_ops.size(); a++) {
		Prim p;
		p.kind = PI_GATE;
		p.ex_op = alu_ops[a];
		p.slots.push_back(alu_dst[a]);
		for (int32_t k = 0; k < alu_n[a]; k++) p.slots.push_back(alu_src[alu_off[a] + k]);
		prims.push_back(p);
	}

	int32_t st = 0;
	for (int32_t k = 0; k < gate_count; k++) {
		const int32_t *gp = &gates[k * 8];
		Prim p;
		p.kind = PI_GATE;
		p.ex_op = gp[0] == OP_NOT ? EX_NOT : (gp[0] == OP_ALIAS ? EX_ALIAS : EX_AND);
		p.slots.push_back(gp[1]);
		for (int32_t s = 0; s < gp[3]; s++) p.slots.push_back(gp[4 + s]);
		prims.push_back(p);
	}

	if (has_clock) {
		Prim p;
		p.kind = PI_CLOCK;
		p.st = st++;
		for (int32_t i = 0; i < (int32_t)clk_slots.size(); i++) p.slots.push_back(clk_slots[i]);
		prims.push_back(p);
	}
	for (int32_t i = 0; i < reg_count; i++) {
		Prim p;
		p.kind = PI_REG;
		p.st = st++;
		p.slots = { reg_q[i], reg_d[i], reg_c[i] };
		prims.push_back(p);
	}
	for (int32_t i = 0; i < cntr_count; i++) {
		Prim p;
		p.kind = PI_COUNTER;
		p.st = st;
		for (int32_t k = 0; k < cntr_len[i]; k++) p.slots.push_back(cntr_flat[cntr_off[i] + k]);
		st += cntr_len[i];
		prims.push_back(p);
	}
	for (int32_t i = 0; i < (int32_t)out_slots.size(); i++) {
		Prim p;
		p.kind = PI_OUTPUT;
		p.slots.push_back(out_slots[i]);
		prims.push_back(p);
	}
	return OK;
}

// ============================================================================
// 代码生成
// ============================================================================
Error SWCircuitJit::_emit_program() {
	X64Gen g;

	const int32_t st_prev = final_slot_count;
	const int32_t st_out = final_slot_count + slot_count;
	const int32_t st_stat = st_out + (int32_t)out_slots.size();
	const int32_t buf_bytes = st_stat + state_count;
	// 是否存在需要时钟状态的东西（寄存器 / 计数器 / 显式 CLOCK）
	const bool need_state = (reg_count > 0) || (cntr_count > 0) || !clk_slots.empty();
	const int32_t idata = (int32_t)in_slots.size();
	const int32_t odata = (int32_t)out_slots.size();
	// 临时调试槽占位（收尾删除）：真实偏移在尾部按 d_param 重算
	// 调试（收尾删）：镜像内部偏移，供 ExecTest 跳板
	// ---- f：叶子函数 (rcx=sret, rdx=inp, r8=out, r9=param) ----
	fn_body = g.pos();
	{
		// f 是叶子函数，但用了 r12/r13/r14/rdi（callee-saved）。必须自己保存恢复，
		// 否则调用方（main 以及 C++ 侧的 run()）里的局部变量会被踩烂——曾导致
		// 循环变量 i / 拍数 rbx 变成垃圾值并随后 ACCESS_VIOLATION。
		g.push_r(R_12);
		g.push_r(R_15); // 下面的输入游标借用 r15（r10/r11/r12/r13/r14 都已名花有主）
		g.push_r(R_13);
		g.push_r(R_14);
		g.push_r(R_DI);
		// ⚠ 入参寄存器必须先全部取出再改写：FG 占用 r8（第 3 参 out 位）、FINP 占用 r9（第 4 参 param
		// 位），一旦先写 FG/FINP 就会把 out/param 指针覆盖成 sret/其他值——曾因此把输出写回 slot0。
		g.mov_rr(FPARAM, R_9);
		g.mov_rr(FINP, R_DX);
		g.mov_rr(FOUT, R_8);
				// 输入游标：f 每个相位都会被调一次，PI_INPUT 会把 FINP 往前推 idata 字节；
		// 若每次调用都从 inp[0] 起数，一拍的第二相位、以及 run(n>1) 的每一拍读到的
		// 全是「第 1 个输入」（回归：run(K) ≠ K 次 run(1)）。游标按 0/1 取模载入：
		// 低相位从 0 起、高相位从 idata 起，跨调用也不会越界。
		if (idata > 0) {
			// FINP = R_DX + ([param+12] ? idata : 0)。
			// ⚠ 不能借 r10/r11/r12/r13/r14 当临时（需要状态时它们分别是 FPREV/FOUT/FSTAT/FCLK/FPARAM），
			//   也不能借 r9 自己——r9b 是 rcx 的低字节（!!），r9d 只被 mov r32 清零，字节写会留下高位垃圾。
			//   这里整段用 r15（恰好 S0 新增的备份槽）：
			//     al = [r14+12]; test al,al; setne r15b; movzx r15d,r15b; and r15d,idata; lea r9,[rdx+r15]
			g.ld8_mem(FVAL, MemOp{FPARAM, 12});
			g.test_rr(FVAL, FVAL);
			g.setcc(0x95, R_15);    // setne r15b
			g.movzx_low(R_15, R_15); // movzx r15d, r15b
			g.and_imm32(R_15, idata);
			// lea r9,[rdx+r15*1]（4B 8D 14 79）。以前是 mov r9,rdx; add r9,r15——
			// add r/m,r 的 ModRM.mod=3 把 r9d 当成 r8-r15 之一解析，r9 = garbage + offset。
			// ⚠ ModRM 的 reg 字段是**目标** dx、r/m 字段是 base r9；sib_modrm(op, reg, base, index)
			//   的寄存器顺序是 (reg, base)，以前按 (dst, base) 传，编出来是 lea rcx,[r9+r15]，
			//   r9 永远不带输入偏移，于是两个相位都从 inp[0] 读、第二相位拿到 idata 以外的字节。
			g.sib_modrm(0x8D, FVAL2, R_9, R_15); /*T*/
		}
		g.mov_rr(FG, R_CX);
		// 纯组合电路（没有寄存器/计数器/时钟）根本不需要 prev 与 state，
		// 也就不需要在这两条指令上浪费序言——这是 AND/NOT 型电路最常见的情形。
		if (need_state) {
			g.mov_rr(FPREV, FG);
			g.add_imm32(FPREV, st_prev);
			g.mov_rr(FSTAT, FG);
			g.add_imm32(FSTAT, st_stat);
			// clk = param[4] & 1（低相位 0 / 高相位 1，由调用方每拍写入）
			g.ld8_mem(FCLK, MemOp{FPARAM, 4});
			g.and_imm32(FCLK, 1);
		}

		for (const Prim &p : prims) {
			switch (p.kind) {
				case PI_INPUT: {
					if (idata == 0) break;
					g.ld8_mem(FVAL, MemOp{FINP, 0});
					g.inc_r(FINP);
					g.st8_mem(FVAL, MemOp{FG, p.slots[0]});
					break;
				}
				case PI_OUTPUT: {
					if (odata == 0) break;
					g.ld8_mem(FVAL, MemOp{FG, p.slots[0]});
					g.st8_mem(FVAL, MemOp{FOUT, 0});
					g.inc_r(FOUT);
					break;
				}
				case PI_CLOCK: {
					for (int32_t s : p.slots) g.st8_mem(FCLK, MemOp{FG, s});
					break;
				}
				case PI_REG: {
					const int32_t q = p.slots[0], d = p.slots[1], c = p.slots[2];
					g.ld8_mem(FVAL, MemOp{FPREV, c});
					g.and_imm32(FVAL, 1);
					g.xor_imm8(FVAL, 1);
					g.ld8_mem(FTMP, MemOp{FG, c});
					g.and_imm32(FTMP, 1);
					g.and_rr(FVAL, FTMP);   // en
					g.ld8_mem(FSCR, MemOp{FPREV, d});
					g.and_rr(FSCR, FVAL);
					g.ld8_mem(FVAL2, MemOp{FG, q});
					g.mov_rr(FTMP, FVAL);
					g.xor_imm8(FTMP, 1);
					g.and_rr(FVAL2, FTMP);
					g.or_rr(FVAL2, FSCR);
					g.st8_mem(FVAL2, MemOp{FG, q});
					g.st8_mem(FVAL2, MemOp{FSTAT, p.st});
					break;
				}
				case PI_COUNTER: {
					if (clk_slots.empty()) break;
					const int32_t c0 = clk_slots[0];
					g.ld8_mem(FVAL, MemOp{FPREV, c0});
					g.and_imm32(FVAL, 1);
					g.xor_imm8(FVAL, 1);
					g.ld8_mem(FTMP, MemOp{FG, c0});
					g.and_imm32(FTMP, 1);
					g.and_rr(FVAL, FTMP);   // carry
					const int32_t n = (int32_t)p.slots.size();
					for (int32_t k = 0; k < n; k++) {
						const int32_t s = p.slots[k];
						g.ld8_mem(FSCR, MemOp{FG, s});
						g.and_imm32(FSCR, 1);
						g.mov_rr(FVAL2, FSCR);
						g.xor_rr(FVAL2, FVAL);
						g.st8_mem(FVAL2, MemOp{FG, s});
						g.st8_mem(FVAL2, MemOp{FSTAT, p.st + k});
						g.and_rr(FSCR, FVAL);
						g.mov_rr(FVAL, FSCR);
					}
					break;
				}
				default: {
					const int32_t ex = p.ex_op;
					const int32_t dst = p.slots[0];
					const int32_t n = (int32_t)p.slots.size() - 1;
					auto ld = [&](uint8_t r, int32_t k) {
						const int32_t s = p.slots[1 + k];
						if (!slot_ok(s, slot_count)) g.xor_rr(r, r);
						else g.ld8_mem(r, MemOp{FG, s});
					};
					if (ex == EX_NOT) {
						ld(FVAL, 0);
						g.xor_imm8(FVAL, 1);
					} else if (ex == EX_ALIAS) {
						ld(FVAL, 0);
					} else if (ex == EX_CONST) {
						g.xor_rr(FVAL, FVAL);
						if (n >= 1 && p.slots[1] != 0) g.xor_imm8(FVAL, 1);
					// ⚠ 不变量：buf 里每个 slot 恒为 0 或 1。
					//   写入来源：INPUT 写入前 &1、CLOCK 写相位 0/1、AND/OR/XOR/MUX/NOT 结果本身
					//   就是 0/1、REG.Q 是 0/1、COUNTER 位是 0/1、prev 是 slot 的快照、SPARE 槽被清零。
					//   因此这里所有结果都已天然落在 0/1，不再需要 and 1 掩码（省 3 字节/门）。
					} else if (ex == EX_AND) {
						if (n == 0) {
							g.xor_rr(FVAL, FVAL);
						} else {
							// 第一个源搬进 al，其余源直接做内存操作数：and al,[m8]
							ld(FVAL, 0);
							for (int32_t k = 1; k < n; k++) {
								const int32_t s = p.slots[1 + k];
								if (!slot_ok(s, slot_count)) continue; // 越界源视为「无」，不改变结果
								g.alu8_mem(0x22, FVAL, MemOp{FG, s});
							}
						}
					} else if (ex == EX_OR) {
						ld(FVAL, 0);
						for (int32_t k = 1; k < n; k++) {
							const int32_t s = p.slots[1 + k];
							if (!slot_ok(s, slot_count)) continue;
							g.alu8_mem(0x0A, FVAL, MemOp{FG, s});
						}
					} else if (ex == EX_XOR) {
						ld(FVAL, 0);
						for (int32_t k = 1; k < n; k++) {
							const int32_t s = p.slots[1 + k];
							if (!slot_ok(s, slot_count)) continue;
							g.alu8_mem(0x32, FVAL, MemOp{FG, s});
						}
					} else if (ex == EX_MUX) {
						ld(FVAL, 1);
						ld(FSCR, 2);
						g.xor_rr(FVAL, FSCR);
						ld(FVAL2, 0);
						g.and_rr(FVAL, FVAL2);
						g.xor_rr(FVAL, FSCR);
					} else {
						g.xor_rr(FVAL, FVAL);
					}
					g.st8_mem(FVAL, MemOp{FG, dst});
					break;
				}
			}
		}
		g.xor_rr(R_AX, R_AX);
		g.pop_r(R_DI);
		g.pop_r(R_15);
		g.pop_r(R_14);
		g.pop_r(R_13);
		g.pop_r(R_12);
		g.ret();
	}

	// ---- main：先把 callee-saved 备份进本帧，再让 rsp 16 对齐 ----
	//   rbp=sret rbx=cycles rdi=inp rsi=out
	//   [rsp+0x00..0x1F] 影子空间  [rsp+0x28..0x50) 备份
	fn_raise = g.pos();
	{
		// ⚠ 影子空间：MS x64 要求调用方为被调者留出 [rsp, rsp+0x20)，
		// 被调者可以直接写这 32 字节。f 用 sret 写 [rcx]，一旦槽位地址超出
		// 它自己申请的位移，就会写进这里；push/sub 之后 rsp 已经落在返回地址之下，
		// 影子区被写脏后 main 的 ret 会跳到垃圾地址（随机 ACCESS_VIOLATION）。
		// 所以帧布局必须是：先 push 6 个 callee-saved，再留 0x20 影子，再放备份。
		g.push_r(R_BX);
		g.push_r(R_BP);
		g.push_r(R_SI);
		g.push_r(R_DI);
		g.push_r(R_12);
		// ⚠ f 借 r15 当输入游标且会保存恢复，但 main 自己也得存一份：
		// f 不是叶子的调用方，C++ 侧还相信 r15 原样——漏存会让 run() 返回后踩烂调用方寄存器。
		g.push_r(R_15);
		// 6 个 push 后 rsp≡0(mod16)；帧 0x70 = 影子 0x20 + 备份 0x30+6*8=0x60，尾 0x10 留白。
		// 备份必须整体抬到影子区之上（原 0x28 起点正好落在影子 [0,0x20) 外侧，
		// 但 f 一旦写过界就会先吃掉 [0x20,0x28) 这几字节），现在起点改 0x30。
		g.sub_imm32(R_SP, 0x70);
		// 备份：[rsp+0x30+8i]
		const uint8_t srcs[6] = { R_BX, R_BP, R_SI, R_DI, R_12, R_15 };
		for (int32_t i = 0; i < 6; i++) {
			g.mov_store64(R_SP, 0x30 + 8 * i, srcs[i]);
		}
		// param: rcx=sret rdx=inp r8=out r9=param。循环拍数在 [param+8]（由 run() 写入）。
		// 之前这里把 rdx(inp 指针) 当拍数塞进 rbx，循环永不结束（run() 挂死）。
		g.mov_rr(R_BP, R_CX);
		g.mov_rr(R_DI, R_DX);
		g.mov_rr(R_SI, R_8);
		g.mov_rr(R_12, R_9);
		g.ld32_mem(R_BX, MemOp{R_12, 8});

		auto clear_region = [&](int32_t base_disp, int32_t len) {
			if (len <= 0) return;
			g.mov_rr(R_DX, R_BP);
			g.add_imm32(R_DX, base_disp);
			if (len <= 64) {
				g.xor_rr(R_AX, R_AX);
				for (int32_t i = 0; i < len; i++) g.st8_mem(R_AX, MemOp{R_DX, i});
				return;
			}
			g.xor_rr(R_AX, R_AX);
			const size_t cl = g.pos();
			g.cmp_imm32(R_AX, len);
			const size_t jge = g.jcc(0x8D);
			g.st8_idx(R_AX, R_DX, R_AX);
			g.inc_r(R_AX);
			g.patch32(g.jmp32(), cl);
			g.patch32(jge, g.pos());
		};
		if (need_state) {
			clear_region(st_prev, slot_count);
			clear_region(st_stat, state_count);
		}

		const size_t loop_pos = g.pos();
		g.test_rr(R_BX, R_BX);
		const size_t je = g.jcc(0x84);

		auto call_f = [&](int32_t clk_val) {
			g.mov_rr(R_CX, R_BP);
			g.mov_rr(R_DX, R_DI);
			g.mov_rr(R_8, R_SI);
			g.mov_rr(R_9, R_12);
			// 第四参 r10 也会被调用者当易失槽，每次显式装填
			g.mov_rr(FPREV, R_SI);
			// 每拍由 main 显式写 clk 相位
			g.st32_imm_mem(R_12, 4, clk_val);
			g.lea_rip(R_11, fn_body);
			g.call_r(R_11);
		};
		// 每个相位结束后都把 slot 快照进 prev。
		// 关键：寄存器/计数器的上升沿判据是 !prev[clk] & cur[clk]。若只在整拍末快照一次，
		// 下一拍低相位时 prev[clk] 仍是 1、高相位时 cur[clk]=1 → 永远采不到沿，电路完全不前进。
		// SWGateEval 里等价的是「每个相位结束都更新 last_clk」，所以这里必须两相位各拍一次快照。
		auto snapshot = [&]() {
			if (prev_slots.empty()) return;
			// 只快照寄存器/计数器真正会读的那几个槽（见 compile 里构造的 prev_slots）。
			for (size_t k = 0; k < prev_slots.size(); k++) {
				const int32_t s = prev_slots[k];
				g.ld8_mem(R_AX, MemOp{R_BP, s});
				g.st8_mem(R_AX, MemOp{R_BP, st_prev + s});
			}
		};

		if (need_state) {
			// 有寄存器/计数器：两相位 + 每相位后快照（沿判据要看到 prev[clk] 从 0 变 1）
			// 每相位前把输入游标 param[12] 复位（低相位 0 / 高相位 1），f 据此从
			// inp[0] 或 inp[idata] 起读；同一拍的第二个相位也会重读一遍同一组输入。
			g.st32_imm_mem(R_12, 12, 0);
			call_f(0);
			snapshot();
			g.st32_imm_mem(R_12, 12, 1);
			call_f(1);
			snapshot();
		} else {
			// 纯组合：一个相位就够，也不需要 prev。代码量与每拍内存流量都减半。
			g.st32_imm_mem(R_12, 12, 1);
			call_f(1);
		}
		g.dec_r(R_BX); // rbx 只在进 main 时由 [param+8] 载入一次；f 不碰 rbx
		g.patch32(g.jmp32(), loop_pos);
		g.patch32(je, g.pos());

		const uint8_t dsts[6] = { R_BX, R_BP, R_SI, R_DI, R_12, R_15 };
		for (int32_t i = 0; i < 6; i++) {
			g.mov_load64(R_AX, R_SP, 0x30 + 8 * i);
			g.mov_rr(dsts[i], R_AX);
		}
		g.add_imm32(R_SP, 0x70);
		g.pop_r(R_15);
		g.pop_r(R_12);
		g.pop_r(R_DI);
		g.pop_r(R_SI);
		g.pop_r(R_BP);
		g.pop_r(R_BX);
		g.xor_rr(R_AX, R_AX);
		g.ret();
	}

	// ---- 放 f 需要的只读数据：inp / out / param ----
	const int32_t image_code = (int32_t)g.pos();
	const int32_t d_inp = (buf_bytes + 15) & ~7;
	const int32_t d_out = d_inp + idata + 1;
	// ⚠ f 在组合求值时会把输出指针从 out 一直推到 out+odata，
	// 所以 out 区至少要留 odata+8 字节（+8 是 INP 游标多推进一格的安全余量）。
	// 原来只留 odata+8 却从 d_inp+idata+1 起算，输入端口一多 out 区就被压到
	// param 上——run() 写完 param 后 f 又把 param 覆盖成输出值，随后 main 的
	// 调度完全乱套，最后 ret 跳到垃圾地址。
	// 顺序必须是 inp(+1 余量) → out(+8 余量) → param，不能靠调换 d_inp/d_out 来绕。
	int32_t d_param = d_out + odata + 8;
	// 调试：param 区后留 64 字节（收尾删除）
	n_ret_cell = d_param + 16;
	n_pc = d_param;
	n_entry = (int32_t)fn_raise;
	n_fn_end = (int32_t)fn_body;
	n_inp = d_inp;
	n_out = d_out;
	n_st = 0;
	const size_t total = (size_t)image_code + (size_t)d_param + 64;
	while (g.code.size() < total) g.code.push_back(0x00);
	g.resolve();

	for (size_t k = 0; k + 6 < g.code.size(); k++) {
		if (g.code[k] == 0x4C && g.code[k + 1] == 0x8D && g.code[k + 2] == 0x1D) {
			int32_t rel = (int32_t)((uint32_t)g.code[k + 3] | ((uint32_t)g.code[k + 4] << 8) | ((uint32_t)g.code[k + 5] << 16) | ((uint32_t)g.code[k + 6] << 24));
		}
	}
	code = g.code;
	fixups = g.fixups;
	region_size = (int32_t)code.size();
	data_size = d_param + 24;
	_set_buf_base(image_code);
	rp_inp_ofs = image_code + d_inp;
	rp_out_ofs = image_code + d_out;
	rp_param_ofs = image_code + d_param;
	rp_debug_bytes = d_param + 64;
	image_code_cached = image_code;
	buf_shape_cached = (int32_t)buf_bytes;
	idata_cached = idata;
	odata_cached = odata;
	// ⚠ 以上三个偏移必须跟代码里 d_* 一致。_set_buf_base() 用的是 _state_size()
	// （含 N 源 AND 追加的临时槽），d_inp 也从**同一个** buf_bytes 推出来；
	// 两边一旦不一致，run() 写的 inp 会落进临时槽区、状态/prev 也整体错位。
	// 编译末尾在这里做一份自检，谁改动了布局第一时间暴露。
	const int32_t sz_check = _state_size();
	if (buf_off + sz_check > rp_inp_ofs) {
		_fail(vformat("布局自检失败：state_size=%d 超出 inp 偏移 %d", sz_check, rp_inp_ofs - buf_off));
		return ERR_BUG;
	}
	if (odata == 0) {
		_fail(vformat("布局自检失败：输出端口数为 0（image=%d d_out=%d）", image_code, d_out));
		return ERR_BUG;
	}
	// out 区必须装得下 odata 次写入（f 写完后 FOUT=out+odata，还有 +8 的余量要求）
	if (d_param - d_out < odata + 8) {
		_fail(vformat("布局自检失败：out 区 %d 字节装不下 %d 个输出", d_param - d_out, odata));
		return ERR_BUG;
	}

#ifdef _WIN32
	if (getenv("SW_NEWPAGE")) {
		// 实验（收尾删）：编译期只留容，执行期在子线程独立类里分配镜像
		image_code_cached = image_code;
		ready = true;
		return OK;
	}
	_region = VirtualAlloc(nullptr, (SIZE_T)region_size, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
	if (!_region) { _fail("VirtualAlloc 失败"); return ERR_CANT_CREATE; }
	{
		MEMORY_BASIC_INFORMATION mbi;
		VirtualQuery(code.data(), &mbi, sizeof(mbi));
		if (getenv("SW_IMGEXE") && mbi.State == MEM_COMMIT) {
			DWORD g_old = 0;
			VirtualProtect(mbi.BaseAddress, mbi.RegionSize, PAGE_EXECUTE_READWRITE, &g_old);
		}
		if (getenv("SW_Q")) {
			char b[96];
			snprintf(b, sizeof(b), "DBG sysexe state=%x prot=%x", (unsigned)mbi.State, (unsigned)mbi.Protect);
			UtilityFunctions::print(b);
		}
		if (!getenv("SW_Q")) {

		}
	}
	if (getenv("SW_XD")) {
		DWORD t_old = 0;
		VirtualProtect(_region, (SIZE_T)region_size, PAGE_EXECUTE_READWRITE, &t_old);
		memmove((uint8_t *)_region + 32, code.data(), code.size());
		int32_t pad_ = (int32_t)region_size - 32 - (int32_t)code.size();
		if (pad_ > 0) memset((uint8_t *)_region + 32 + code.size(), 0x90, (size_t)pad_);
		ready = true;
		return OK;
	}
	memcpy(_region, code.data(), code.size());
	DWORD old = 0;
	// ⚠ 代码区与数据缓冲区（buf_off 之后）在同一块 VirtualAlloc 内存里：
	// 只给 PAGE_EXECUTE_READ 会让 reset_state()/run() 写 inp 时 ACCESS_VIOLATION。
	// 这里整块给 EXECUTE_READWRITE；W^X 拆分（代码页 RX + 数据页 RW）见 TODO。
	if (!VirtualProtect(_region, (SIZE_T)region_size, PAGE_EXECUTE_READWRITE, &old)) {
		_fail(vformat("VirtualProtect 失败（GetLastError=%d）", (int)GetLastError()));
		return ERR_CANT_CREATE;
	}
	ready = true;
	return OK;
#else
	_fail("SWCircuitJit 只支持 Windows x64");
	return ERR_UNAVAILABLE;
#endif
}

// ============================================================================
// 运行
// ============================================================================
int32_t SWCircuitJit::run(int32_t p_cycles, const PackedByteArray &p_inputs) {
#ifdef _WIN32
	if (!ready || p_cycles <= 0) return 0;
	const int32_t n = p_cycles > MAX_CYCLES ? MAX_CYCLES : p_cycles;
	// ⚠ inp/out/param/状态都在「代码之后」的同一段偏移里：代码与数据必须出自同一块基址——
	//   f 里除 rsp(sret) 外所有地址都是 lea [rsp+disp] 算出来的，换基址会把数据全写进代码段。
	uint8_t *base = (uint8_t *)_region;
	uint8_t *inp = base + rp_inp_ofs;
	const int32_t n_in = (int32_t)in_slots.size();
	const int32_t pn = p_inputs.size();
	for (int32_t i = 0; i < n_in; i++) {
		inp[i] = (i < pn) ? (uint8_t)(p_inputs[i] & 1) : 0;
	}
	uint8_t *param = base + rp_param_ofs;
	memset(param, 0, 16);
	param[0] = 0;
	// 拍数按 32 位小端写入 [param+8]（main 用 mov r32,[param+8] 读），上限 MAX_CYCLES。
	{
		uint32_t v = (uint32_t)n;
		param[8] = (uint8_t)(v & 0xFF);
		param[9] = (uint8_t)((v >> 8) & 0xFF);
		param[10] = (uint8_t)((v >> 16) & 0xFF);
		param[11] = (uint8_t)((v >> 24) & 0xFF);
	}
	// ⚠ 代码永远在 _region 里；只有数据区可能被外部缓冲区接管（外部缓冲模式下 rsp 是裸内存）
	FnTy fnf = (FnTy)((uint8_t *)_region + fn_body);
	uint8_t *buf = _runtime_buf();
	uint8_t *out = buf + st_out_ofs();
	uint8_t *prev = buf + st_prev_ofs();
	const size_t sc = (size_t)slot_count;
	// 每个相位结束都快照 prev：寄存器/计数器靠 !prev[clk]&cur[clk] 判上升沿，
	// 若整拍只快照一次，下一拍的 prev[clk] 恒为 1，永远采不到沿。
	for (int32_t i = 0; i < n; i++) {
		if (need_state) {
			param[4] = 0;
			param[12] = 0;
			fnf(buf, inp, out, param);
			memcpy(prev, buf, sc);
			param[4] = 1;
			param[12] = 1;
			fnf(buf, inp, out, param);
			memcpy(prev, buf, sc);
		} else {
			param[4] = 1;
			param[12] = 1;
			fnf(buf, inp, out, param);
		}
	}
	return n;
#else
	(void)p_cycles; (void)p_inputs;
	return 0;
#endif
}

int32_t SWCircuitJit::run_phases(int32_t p_phases, const PackedByteArray &p_inputs) {
#ifdef _WIN32
	if (!ready || p_phases <= 0) return 0;
	const int32_t n = p_phases > MAX_PHASES ? MAX_PHASES : p_phases;
	uint8_t *base = (uint8_t *)_region;
	uint8_t *inp = base + rp_inp_ofs;
	const int32_t n_in = (int32_t)in_slots.size();
	const int32_t pn = p_inputs.size();
	for (int32_t i = 0; i < n_in; i++) {
		inp[i] = (i < pn) ? (uint8_t)(p_inputs[i] & 1) : 0;
	}
	uint8_t *param = base + rp_param_ofs;
	uint8_t *buf = _runtime_buf();
	// 输出端口写进 buf 的 out 区（buf + final_slot + slot），get_state() 才看得到
	uint8_t *out = buf + st_out_ofs();
	FnTy fn = (FnTy)((uint8_t *)_region + fn_body);
	for (int32_t i = 0; i < n; i++) {
		param[4] = (uint8_t)(i & 1);
		param[12] = (uint8_t)(i & 1);
		fn(buf, inp, out, param);
	}
	return n;
#else
	(void)p_phases; (void)p_inputs;
	return 0;
#endif
}
// ============================================================================
// 状态
// ============================================================================
PackedByteArray SWCircuitJit::get_state() const {
	PackedByteArray out;
	if (!ready) return out;
	const int32_t sz = _state_size();
	out.resize(sz);
	memcpy(out.ptrw(), _runtime_buf(), (size_t)sz);
	return out;
}

PackedByteArray SWCircuitJit::get_outputs() const {
	PackedByteArray out;
	if (!ready) return out;
	const int32_t n = (int32_t)out_slots.size();
	out.resize(n);
	if (n > 0) memcpy(out.ptrw(), _runtime_buf() + st_out_ofs(), (size_t)n);
	return out;
}

void SWCircuitJit::reset_state() {
	if (!ready) return;
	memset(_runtime_buf(), 0, (size_t)_state_size());
}

void SWCircuitJit::set_state(const PackedByteArray &p_state) {
	if (!ready) return;
	const int32_t sz = _state_size();
	const int32_t n = p_state.size() < sz ? p_state.size() : sz;
	uint8_t *buf = _runtime_buf();
	memset(buf, 0, (size_t)sz);
	if (n > 0) memcpy(buf, p_state.ptr(), (size_t)n);
}

bool SWCircuitJit::copy_state_from(const Ref<SWCircuitJit> &p_other) {
	if (!p_other.is_valid() || !ready || !p_other->ready) return false;
	if (p_other->final_slot_count != final_slot_count || p_other->slot_count != slot_count ||
			p_other->state_kind != state_kind) {
		return false;
	}
	memcpy(_runtime_buf(), p_other->_runtime_buf(), (size_t)_state_size());
	return true;
}

PackedByteArray SWCircuitJit::debug_inp() const {
	PackedByteArray out;
	if (!ready || rp_inp_ofs <= 0) return out;
	const int32_t n = (int32_t)in_slots.size() + 1;
	out.resize(n);
	memcpy(out.ptrw(), (const uint8_t *)ext_buf + rp_inp_ofs, (size_t)n);
	return out;
}

// 调试专用：在一次 run 前后各拍一张镜像快照，返回被写的字节位置与值
// 结果数组：[起始偏移, 长度, 字节...] 表示 [start, start+len) 每字节的 run 后值
PackedInt32Array SWCircuitJit::debug_diff_run(int32_t p_cycles, const PackedByteArray &p_inputs) {
	PackedInt32Array out;
	if (!ready) return out;
	std::vector<uint8_t> before((size_t)region_size);
	memcpy(before.data(), _region, (size_t)region_size);
	run(p_cycles, p_inputs);
	const uint8_t *after = (const uint8_t *)_region;
	// 找第一个与最后一个变化位置
	int32_t first = -1, last = -1;
	for (int32_t i = 0; i < region_size; i++) {
		if (before[(size_t)i] != after[i]) {
			if (first < 0) first = i;
			last = i;
		}
	}
	if (first < 0) {
		out.push_back(-1);
		out.push_back(0);
		return out;
	}
	out.push_back(first);
	out.push_back(last - first + 1);
	for (int32_t i = first; i <= last; i++) out.push_back((int32_t)after[i]);
	return out;
}

// 与 debug_diff_run 完全相同的代码，但刻意不带默认参数：
// 用它对照验证「带 DEFVAL 绑定 + 非 POD 末参」的 ABI 错配
PackedInt32Array SWCircuitJit::debug_diff_run2(int32_t p_cycles, const PackedByteArray &p_inputs) {
	PackedInt32Array out;
	if (!ready) return out;
	std::vector<uint8_t> before((size_t)region_size);
	memcpy(before.data(), _region, (size_t)region_size);
	run(p_cycles, p_inputs);
	const uint8_t *after = (const uint8_t *)_region;
	int32_t first = -1, last = -1;
	for (int32_t i = 0; i < region_size; i++) {
		if (before[(size_t)i] != after[i]) {
			if (first < 0) first = i;
			last = i;
		}
	}
	out.push_back(first < 0 ? -1 : first);
	out.push_back(first < 0 ? 0 : last - first + 1);
	return out;
}

// 调试（收尾删）：两块页各拷一份镜像
// 调试（收尾删）：kernel32 直调桥
Variant SWCircuitJit::call(const String &p_name, const Array &p_args) const {
	typedef LPVOID(WINAPI * VirtualAlloc_t)(LPVOID, SIZE_T, DWORD, DWORD);
	typedef BOOL(WINAPI * VirtualProtect_t)(LPVOID, SIZE_T, DWORD, PDWORD);
	typedef HANDLE(WINAPI * CreateFileA_t)(LPCSTR, DWORD, DWORD, LPSECURITY_ATTRIBUTES, DWORD, DWORD, HANDLE);
	static HMODULE h = LoadLibraryA("kernel32.dll");
	if (p_name == "ImageRead") {
		PackedByteArray b;
		b.resize((int64_t)p_args[1].operator int64_t());
		memcpy(b.ptrw(), (const void *)(uintptr_t)p_args[0].operator int64_t(), (size_t)b.size());
		return b;
	}
	if (p_name == "ExecTest") {
		uint8_t *m = (uint8_t *)(uintptr_t)p_args[0].operator int64_t();
		static uint64_t stk[8192];
		uint64_t base = (uint64_t)(uintptr_t)m;
		uint64_t *sp = &stk[4096];
		if (n_st > 0) {
			memset((char *)m + n_ret_cell, 0, (size_t)n_st);
			memset((char *)m + buf_off, 0, (size_t)n_st);
		}
		sp[-1] = base + (uint64_t)n_fn_end;
		sp[0] = base + (uint64_t)n_ret_cell;
		sp[1] = base + (uint64_t)n_pc;
		uint64_t newrsp = (uint64_t)(uintptr_t)((char *)p_args[1].operator int64_t() - (char *)m);
		uint64_t fn = base + (uint64_t)n_entry;
		int64_t rax = 0;
		__asm {
			mov r12, rsp
			mov rsp, newrsp
			mov rcx, base
			add rcx, n_inp
			mov rdx, base
			add rdx, n_out
			mov rax, fn
			call rax
			mov newrsp, rsp
			mov rsp, r12
		}
		(void)sp;
		return Variant(rax);
	}
	if (p_name == "ProtectProbe") {
		DWORD o = 0;
		if (p_args.size() > 1) { uint64_t ov = (uint64_t)p_args[1].operator int64_t(); if (ov != 0) memcpy((void *)(uintptr_t)ov, &o, sizeof(o)); }
		BOOL r = VirtualProtect((void *)(uintptr_t)p_args[0].operator int64_t(), 0x400, PAGE_READWRITE, &o);
		return Variant((int64_t)(((int64_t)r << 32) | (int64_t)o));
	}
	if (p_name == "ReadBytes") {
		int64_t a = p_args[0].operator int64_t(); int64_t n = p_args[1].operator int64_t();
		PackedByteArray b; b.resize((int)n); memcpy(b.ptrw(), (void *)(uintptr_t)a, (size_t)n);
		return b;
	}
	if (p_name == "VirtualQuery") {
		MEMORY_BASIC_INFORMATION mbi;
		ZeroMemory(&mbi, sizeof(mbi));
		{ char bb[160]; snprintf(bb, sizeof(bb), "DBG vq arg in=%p as_i64=%lld as_dbl=%f", (void *)(uintptr_t)p_args[0].operator int64_t(), (long long)p_args[0].operator int64_t(), (double)p_args[0].operator double()); UtilityFunctions::print(bb); }
		SIZE_T n = VirtualQuery((void *)(uintptr_t)p_args[0].operator int64_t(), &mbi, sizeof(mbi));
		UtilityFunctions::print("DBG vq n=", (int64_t)n, " e=", (int)(n ? 0 : GetLastError()), " base=", (int64_t)(uintptr_t)mbi.BaseAddress, " sz=", (int64_t)mbi.RegionSize, " st=", (int)mbi.State, " pr=", (int)mbi.AllocationProtect, " cur=", (int)mbi.Protect, " type=", (int)mbi.Type);
		return (int64_t)(n ? mbi.State : 0);
	}
	if (p_name == "GetCurrentProcessId") {
		return (int64_t)GetCurrentProcessId();
	}
	if (p_name == "IsBadWritePtr") {
		typedef BOOL(WINAPI * IsBad_t)(LPVOID, UINT_PTR);
		auto f = (IsBad_t)GetProcAddress(h, "IsBadWritePtr");
		return (int64_t)f((void *)(uintptr_t)p_args[0].operator int64_t(), (UINT_PTR)16);
	}
	if (p_name == "IsBadReadPtr") {
		typedef BOOL(WINAPI * IsBad_t)(LPVOID, UINT_PTR);
		auto f = (IsBad_t)GetProcAddress(h, "IsBadReadPtr");
		return (int64_t)f((void *)(uintptr_t)p_args[0].operator int64_t(), (UINT_PTR)16);
	}
	if (p_name == "GetTickCount") {
		return (int64_t)GetTickCount64();
	}
	if (p_name == "VirtualAlloc") {
		auto f = (VirtualAlloc_t)GetProcAddress(h, "VirtualAlloc");
		return (int64_t)(uintptr_t)f((void *)(uintptr_t)p_args[0].operator int64_t(), (SIZE_T)p_args[1].operator int64_t(), (DWORD)p_args[2].operator int64_t(), (DWORD)p_args[3].operator int64_t());
	}
	if (p_name == "VirtualProtect") {
		auto f = (VirtualProtect_t)GetProcAddress(h, "VirtualProtect");
		DWORD o = 0;
		UtilityFunctions::print("DBG vp0 ", (int)p_args[1].operator int64_t(), " ", (int64_t)(p_args[0].operator int64_t()));
		if (p_args.size() > 3) { uint64_t ov = (uint64_t)p_args[3].operator int64_t(); if (ov != 0) memcpy((void *)(uintptr_t)ov, &o, sizeof(o)); }
		BOOL r = f((void *)(uintptr_t)p_args[0].operator int64_t(), (SIZE_T)p_args[1].operator int64_t(), (DWORD)p_args[2].operator int64_t(), &o);
		UtilityFunctions::print("DBG vp r=", (int)r, " e=", (int)GetLastError(), " a=", (int)p_args[0].operator int64_t(), " n=", (int)p_args[1].operator int64_t(), " pr=", (int)p_args[2].operator int64_t(), " o=", (int)o);
		return (int64_t)r;
	}
	if (p_name == "GetStdHandle") {
		HANDLE hh = GetStdHandle((DWORD)p_args[0].operator int64_t());
		return (int64_t)(uintptr_t)hh;
	}
	return Variant();
}

// 调试（收尾删）：写任意地址
void SWCircuitJit::debug_write(int64_t p_dst, const PackedByteArray &p_src) {
	if (p_dst == 0 || p_src.size() <= 0) return;
	memcpy((void *)(uintptr_t)p_dst, p_src.ptr(), (size_t)p_src.size());
}

// 调试（收尾删）：镜像指针
int64_t SWCircuitJit::debug_imgptr() const { return _region ? (int64_t)(uintptr_t)_region : 0; }

// 调试（收尾删）：拷贝镜像到新页
int64_t SWCircuitJit::debug_imagemalloc(int64_t p_src, int64_t p_n) {
	uint8_t *p = (uint8_t *)VirtualAlloc(nullptr, (SIZE_T)p_n, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
	if (!p) return 0;
	memcpy(p, (const void *)p_src, (size_t)p_n);
	DWORD o = 0;
	VirtualProtect(p, (SIZE_T)p_n, PAGE_EXECUTE_READWRITE, &o);
	return (int64_t)(uintptr_t)p;
}

// 调试（收尾删）：按 shift 整体搬移代码并补 NOP
int64_t SWCircuitJit::debug_movecode(int64_t p_src, int64_t p_n, int64_t p_dst, int32_t p_shift) {
	DWORD o = 0;
	VirtualProtect((void *)p_dst, (SIZE_T)(p_n + p_shift + 64), PAGE_EXECUTE_READWRITE, &o);
	memmove((uint8_t *)p_dst + p_shift, (const uint8_t *)p_src, (size_t)p_n);
	if (p_shift > 0) memset((uint8_t *)p_dst, 0x90, (size_t)p_shift);
	return (int64_t)(uintptr_t)((const uint8_t *)p_dst + p_shift);
}
// 调试（收尾删）：内存读写
int64_t SWCircuitJit::rd64(int64_t p_base, int32_t p_off) const { return *(const int64_t *)((const uint8_t *)p_base + p_off); }

void SWCircuitJit::wr64(int64_t p_base, int32_t p_off, int64_t p_val) const { *(int64_t *)((uint8_t *)p_base + p_off) = p_val; }

// 调试（收尾删除）：对一块镜像做「执行 N 次、记录内层耗时」
int64_t SWCircuitJit::debug_timeimg(int64_t p_mem, int32_t p_n, int64_t p_entry) {
	const uint8_t *m = (const uint8_t *)p_mem;
	if (!ready || !m) return -1;
	int32_t fn_off = (int32_t)rd64(p_mem, 0);
	if (getenv("SW_NOF")) fn_off = 0;
	if (getenv("SW_OF")) fn_off = (int32_t)strtol(getenv("SW_OF"), nullptr, 10);
	const void *fn = p_entry != 0 ? (const void *)p_entry : (const void *)(m + fn_off);
	const int32_t d_inp_ = (buf_shape_cached + 15) & ~7;
	void *buf = (void *)(m + image_code_cached);
	void *inp_v = (void *)(m + image_code_cached + d_inp_);
	void *out_v = (void *)(m + image_code_cached + d_inp_ + idata_cached + 1);
	void *param = (void *)(m + buf_off + idata_cached + 1 + odata_cached + 8);
	((int32_t *)param)[3] = 1;
	volatile uint64_t acc = 0;
	LARGE_INTEGER f0, s0, s1, f1;
	QueryPerformanceFrequency(&f0);
	QueryPerformanceCounter(&s0);
	for (int32_t k = 0; k < p_n; k++) {
		((int32_t *)param)[1] = 1;
		acc = (volatile uint64_t)((uint64_t(__fastcall *)(void *, void *, void *, void *))fn)(buf, inp_v, out_v, param);
		((int32_t *)param)[1] = 0;
		acc = (volatile uint64_t)((uint64_t(__fastcall *)(void *, void *, void *, void *))fn)(buf, inp_v, out_v, param);
	}
	QueryPerformanceCounter(&s1);
	(void)f1;
	return (int64_t)((s1.QuadPart - s0.QuadPart) * 1000000 / f0.QuadPart);
}

void SWCircuitJit::debug_set_field(int32_t p_which, int64_t p_val) {
	if (p_which == 1) image_code_cached = (int32_t)p_val;
	else if (p_which == 2) idata_cached = (int32_t)p_val;
	else if (p_which == 3) odata_cached = (int32_t)p_val;
}

PackedByteArray SWCircuitJit::debug_param() const {
	PackedByteArray out;
	if (!ready || rp_param_ofs <= 0) return out;
	out.resize(rp_debug_bytes);
	memcpy(out.ptrw(), (const uint8_t *)ext_buf + rp_param_ofs, rp_debug_bytes);
	return out;
}

// ============================================================================
// 外部数据缓冲区（子线程模式）
// ============================================================================
int32_t SWCircuitJit::get_region_size() const { return ready ? region_size : 0; }

int32_t SWCircuitJit::get_data_size() const { return ready ? data_size : 0; }

bool SWCircuitJit::bind_external_buf(int64_t p_ptr) const {
	// 外部缓冲按旧设计（只数据换基址）已废弃：JIT 用 sret 基址寻址数据，代码与数据必须在同一块内存。
	// 子线程模式改走 alloca_region()：整块镜像（代码+数据）拷到 runner 自持的裸内存。
	(void)p_ptr;
	return false;
}

void SWCircuitJit::unbind_external_buf() const {
	const_cast<SWCircuitJit *>(this)->ext_buf = nullptr;
}

// 整块镜像搬家（子线程模式）：新开一块 VirtualAlloc，把代码+数据原样拷过去并改可执行。
// 返回值 = FnTy 入口（已带上新基址），0 表示失败。
// 用它的调用方从此只碰裸内存：JIT 对象被 GC/重置、COW 缓冲区被主线程改写都不影响子线程。
// ⚠ 镜像在 compile() 时已按旧基址把 rip 相对位移固化（fixups 早被清空），
//   新块基址不同就必须按「固定目标 − 新位移位置」重算，不能把原来那 4 字节位移直接搬过去。
int64_t SWCircuitJit::alloca_region() const {
	if (!ready || region_size <= 0) return 0;
#ifdef _WIN32
	void *p = VirtualAlloc(nullptr, (SIZE_T)region_size, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
	if (!p) return 0;
	memcpy(p, _region, (size_t)region_size);
	uint8_t *dst = (uint8_t *)p;
	const uint8_t *src = (const uint8_t *)_region;
	// 只认两种带 rip 相对操作数的形态：lea r11,[rip+d32] = 4C 8D 1D，movzx eax,[rip+d32] = 0F B6 05
	const size_t nbytes = (size_t)region_size;
	for (size_t k = 0; k + 7 <= nbytes; k++) {
		bool hit = src[k] == 0x4C && src[k + 1] == 0x8D && src[k + 2] == 0x1D;
		if (!hit) hit = src[k] == 0x0F && src[k + 1] == 0xB6 && src[k + 2] == 0x05;
		if (!hit) continue;
		const size_t dpos = k + 3; // 位移字段相对整段代码的偏移
		int32_t d = 0;
		memcpy(&d, src + dpos, 4);
		const int64_t target = (int64_t)(dpos + 4) + (int64_t)d; // 相对代码段起点的固定目标
		const int32_t nd = (int32_t)(target - (int64_t)(dpos + 4));
		memcpy(dst + dpos, &nd, 4);
		k = dpos + 3;
	}
	DWORD old = 0;
	if (!VirtualProtect(p, (SIZE_T)region_size, PAGE_EXECUTE_READWRITE, &old)) {
		VirtualFree(p, 0, MEM_RELEASE);
		return 0;
	}
	return (int64_t)(uintptr_t)((uint8_t *)p + fn_body);
#else
	return 0;
#endif
}

// 自造裸内存：64 字节对齐，尺寸 = region_size，初值与绑定语义一致（全 0）。
// 返回地址（给子线程写），失败返 0；配对调用 free_data_buf()。
int64_t SWCircuitJit::alloca_data_buf() const {
	if (!ready) return 0;
#ifdef _WIN32
	const int32_t need = region_size > 0 ? region_size : data_size + buf_off + 16;
	void *p = VirtualAlloc(nullptr, (SIZE_T)need, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
	if (!p) return 0;
	memset(p, 0, (size_t)need);
	return (int64_t)(uintptr_t)p;
#else
	return 0;
#endif
}

void SWCircuitJit::free_data_buf() const {
	const_cast<SWCircuitJit *>(this)->ext_buf = nullptr;
}

// 释放 alloca_region() 搬出来的整块镜像（传入的是它返回的入口指针；0 忽略）
void SWCircuitJit::free_region(int64_t p_fn) const {
#ifdef _WIN32
	if (p_fn == 0) return;
	uint8_t *base = (uint8_t *)(uintptr_t)p_fn - fn_body;
	VirtualFree(base, 0, MEM_RELEASE);
#else
	(void)p_fn;
#endif
}

// 镜像内各区的裸地址（全 0 时返回 0）
int64_t SWCircuitJit::region_data(int64_t p_fn) const {
	if (p_fn == 0) return 0;
	return (int64_t)((uint8_t *)(uintptr_t)p_fn - fn_body + buf_off);
}
int64_t SWCircuitJit::region_inp(int64_t p_fn) const {
	if (p_fn == 0) return 0;
	return (int64_t)((uint8_t *)(uintptr_t)p_fn - fn_body + rp_inp_ofs);
}
int64_t SWCircuitJit::region_out(int64_t p_fn) const {
	if (p_fn == 0) return 0;
	return (int64_t)((uint8_t *)(uintptr_t)p_fn - fn_body + rp_out_ofs);
}
int64_t SWCircuitJit::region_param(int64_t p_fn) const {
	if (p_fn == 0) return 0;
	return (int64_t)((uint8_t *)(uintptr_t)p_fn - fn_body + rp_param_ofs);
}

PackedByteArray SWCircuitJit::dump_code_bytes() const {
	PackedByteArray out;
	if (code.empty()) return out;
	String s;
	char line[160];
	for (size_t i = 0; i < code.size(); i++) {
		if (i % 16 == 0) {
			snprintf(line, sizeof(line), "%04X: ", (unsigned)i);
			s += line;
		}
		snprintf(line, sizeof(line), "%02X ", (unsigned)code[i]);
		s += line;
		if ((i % 16 == 15) || (i + 1 == code.size())) s += "\n";
	}
	const CharString utf8 = s.utf8();
	out.resize((int32_t)utf8.length());
	if (utf8.length() > 0) memcpy(out.ptrw(), utf8.get_data(), (size_t)utf8.length());
	return out;
}

Array SWCircuitJit::self_test() {
	Array r;
#ifdef _WIN32
	// MS x64 调用约定：整数参数在 rcx, rdx, r8, r9，返回值在 rax。
	// 所以「两参数相加返回」必须生成 mov rax, rcx; add rax, rdx; ret。
	X64Gen g;
	g.mov_rr(R_AX, R_CX);
	g.add_rr(R_AX, R_DX);
	g.ret();
	g.resolve();
	void *mem = VirtualAlloc(nullptr, 4096, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
	if (!mem) { r.push_back(false); r.push_back("VirtualAlloc 失败"); return r; }
	memset(mem, 0xCC, 4096);
	memcpy(mem, g.code.data(), g.code.size());
	DWORD old = 0;
	VirtualProtect(mem, 4096, PAGE_EXECUTE_READWRITE, &old);
	FlushInstructionCache(GetCurrentProcess(), mem, g.code.size());
	typedef uint64_t (*AddFn)(uint64_t, uint64_t);
	const uint64_t got = ((AddFn)mem)(700, 42);
	VirtualFree(mem, 0, MEM_RELEASE);
	const bool ok = (got == 742);
	String hexs;
	for (size_t k = 0; k < g.code.size(); k++) {
		char buf[4];
		snprintf(buf, sizeof(buf), "%02X ", (unsigned)g.code[k]);
		hexs += buf;
	}
	r.push_back(ok);
	r.push_back(String("rcx+rdx -> ") + hexs + "= " + String::num_int64((int64_t)got) + (ok ? " OK" : " WRONG(expect 742)"));
	return r;
#else
	r.push_back(false);
	r.push_back("非 Windows x64，JIT 不可用");
	return r;
#endif
}
String SWCircuitJit::describe_layout() const {
	String s;
	UtilityFunctions::print("DBG dl0");
	int32_t dbg_z = 1;
	UtilityFunctions::print(String::num_int64(dbg_z));
	s += vformat("code=%d B  slot=%d  final_slot=%d  gates=%d  regs=%d  counters=%d  clock=%s  状态=%d\n",
			(int32_t)code.size(), slot_count, final_slot_count, gate_count, reg_count, cntr_count,
			has_clock ? "yes" : "no", state_count);
	const int32_t st_out = final_slot_count + slot_count;
	const int32_t st_stat = st_out + (int32_t)out_slots.size();
	s += vformat("缓冲：[slot 0..%d) [prev %d..%d) [out %d..%d) [state %d..%d)  共 %d 字节\n",
			final_slot_count, final_slot_count, st_out, st_out, st_stat, st_stat, st_stat + state_count,
			_state_size());
	int32_t k = 0;
	if (has_clock) s += vformat("  state[%d] 时钟相位 @ slot %d\n", k++, clk_slots[0]);
	for (int32_t i = 0; i < reg_count && i < 8; i++) {
		s += vformat("  state[%d] REG#%d  Q=slot%d D=slot%d CLK=slot%d\n", k++, i, reg_q[i], reg_d[i], reg_c[i]);
	}
	k += reg_count > 8 ? 0 : 0;
	for (int32_t i = 0; i < cntr_count && i < 4; i++) {
		s += vformat("  state[..] COUNTER#%d 位宽 %d\n", i, cntr_len[i]);
	}
	return s;
}

} // namespace godot
