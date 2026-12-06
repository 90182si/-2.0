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
#include <cstdarg>
#include <cstdio>
#include <cstring>
#include <string>
#include <unordered_map>

namespace godot {

namespace {
#ifdef _WIN32
} // 临时闭合匿名命名空间（SEH 辅助函数用不到内部类型）

// 调试期专用：捕获执行 JIT 代码时的硬件异常。
// ⚠ 处理块里不能出现带析构的 C++ 对象（MSVC 报 C2712），只落数字，打印交给调用方。
static int g_seh_code = 0;
static int64_t g_seh_rip_off = -1;
static void *g_seh_fault = nullptr;
// 过滤器（_exception_info 只能在 __except 的过滤表达式里用）
static int _seh_filter(EXCEPTION_POINTERS *ep, uint8_t *base) {
	g_seh_code = (int)ep->ExceptionRecord->ExceptionCode;
	g_seh_rip_off = base ? (int64_t)((uint8_t *)ep->ExceptionRecord->ExceptionAddress - base) : -1;
	g_seh_fault = (void *)ep->ExceptionRecord->ExceptionInformation[1];
	return EXCEPTION_EXECUTE_HANDLER;
}
static int _seh_call(void *(__cdecl *fn)(void *, const void *, void *, const void *),
		void *a, const void *b, void *c, const void *d, uint8_t *base = nullptr, int32_t fn_ofs = 0) {
	(void)fn_ofs;
	__try {
		fn(a, b, c, d);
	} __except (_seh_filter(GetExceptionInformation(), base)) {
		return g_seh_code;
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

	// ---------------- 汇编清单（只给代码显示面板看） ----------------
	// 每条指令记一行文本，编译完由 listing() 拼成多行字符串。**默认关**：生产路径的
	// JIT 编译不该为「给人看」付任何开销，面板侧先 set_asm_enabled(true) 再 compile。
	// 事后反汇编不可行（fixups 已被 resolve 消费），所以只能在发射时顺手记。
	struct AsmLine {
		std::string text;
		size_t disp_at; // rel32 字段在 code 里的偏移；kNoDisp = 本行没有分支/寻址目标
		bool is_label;  // 标签行（不打行号）
	};
	static constexpr size_t kNoDisp = (size_t)-1;
	bool log_asm = false;
	std::vector<AsmLine> asm_log;
	// 命名标签：(code 偏移, 名字)。listing() 把分支的绝对偏移换回「标签+偏移」。
	std::vector<std::pair<size_t, std::string>> labels;

	// 寄存器名（rn = 64 位，rn8 = 8 位）。
	static const char *rn(uint8_t r) {
		static const char *N[16] = { "rax", "rcx", "rdx", "rbx", "rsp", "rbp", "rsi", "rdi",
			"r8", "r9", "r10", "r11", "r12", "r13", "r14", "r15" };
		return N[r & 15];
	}
	static const char *rn8(uint8_t r) {
		static const char *N[16] = { "al", "cl", "dl", "bl", "spl", "bpl", "sil", "dil",
			"r8b", "r9b", "r10b", "r11b", "r12b", "r13b", "r14b", "r15b" };
		return N[r & 15];
	}
	// jcc/setcc 的条件码后缀（0..15：o,no,b,ae,e,ne,be,a,s,ns,p,np,l,ge,le,g）
	static const char *cc_name(uint8_t cc) {
		static const char *C[16] = { "o", "no", "b", "ae", "e", "ne", "be", "a",
			"s", "ns", "p", "np", "l", "ge", "le", "g" };
		return C[cc & 15];
	}
	static std::string mem_of(const MemOp &m) {
		char buf[48];
		if (m.disp == 0) snprintf(buf, sizeof(buf), "[%s]", rn(m.base));
		else if (m.disp > 0) snprintf(buf, sizeof(buf), "[%s+%d]", rn(m.base), (int)m.disp);
		else snprintf(buf, sizeof(buf), "[%s-%d]", rn(m.base), (int)(-m.disp));
		return std::string(buf);
	}
	// 记一行指令（log_asm 关时直接返回，调用处仍需判一下，避免参数构造）
	void note(const char *fmt, ...) {
		if (!log_asm) return;
		char buf[320];
		va_list ap;
		va_start(ap, fmt);
		vsnprintf(buf, sizeof(buf), fmt, ap);
		va_end(ap);
		asm_log.push_back({ std::string(buf), kNoDisp, false });
	}
	// 带「rel32 字段偏移」的版本（分支 / rip 相对寻址），listing() 时回填目标
	void note_target(const char *fmt, size_t disp_at, ...) {
		if (!log_asm) return;
		char buf[320];
		va_list ap;
		va_start(ap, disp_at);
		vsnprintf(buf, sizeof(buf), fmt, ap);
		va_end(ap);
		asm_log.push_back({ std::string(buf), disp_at, false });
	}
	void label(const std::string &name) {
		if (!log_asm) return;
		labels.push_back({ code.size(), name });
		asm_log.push_back({ name + ":", kNoDisp, true });
	}
	// 绝对偏移 → 「最近的标签 + 偏移」
	std::string where(size_t target) const {
		const std::string *best = nullptr;
		size_t best_off = 0;
		for (const auto &l : labels) {
			if (l.first > target) continue;
			if (best == nullptr || l.first >= best_off) {
				best = &l.second;
				best_off = l.first;
			}
		}
		char buf[32];
		if (best == nullptr) {
			snprintf(buf, sizeof(buf), "+%d", (int)target);
			return std::string(buf);
		}
		if (best_off == target) return *best;
		snprintf(buf, sizeof(buf), "+%d", (int)(target - best_off));
		return *best + buf;
	}
	// 拼多行清单。head 是头部注释（可为空串）。
	std::string listing(const std::string &head) const {
		std::string out = head;
		int line_no = 0;
		for (const AsmLine &ln : asm_log) {
			out += "\n";
			if (!ln.is_label) {
				char num[16];
				snprintf(num, sizeof(num), "%5d  ", line_no++);
				out += num;
			}
			out += ln.text;
			if (ln.disp_at != kNoDisp) {
				int32_t rel = 0;
				std::memcpy(&rel, code.data() + ln.disp_at, sizeof(rel));
				const size_t target = (size_t)((int32_t)ln.disp_at + 4 + rel);
				out += "    ; -> ";
				out += where(target);
			}
		}
		return out;
	}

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
		// ⚠ base 低 3 位为 101（rbp/r13）时**绝对不能**用 mod=00：x64 里
		//   mod=00 + rm=101 是 RIP 相对寻址，而且不带位移字节。曾因此把
		//   `movzx rax,[rbp+0]`（snapshot 读 prev[slot0]）编成 3 字节的
		//   `movzx rax,[rip+xx]`——指令少 4 字节导致后续全部错位，最终
		//   野地址写入静默崩死（led 的 REG.D=slot 0 就是这个坑）。
		const bool base_is_bp = ((base & 7) == 5);
		int32_t mod = 2;
		if (disp == 0 && !has_sib && !base_is_bp) {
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
	// ⚠ SIB 的 index 字段只有 3 位，必须 & 7：以前写 (index << 3) 时 r8..r15
	//   的高位会溢出到 scale 字段——index=r15 编出 scale=×2（4E 8D 0C 7A =
	//   lea r9,[rdx+r15*2]），输入游标因此读到 inp[2] 而不是 inp[idata]，
	//   高相位永远拿到 0。index 恰好 < 8（如 idata=6）时歪打正着，所以旧测试没暴露。
	void sib_modrm(uint8_t op, uint8_t reg, uint8_t base, uint8_t index, bool byte_op = false) {
		// st8_idx（0x88）与输入游标那条 lea（0x8D）都走这里，两条各记一行
		if (log_asm) {
			if (op == 0x88) note("mov byte [%s+%s], %s", rn(base), rn(index), rn8(reg));
			else if (op == 0x8D) note("lea %s, [%s+%s]", rn(reg), rn(base), rn(index));
		}
		rex(code, !byte_op, reg & 8, index & 8, base & 8, byte_op);
		b8(op);
		b8(modrm(0, reg, 4));
		b8((uint8_t)(((index & 7) << 3) | (base & 7)));
	}

	// ---- 三条基本 load ----
	// 目标 = 8 位字节（memory / 寄存器 / 来自 rip 的数据）
	void ld8_mem(uint8_t dst, const MemOp &m) {
		if (log_asm) note("movzx %s, byte %s", rn(dst), mem_of(m).c_str());
		movzx_disp32(dst, m.base, m.disp);
	}
	// mov r32, [mem]（0x8B /r）—— 32 位零扩展，用于读拍数
	void ld32_mem(uint8_t dst, const MemOp &m) {
		if (log_asm) note("mov %s, dword %s", rn(dst), mem_of(m).c_str());
		// 位序 rex(W,R,X,B)：mov 只设 R=reg、B=base，X 恒 0。
		// base∈r8..r15 且低 3 位为 4(rsp/r12) 时 emit_mem_disp32 会自动补 SIB，
		// 以前把 base 位错填进 X：base 为 r8-r15 时读出来恒为 0。
		rex(code, false, dst & 8, false, m.base & 8, false);
		code.push_back(0x8B);
		emit_mem_disp32(dst & 7, m.base, m.disp);
	}
	void ld8_reg(uint8_t dst, uint8_t src) {
		if (log_asm) note("movzx %s, %s", rn(dst), rn8(src));
		rex(code, true, dst & 8, false, src & 8, false);
		b8(0x0F);
		b8(0xB6);
		b8(modrm(3, dst, src));
	}
	void ld8_rip(uint8_t dst, size_t target) {
		// 目标地址由 fixups/resolve 回填，这里只记 rel32 字段位置，listing() 时再算
		rex(code, true, dst & 8, false, false, false);
		b8(0x0F);
		b8(0xB6);
		b8(modrm(0, dst, 5));
		fixups.push_back({ code.size(), (int32_t)target });
		if (log_asm) note_target("movzx %s, byte [rip+rel]", code.size(), rn(dst));
		b32(0);
	}
	// 存 8 位（只取源寄存器的低 8 位）
	void st8_mem(uint8_t src, const MemOp &m) {
		// byte_op 不能再强发 REX：source ModRM 的 REX.R 是 reg=src、B 是 r/m=base，
		// 由 modrm_rm_disp32 自己按位拼；这里额外发一个 REX 只会错位。
		if (log_asm) note("mov byte %s, %s", mem_of(m).c_str(), rn8(src));
		modrm_rm_disp32(0x88, src, m.base, m.disp, true);
	}
	void st8_idx(uint8_t src, uint8_t base, uint8_t index) {
		sib_modrm(0x88, src, base, index, true);
	}
	void ld8_idx(uint8_t dst, uint8_t base, uint8_t index) {
		/* movzx r64, byte [base+index] */
		if (log_asm) note("movzx %s, byte [%s+%s]", rn(dst), rn(base), rn(index));
		rex(code, true, dst & 8, index & 8, base & 8, false);
		b8(0x0F);
		b8(0xB6);
		b8(modrm(0, dst, 4));
		b8((uint8_t)(((index & 7) << 3) | (base & 7)));
	}
	void st8_rip(uint8_t src, size_t target) {
		rex(code, false, src & 8, false, false, true);
		b8(0x88);
		b8(modrm(0, src, 5));
		fixups.push_back({ code.size(), (int32_t)target });
		if (log_asm) note_target("mov byte [rip+rel], %s", code.size(), rn8(src));
		b32(0);
	}
	// ---- 8 位寄存器 <-- 8 位内存 的 ALU：省掉一条 movzx ----
	// and al,[m8] / or al,[m8] / xor al,[m8]（opcode r/m8 <- r8 方向：22 / 0A / 32）。
	// 2 源门因此从 4 条指令（movzx,movzx,and,mov）降到 3 条，代码体积显著变小；
	// 而实测瓶颈正是取指带宽（ns/门 与代码字节数几乎成正比）。
	void alu8_mem(uint8_t opcode, uint8_t reg8, const MemOp &m) {
		const uint8_t rm8 = (uint8_t)(reg8 & 7);
		if (log_asm) {
			const char *op = (opcode == 0x22) ? "and" : (opcode == 0x0A) ? "or" : (opcode == 0x32) ? "xor" : "?";
			note("%s %s, byte %s", op, rn8(rm8), mem_of(m).c_str());
		}
		// REX.R=reg&8、REX.B=base&8、force=true；X 位必须为 0（以前把 base&8 塞进 X，base>=r8 时解码全错）
		rex(code, false, rm8 & 8, false, m.base & 8, true);
		b8(opcode);
		emit_mem_disp32(rm8, m.base, m.disp);
	}
	// 存 32 位立即数
	void st32_imm_mem(uint8_t base, int32_t disp, int32_t imm) {
		if (log_asm) note("mov dword %s, %d", mem_of(MemOp{ base, disp }).c_str(), (int)imm);
		// ⚠ 必须发 REX.B：base 是 r8..r15 时缺了它会把 [r12+disp] 编成 [rsp+disp]
		rex(code, false, false, false, base & 8, false);
		b8(0xC7);
		emit_mem_disp32(0, base, disp);
		b32((uint32_t)imm);
	}
	// 存 8 位立即数（C6 /0 ib）
	void st8_imm_mem(uint8_t base, int32_t disp, uint8_t imm) {
		if (log_asm) note("mov byte %s, %d", mem_of(MemOp{ base, disp }).c_str(), (int)imm);
		rex(code, false, false, false, base & 8, true);
		b8(0xC6);
		emit_mem_disp32(0, base, disp);
		b8(imm);
	}
	// cmp byte [base+disp], imm8（80 /7 ib）
	void cmp8_imm_mem(uint8_t base, int32_t disp, uint8_t imm) {
		if (log_asm) note("cmp byte %s, %d", mem_of(MemOp{ base, disp }).c_str(), (int)imm);
		rex(code, false, false, false, base & 8, true);
		b8(0x80);
		emit_mem_disp32(7, base, disp);
		b8(imm);
	}
	// or byte [base+disp], reg8（08 /r）——用来把「寄存器 Q 翻了」的脏标志累计进 param
	void or8_mem(uint8_t reg8, const MemOp &m) {
		if (log_asm) note("or byte %s, %s", mem_of(m).c_str(), rn8(reg8));
		rex(code, false, reg8 & 8, false, m.base & 8, true);
		b8(0x08);
		emit_mem_disp32(reg8 & 7, m.base, m.disp);
	}
	// cmp byte [base+disp], reg8（38 /r）——脏掩码判据：qhist 与 seen 比
	void cmp8_mem_reg(uint8_t reg8, const MemOp &m) {
		if (log_asm) note("cmp byte %s, %s", mem_of(m).c_str(), rn8(reg8));
		rex(code, false, reg8 & 8, false, m.base & 8, true);
		b8(0x38);
		emit_mem_disp32(reg8 & 7, m.base, m.disp);
	}
	// bt/bts dword [base+disp], imm8（0F BA /4 | /5 ib）
	// ext=4 → bt（只测 CF）；ext=5 → bts（测并置位）。位号 0..31 寻址 param 里的 32 位脏掩码。
	void bt_imm_mem32(uint8_t ext, uint8_t base, int32_t disp, uint8_t bit) {
		if (log_asm) note("%s dword %s, %d", (ext == 5) ? "bts" : "bt", mem_of(MemOp{ base, disp }).c_str(), (int)bit);
		rex(code, false, false, false, base & 8, false);
		b8(0x0F);
		b8(0xBA);
		emit_mem_disp32(ext, base, disp);
		b8(bit);
	}
	// test dword [base+disp], imm32（F7 /0 id）——剪枝判据：(mask & cond) == 0 则 ZF=1。
	// 只读、无 RMW 微码，比 bt/bts 便宜；imm32 直接带整段 qmask，一次就能测多寄存器。
	void test_imm32_mem(uint8_t base, int32_t disp, int32_t imm) {
		if (log_asm) note("test dword %s, 0x%X", mem_of(MemOp{ base, disp }).c_str(), (unsigned)(uint32_t)imm);
		rex(code, false, false, false, base & 8, false);
		b8(0xF7);
		emit_mem_disp32(0, base, disp);
		b32((uint32_t)imm);
	}

	// ---- 寄存器 / 立即数 ----
	void mov_rr(uint8_t dst, uint8_t src) {
		if (log_asm) note("mov %s, %s", rn(dst), rn(src));
		modrm_rr(0x89, Rr(dst), Rr(src));
	}
	// movzx r32, r8（0F B6 /r）
	void movzx_low(uint8_t dst, uint8_t src8) {
		if (log_asm) note("movzx %s, %s", rn(dst), rn8(src8));
		rex(code, true, dst & 8, false, src8 & 8, false);
		b8(0x0F);
		b8(0xB6);
		b8(modrm(3, dst, src8));
	}

	void mov_load64(uint8_t dst, uint8_t base, int32_t disp) {
		if (log_asm) note("mov %s, qword %s", rn(dst), mem_of(MemOp{ base, disp }).c_str());
		rex(code, true, dst & 8, false, base & 8, false);
		b8(0x8B);
		emit_mem_disp32(dst, base, disp);
	}
	void mov_store64(uint8_t base, int32_t disp, uint8_t src) {
		if (log_asm) note("mov qword %s, %s", mem_of(MemOp{ base, disp }).c_str(), rn(src));
		rex(code, true, src & 8, false, base & 8, false);
		b8(0x89);
		emit_mem_disp32(src, base, disp);
	}
	void lea_rip(uint8_t dst, size_t target) {
		rex(code, true, dst & 8, false, false, false);
		b8(0x8D);
		b8(modrm(0, dst, 5));
		fixups.push_back({ code.size(), (int32_t)target });
		if (log_asm) note_target("lea %s, [rip+rel]", code.size(), rn(dst));
		b32(0);
	}

	void add_rr(uint8_t dst, uint8_t src) { if (log_asm) note("add %s, %s", rn(dst), rn(src)); modrm_rr(0x01, Rr(dst), Rr(src)); /* op r/m(dst), reg(src) */ }
	void and_rr(uint8_t dst, uint8_t src) { if (log_asm) note("and %s, %s", rn(dst), rn(src)); modrm_rr(0x21, Rr(dst), Rr(src)); /* op r/m(dst), reg(src) */ }
	void or_rr(uint8_t dst, uint8_t src) { if (log_asm) note("or %s, %s", rn(dst), rn(src)); modrm_rr(0x09, Rr(dst), Rr(src)); /* op r/m(dst), reg(src) */ }
	void xor_rr(uint8_t dst, uint8_t src) { if (log_asm) note("xor %s, %s", rn(dst), rn(src)); modrm_rr(0x31, Rr(dst), Rr(src)); /* op r/m(dst), reg(src) */ }
	void op_imm32(uint8_t ext, uint8_t rm, int32_t imm, uint8_t opcode = 0x81) {
		rex(code, true, false, false, rm & 8, false);
		b8(opcode);
		b8(modrm(3, ext, rm));
		b32((uint32_t)imm);
	}
	void add_imm32(uint8_t rm, int32_t imm) { if (log_asm) note("add %s, %d", rn(rm), (int)imm); op_imm32(0, rm, imm); }
	void sub_imm32(uint8_t rm, int32_t imm) { if (log_asm) note("sub %s, %d", rn(rm), (int)imm); op_imm32(5, rm, imm); }
	void cmp_imm32(uint8_t rm, int32_t imm) { if (log_asm) note("cmp %s, %d", rn(rm), (int)imm); op_imm32(7, rm, imm); }
	void and_imm32(uint8_t rm, int32_t imm) { if (log_asm) note("and %s, %d", rn(rm), (int)imm); op_imm32(4, rm, imm); }
	void xor_imm8(uint8_t rm, uint8_t imm) {
		if (log_asm) note("xor %s, %d", rn(rm), (int)imm);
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
	void inc_r(uint8_t rm) { if (log_asm) note("inc %s", rn(rm)); grp(0, rm); }
	void dec_r(uint8_t rm) { if (log_asm) note("dec %s", rn(rm)); grp(1, rm); }
	// neg r32（F7 /3）——把 0/1 标志摊成 0/全 1 掩码，再用 and 取 idata
	void neg_r(uint8_t rm) {
		if (log_asm) note("neg %s", rn(rm));
		rex(code, true, false, false, rm & 8, false);
		b8(0xF7);
		b8(modrm(3, 3, rm));
	}
	// imul r64, r/m64, imm32（69 /r id）。单独一个方法而不是复用 op_imm32：
	// op_imm32 的 ext 是「opcode 扩展码」(0..7)，而 imul 的 ModRM.reg 是**目标寄存器**，
	// 需要 REX.R；混用会把 `imul r15,r15,n` 编成 `imul rdi,r15,n`（目标寄存器高位丢失）。
	void imul_rri(uint8_t dst, uint8_t src, int32_t imm) {
		if (log_asm) note("imul %s, %s, %d", rn(dst), rn(src), (int)imm);
		rex(code, true, dst & 8, false, src & 8, false);
		b8(0x69);
		b8(modrm(3, dst, src));
		b32((uint32_t)imm);
	}
	void test_rr(uint8_t a, uint8_t b) { if (log_asm) note("test %s, %s", rn(a), rn(b)); modrm_rr(0x85, Rr(a), Rr(b)); }
	// 置 8 位（setcc r/m8，0F 9x）：只用 AL..BL（r10b 走 REX），不碰高位零扩展语义。
	void setcc(uint8_t cc, uint8_t rm8) {
		if (log_asm) note("set%s %s", cc_name(cc), rn8(rm8));
		rex(code, false, false, false, rm8 & 8, true);
		b8(0x0F);
		b8((uint8_t)(0x90 | cc));
		b8(modrm(3, 0, rm8));
	}

	void push_r(uint8_t r) { if (log_asm) note("push %s", rn(r)); if (r & 8) b8(0x41); b8((uint8_t)(0x50 + (r & 7))); }
	void pop_r(uint8_t r) { if (log_asm) note("pop %s", rn(r)); if (r & 8) b8(0x41); b8((uint8_t)(0x58 + (r & 7))); }
	void call_r(uint8_t r) { if (log_asm) note("call %s", rn(r)); if (r & 8) b8(0x41); b8(0xFF); b8(modrm(3, 2, r)); }
	void ret() { if (log_asm) note("ret"); b8(0xC3); }

	size_t jcc(uint8_t cc) {
		b8(0x0F);
		b8((uint8_t)(0x80 | cc));
		const size_t at = code.size();
		b32(0);
		if (log_asm) note_target("j%s", at, cc_name(cc));
		return at;
	}
	size_t jmp32() {
		b8(0xE9);
		const size_t at = code.size();
		b32(0);
		if (log_asm) note_target("jmp", at);
		return at;
	}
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
	asm_listing = String();
	ext_buf = nullptr;
}

void SWCircuitJit::_fail(const String &m) {
	errors.push_back(std::string(m.utf8().get_data()));
}

// param[18]=1 是「下一次进 f 先跑一遍全量门」的标志（锥剪枝专用）：
// 重置/整体灌状态后，槽值与 Q 之间不再有「逐相位推进」的对应关系，锥的判据不可信。
void SWCircuitJit::_mark_need_full() {
	if (!ready || _region == nullptr || rp_param_ofs <= 0) return;
	((uint8_t *)_region + rp_param_ofs)[18] = 1;
}

void SWCircuitJit::_flush_errors() {
	current_errors = "";
	for (auto &s : errors) {
		// errors 里存的是 _fail() 取出的 UTF-8 字节；String(const char*) 按 Latin-1 解，
		// 必须走 String::utf8，否则中文错误信息在面板里是乱码。
		current_errors += String::utf8(s.c_str());
		current_errors += "\n";
	}
}

int32_t SWCircuitJit::_state_size() const {
	// 尾部：lclk_bytes（每寄存器 1 字节 last_clk）+ qhist_bytes（Q 槽的双缓冲历史）
	// + seen_bytes（锥剪枝的「门上次看到的 Q」）。
	return final_slot_count + slot_count + (int32_t)out_slots.size() + state_count +
			lclk_bytes + qhist_bytes + seen_bytes;
}

int32_t SWCircuitJit::st_out_ofs() const { return final_slot_count + slot_count; }

int32_t SWCircuitJit::st_prev_ofs() const { return final_slot_count; }

void SWCircuitJit::_set_buf_base(int32_t base) {
	buf_off = base;
	rp_inp_ofs = base + _state_size();
	// ⚠ inp 区放**两份**输入：f 在 param[12]=1（高相位）时从 inp[idata] 起读，
	//   低相位从 inp[0] 起读。两份内容相同，但第二份必须真实存在——只留 idata+1 字节时
	//   高相位读到的是紧邻的 out 区（上一相位的输出被当成输入），电路有输入就全错。
	rp_out_ofs = rp_inp_ofs + (int32_t)in_slots.size() * 2 + 1;
	rp_param_ofs = rp_out_ofs + (int32_t)out_slots.size() + 8;
}

uint8_t *SWCircuitJit::_runtime_buf() const {
	if (ext_buf) return ext_buf + (size_t)buf_off;
	return (uint8_t *)_region + (size_t)buf_off;
}


void SWCircuitJit::_bind_methods() {
	ClassDB::bind_method(D_METHOD("compile", "tables"), &SWCircuitJit::compile);
	ClassDB::bind_method(D_METHOD("is_ready"), &SWCircuitJit::is_ready);
	ClassDB::bind_method(D_METHOD("get_code_size"), &SWCircuitJit::get_code_size);
	ClassDB::bind_method(D_METHOD("run", "cycles", "inputs"), &SWCircuitJit::run, DEFVAL(PackedByteArray()));
	ClassDB::bind_method(D_METHOD("run_phases", "phases", "inputs"), &SWCircuitJit::run_phases, DEFVAL(PackedByteArray()));
	ClassDB::bind_method(D_METHOD("get_state"), &SWCircuitJit::get_state);
	ClassDB::bind_method(D_METHOD("get_state_size"), &SWCircuitJit::get_state_size);
	ClassDB::bind_method(D_METHOD("set_state", "state"), &SWCircuitJit::set_state);
	ClassDB::bind_method(D_METHOD("reset_state"), &SWCircuitJit::reset_state);
	ClassDB::bind_method(D_METHOD("get_outputs"), &SWCircuitJit::get_outputs);
	ClassDB::bind_method(D_METHOD("get_output_count"), &SWCircuitJit::get_output_count);
	ClassDB::bind_method(D_METHOD("get_input_count"), &SWCircuitJit::get_input_count);
	ClassDB::bind_method(D_METHOD("get_state_layout"), &SWCircuitJit::get_state_layout);
	ClassDB::bind_method(D_METHOD("get_reg_slots"), &SWCircuitJit::get_reg_slots);
	ClassDB::bind_method(D_METHOD("copy_state_from", "other"), &SWCircuitJit::copy_state_from);
	ClassDB::bind_method(D_METHOD("dump_code_bytes"), &SWCircuitJit::dump_code_bytes);
	ClassDB::bind_method(D_METHOD("set_asm_enabled", "enable"), &SWCircuitJit::set_asm_enabled);
	ClassDB::bind_method(D_METHOD("get_asm_listing"), &SWCircuitJit::get_asm_listing);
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
	e = _build_cones();
	if (e != OK) { _flush_errors(); return e; }
	e = _emit_program();
	if (e != OK) { _flush_errors(); return e; }
	// 首拍必须全量：VirtualAlloc 的槽全 0，而门的真值不一定为 0（NOT 类）。
	// 同时也盖住了 alloca_region 整块拷走时 param[18] 被清掉的路径。
	_mark_need_full();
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
	qhist_bytes = 2 * reg_count;
	lclk_bytes = reg_count;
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
		// ex_op 借存寄存器序号：PI_REG 要拿它索引 qhist 副本（见 PI_REG 发射处）
		p.ex_op = i;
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
// 变化锥剪枝（线性版）
// ============================================================================
// 目标：每相位只算「真会变」的门。mcu1124 实测：JIT 556 门里 161 门依赖输入（每相位必跑），
// 剩下 395 门全靠寄存器 Q——而一相位平均不到 1 个寄存器翻。
//
// 实现：**每个门只发射一次**（不像早先的「锥副本」方案那样把门复制到多个锥里），
// 门块前插 `test [param+20], qmask; jz skip`。早先的锥副本方案代码量 3.25x（50.7KB vs 15.6KB），
// i-cache 反而把收益吃光（实测比全量慢 23%）；线性版代码量 ~1.35x，顺序访问。
//
// ⚠ 声明的三个前提，不满足就退回全量路径（宁慢不错）：
//   1) reg_count ≤ 32：脏掩码就放在 param 的一个 32 位字里；
//   2) cntr_count == 0：计数器相位内自增，不受掩码控制；
//   3) clk_slots 为空：PI_CLOCK 直接写槽、不经输入，也不受掩码控制。
// 生产电路（mcu/led 这类）恰好都满足：clk 是普通输入槽，经门传播到 REG.CLK。
Error SWCircuitJit::_build_cones() {
	cone_ok = false;
	seen_bytes = 0;
	for (Prim &p : prims) p.cond = 0;
	if (reg_count <= 0 || reg_count > 32 || cntr_count != 0 || !clk_slots.empty()) return OK;

	// 按程序序传播依赖。prims 里 PI_GATE 的顺序就是依赖序（_normalize / _build_prims 已验过）。
	// ⚠ 数组必须按 final_slot_count 开：_build_prims 会把 N 源 AND（n≥3）折成二源链，
	//   中间结果写进 slot_count 之后的临时槽。只覆盖 slot_count 会让这些临时槽的
	//   qmask/depin 恒为 0——下游门按它传播就丢了寄存器位/输入依赖，锥会漏算（回归实测 6/46 电路分叉）。
	const int32_t dep_n = final_slot_count;
	std::vector<uint32_t> qmask((size_t)dep_n, 0);
	std::vector<uint8_t> depin((size_t)dep_n, 0);
	for (int32_t i = 0; i < reg_count; i++) {
		if (slot_ok(reg_q[i], dep_n)) qmask[(size_t)reg_q[i]] |= (uint32_t)1 << i;
	}
	for (int32_t s : in_slots) {
		if (slot_ok(s, dep_n)) depin[(size_t)s] = 1;
	}

	int32_t gate_n = 0;
	// 每个槽被多少个门写（饱和到 2）。多驱动槽的「后写者胜」要求**所有**写者每相位都执行：
	// 跳过任意一个，另一个写者的值就会留在槽里（CPU 里它本应被后写者覆盖）——
	// led.swcir 第 24 拍（输入抖动那一拍）曾因此分叉 4 个槽。
	std::vector<uint8_t> writers((size_t)dep_n, 0);
	for (const Prim &p : prims) {
		if (p.kind != PI_GATE) continue;
		gate_n++;
		const int32_t dst = p.slots[0];
		if (slot_ok(dst, dep_n) && writers[(size_t)dst] < 2) writers[(size_t)dst]++;
		if (!slot_ok(dst, dep_n)) continue;
		uint32_t qm = 0;
		uint8_t di = 0;
		for (size_t k = 1; k < p.slots.size(); k++) {
			const int32_t s = p.slots[k];
			if (!slot_ok(s, dep_n)) continue;
			qm |= qmask[(size_t)s];
			di |= depin[(size_t)s];
		}
		// 用 |= 而不是 =：槽如果本身是输入槽（初始 depin=1）或寄存器 Q（初始 qmask 有位），
		// 被门重写后仍要保留那层依赖——宁可保守多跑，不能把它归零后误跳。
		qmask[(size_t)dst] |= qm;
		depin[(size_t)dst] |= di;
	}
	if (gate_n <= 0) return OK;

	// 依赖输入或常量的门必须每相位跑（输入可能变）；多驱动槽的写者同理。
	int32_t pruned = 0;
	for (Prim &p : prims) {
		if (p.kind != PI_GATE) continue;
		const int32_t dst = p.slots[0];
		const uint32_t qm = slot_ok(dst, dep_n) ? qmask[(size_t)dst] : 0;
		const uint8_t di = slot_ok(dst, dep_n) ? depin[(size_t)dst] : 1;
		if (di != 0 || qm == 0) continue;
		if (slot_ok(dst, dep_n) && writers[(size_t)dst] >= 2) continue;
		p.cond = qm;
		pruned++;
	}
	// 收益阈值：可剪枝门太少（<20%）时，每个门两条条件指令的额外开销不划算。
	// （实测 mcu1124：395/556 = 71%；led：871/971 = 90%。）
	if (pruned <= 0 || pruned * 5 < gate_n) return OK;

	cone_ok = true;
	seen_bytes = reg_count;
	// chunk 大小可用环境变量覆盖（A/B 调参用）
	cone_chunk = 8;
	if (const char *e = getenv("SW_CONE_CHUNK")) {
		const int32_t v = atoi(e);
		if (v > 0) cone_chunk = v;
	}
	return OK;
}

// ============================================================================
// 代码生成
// ============================================================================
Error SWCircuitJit::_emit_program() {
	X64Gen g;
	// 汇编清单只在面板要求时生成（set_asm_enabled）；生产路径保持零开销。
	g.log_asm = want_asm;

	const int32_t st_prev = final_slot_count;
	const int32_t st_out = final_slot_count + slot_count;
	const int32_t st_stat = st_out + (int32_t)out_slots.size();
	// Q 槽的双缓冲副本 + last_clk 区都排在 state 区之后（= _state_size() 的尾部）
	const int32_t st_lclk = st_stat + state_count;
	const int32_t st_qhist = st_lclk + lclk_bytes;
	// seen：每寄存器 1 字节「门上次看到的 Q」，锥剪枝的脏判据。只在 cone_ok 时才有长度。
	const int32_t st_seen = st_qhist + qhist_bytes;
	const int32_t buf_bytes = st_seen + seen_bytes;
	// 是否存在需要时钟状态的东西（寄存器 / 计数器 / 显式 CLOCK）
	const bool need_state = (reg_count > 0) || (cntr_count > 0) || !clk_slots.empty();
	const int32_t idata = (int32_t)in_slots.size();
	const int32_t odata = (int32_t)out_slots.size();
	// ⚠ 代码生成里判定「源槽是否合法」必须用 final_slot_count，不能用 slot_count：
	//   N 源 AND（n≥3）会被 _normalize 折叠成一串二源 AND，中间结果写进 slot_count 之后的
	//   临时槽（tmp 槽号 ≥ slot_count）。用 slot_count 当上限会把合法的临时槽当成
	//   「越界源 = 0」，4 源 AND 于是恒为 0——模型对不上就撞在这里。
	const int32_t slot_limit = final_slot_count;
	// 临时调试槽占位（收尾删除）：真实偏移在尾部按 d_param 重算
	// 调试（收尾删）：镜像内部偏移，供 ExecTest 跳板
	// ---- f：叶子函数 (rcx=sret, rdx=inp, r8=out, r9=param) ----
	fn_body = g.pos();
	g.label("f");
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
			// FINP = R_DX + (param[12] ? idata : 0)。
			// ⚠ 不能借 r10/r11/r12/r13/r14 当临时（需要状态时它们分别是 FPREV/FOUT/FSTAT/FCLK/FPARAM），
			//   也不能借 r9 自己——r9b 是 rcx 的低字节（!!），r9d 只被 mov r32 清零，字节写会留下高位垃圾。
			//   这里整段用 r15（恰好 S0 新增的备份槽）：
			//     al = [r14+12]; test al,al; setne r15b; movzx r15d,r15b; neg r15d; and r15d,idata; lea r9,[rdx+r15]
			// ⚠ 以前是 `and r15d, idata`：只有 idata=1（或低位为1的掩码）才碰巧对，
			//   idata=29 时 1&29=1，高相位从 inp[1] 起读（而不是 inp[29]）——
			//   输入一多就整个相位错位。必须先把 0/1 用 neg 摊成 0/-1 再 and。
			g.ld8_mem(FVAL, MemOp{FPARAM, 12});
			g.test_rr(FVAL, FVAL);
			g.setcc(0x95, R_15);    // setne r15b
			g.movzx_low(R_15, R_15); // movzx r15d, r15b
			g.neg_r(R_15);           // 0 -> 0，1 -> 0xFFFFFFFF
			g.and_imm32(R_15, idata);
			// lea r9,[rdx+r15*1]（4B 8D 14 79）。以前是 mov r9,rdx; add r9,r15——
			// add r/m,r 的 ModRM.mod=3 把 r9d 当成 r8-r15 之一解析，r9 = garbage + offset。
			// ⚠ ModRM 的 reg 字段是**目标** dx、r/m 字段是 base r9；sib_modrm(op, reg, base, index)
			//   的寄存器顺序是 (reg, base)，以前按 (dst, base) 传，编出来是 lea rcx,[r9+r15]，
			//   r9 永远不带输入偏移，于是两个相位都从 inp[0] 读、第二相位拿到 idata 以外的字节。
			// 目标必须是 FINP(r9)：lea r9,[rdx+r15]；只算到 rdx 不改 r9 等于没换游标。
			g.sib_modrm(0x8D, R_9, FVAL2, R_15); /*T*/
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
		if (qhist_bytes > 0) {
			// ---- 把「本相位缓冲上次锁存的 Q」灌回 Q 槽 ----
			// ⚠ 这是为了逐拍对齐 SWSignalEvalCPU / SWGateEval 的双缓冲语义，别当成冗余删掉：
			//   生产引擎的 slot 表是 cur/prev 每拍交换的，而寄存器锁存只写「当前」那块，
			//   所以 `_run_gates` 读到的 cur[q] 是**两拍前**那次锁存写进去的 Q（不是上一拍）。
			//   JIT 只有一块 slot 区，如果每相位都把新 Q 写回去，下一相位门读到的是「上一拍」的 Q，
			//   于是 Q 翻转后的下一拍下游会立即跟着翻，而生产会回退一拍到旧值——
			//   实测 led（12 寄存器/971 门）从第 3 个相位起就有 229 个 slot 分叉。
			//   两份历史按相位号选（ph = param[4]&1 = FCLK），与 main 的相位循环一一对应。
			//
			// ⚠ 重算趟从 gates_start 跳回，不会重复执行这里（否则 Q 会被灌回旧值）。
			g.mov_rr(R_15, FCLK);
			g.imul_rri(R_15, R_15, reg_count); // r15 = ph * reg_count
			// ⚠ 基址必须是 FG（buf 起点）：st_qhist 是相对 buf 的偏移。
			//   曾经写成 FSTAT + st_qhist —— FSTAT 已经加过 st_stat，
			//   实际写到 buf+st_stat+st_qhist（mcu 上是 buf+95，buf 只有 55 字节），
			//   既读不到历史 Q 又踩烂 inp/out/param。
			g.mov_rr(FVAL, FG);
			g.add_imm32(FVAL, st_qhist);
			g.add_rr(R_15, FVAL); // r15 = &qhist[ph * reg_count]
			// 锥路径额外算一份脏掩码：灌回的值与「门上次看到的 Q」不同 → 置位。
			// ⚠ 不能拿缓冲里的 Q 槽当「上次看到的值」：锁存会无条件改写它（哪怕 state 区真 Q 没翻），
			//   而门只有重算趟才看得到新值——拿槽值比会漏掉「没人重算、但槽被改了」的相位。
			if (cone_ok) g.st32_imm_mem(FPARAM, 20, 0);
			for (int32_t i = 0; i < reg_count; i++) {
				g.ld8_mem(FTMP, MemOp{R_15, i});
				g.st8_mem(FTMP, MemOp{FG, reg_q[i]});
				if (!cone_ok) continue;
				g.cmp8_mem_reg(FTMP, MemOp{FG, st_seen + i});
				const size_t same = g.jcc(0x84);
				g.st8_mem(FTMP, MemOp{FG, st_seen + i});
				g.bt_imm_mem32(5, FPARAM, 20, (uint8_t)i); // bts：脏掩码置位
				g.patch32(same, g.pos());
			}
		}

		// 一个 prim 的代码生成。按相位分组发射：INPUT/CLOCK 只跑一次；中间是
		// 「门 → 寄存器锁存 → Q 真的翻了就重跑门」的循环。这一步对齐
		// SWSignalEvalCPU 的 q_changed 重算语义：寄存器下游当拍就可见，
		// 不允许延迟到下一相位（方案硬约束：不许为提速牺牲语义）。
		auto emit_one = [&](const Prim &p) {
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
					// last_clk 读 state 区的独立字节（= CPU 的 rs[i*2+1]），不能读 prev[c]：
					// 重算趟会改写 clk 网，而 CPU 记的是锁存那一刻的原值。
					// ⚠ 基址必须是 FG：st_lclk 是相对 buf 的偏移，FSTAT 已加过 st_stat，
					//   叠成 FSTAT+st_lclk 会写到 buf+st_stat+st_lclk（越界到 inp/param）。
					g.ld8_mem(FVAL, MemOp{FG, st_lclk + p.ex_op});
					g.and_imm32(FVAL, 1);
					g.xor_imm8(FVAL, 1);
					g.ld8_mem(FTMP, MemOp{FG, c});
					g.and_imm32(FTMP, 1);
					g.and_rr(FVAL, FTMP);   // en
					g.st8_mem(FTMP, MemOp{FG, st_lclk + p.ex_op}); // last_clk = 本拍 clk（重算前）
					g.ld8_mem(FSCR, MemOp{FPREV, d});
					g.and_rr(FSCR, FVAL);    // d & en
					// ⚠ 旧 Q 必须读 state 区的「真 Q」，不能读 FG[q]：FG[q] 是本相位缓冲的
					//   历史副本（= 两拍前，见 f 序言的灌回），拿它当旧值会让寄存器状态整体滞后。
					g.ld8_mem(FVAL2, MemOp{FSTAT, p.st}); // 真 Q
					// 与 CPU 的 q_changed 逐字对齐的翻判据：(Q ^ D) & en。
					// en 恒为 0/1 → (Q&en)^(D&en)，FSCR 正好是 D&en，再异或一份 Q&en 即可。
					g.mov_rr(FTMP, FVAL2);
					g.and_rr(FTMP, FVAL);   // Q & en
					g.xor_rr(FTMP, FSCR);
					if (cone_ok) {
						g.test_rr(FTMP, FTMP);
						const size_t nb_flip = g.jcc(0x84);
						g.st8_imm_mem(FPARAM, 19, 1); // param[19] = 本相位有寄存器翻（= 要进重算趟）
						g.patch32(nb_flip, g.pos());
					} else {
						g.or8_mem(FTMP, MemOp{FPARAM, 16}); // 老路径的翻标志
					}
					g.mov_rr(FTMP, FVAL);
					g.xor_imm8(FTMP, 1);
					g.and_rr(FVAL2, FTMP);
					g.or_rr(FVAL2, FSCR);    // newQ = (Q & !en) | (D & en)
					if (cone_ok) {
						// 重算趟的脏集：门在第一趟读到的是 buf[q]（本相位 qhist 灌回的两拍前 Q），
						// 锁存把同一格改成 newQ。两者不同 → 读这个 Q 槽的门在重算趟看到新值 → 要重跑。
						g.cmp8_mem_reg(FVAL2, MemOp{FG, q});
						const size_t nb_q = g.jcc(0x84);
						g.bt_imm_mem32(5, FPARAM, 20, (uint8_t)p.ex_op); // bts：脏集置位
						g.patch32(nb_q, g.pos());
					}
					g.st8_mem(FVAL2, MemOp{FSTAT, p.st});   // 真 Q（跨相位/跨拍）
					g.st8_mem(FVAL2, MemOp{FG, q});          // 本相位缓冲的 Q（输出/readback 读）
					g.st8_mem(FVAL2, MemOp{R_15, p.ex_op});  // 本相位缓冲的历史副本（下下拍的门读）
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
						if (!slot_ok(s, slot_limit)) g.xor_rr(r, r);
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
								if (!slot_ok(s, slot_limit)) continue; // 越界源视为「无」，不改变结果
								g.alu8_mem(0x22, FVAL, MemOp{FG, s});
							}
						}
					} else if (ex == EX_OR) {
						ld(FVAL, 0);
						for (int32_t k = 1; k < n; k++) {
							const int32_t s = p.slots[1 + k];
							if (!slot_ok(s, slot_limit)) continue;
							g.alu8_mem(0x0A, FVAL, MemOp{FG, s});
						}
					} else if (ex == EX_XOR) {
						ld(FVAL, 0);
						for (int32_t k = 1; k < n; k++) {
							const int32_t s = p.slots[1 + k];
							if (!slot_ok(s, slot_limit)) continue;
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
		};

		for (const Prim &p : prims) {
			if (p.kind == PI_INPUT || p.kind == PI_CLOCK) emit_one(p);
		}
		// param[17] = 是否在重算趟（0 = 第一趟）。只能放在门块之前：
		// 重算时从 gates_start 跳回，不能再重跑 INPUT（游标会多推一格）与 CLOCK。
		if (reg_count > 0) g.st8_imm_mem(FPARAM, 17, 0);
		const size_t gates_start = g.pos();
		g.label("gates");
		size_t skip_latch = 0;
		// 寄存器：锁存一趟；若本趟真有 Q 翻了，就**只再算一遍门**（与
		// SWSignalEvalCPU.evaluate() 的 `if q_changed: _run_gates()` 逐字对齐：
		// 重算趟**不重新锁存**，也不参与计数器）。写成「循环到不脏」会多锁
		// 一次拍（时钟由组合产生的寄存器会多采一个值）——那是语义偏差。
		if (cone_ok) {
			// ---- 剪枝路径（线性版：每个门只发射一次，运行时按掩码跳过） ----
			// need_full（首拍 / 刚重置 / 整体灌状态）→ 掩码全 1，所有条件门跑一遍（= 全量）；
			// 之后掩码由「qhist 灌回的脏 / 锁存的翻转」维护，每相位开头已是干净值。
			g.cmp8_imm_mem(FPARAM, 18, 0);
			const size_t no_full = g.jcc(0x84); // je：掩码已在 param[20]
			g.st8_imm_mem(FPARAM, 18, 0);
			g.st32_imm_mem(FPARAM, 20, -1);
			g.patch32(no_full, g.pos());
			// 门块：把连续的可剪枝门打包成 chunk，一个 chunk 一条 test+jz。
			// ⚠ 逐门一条 test+jz 实测是**净亏**（门体已只有 ~1.9 周期/门，前端解码受限）：
			//   mcu1124 纯算 971k 拍/s vs 全量 1 339k。chunk 把这份开销摊薄到 1/N。
			// 剪枝条件：chunk 内所有门的 qmask 或起来 = 0 与掩码相交时才整体跳过（保守但安全）。
			{
				std::vector<const Prim *> run;
				auto flush_run = [&]() {
					if (run.empty()) return;
					uint32_t m = 0;
					for (const Prim *q : run) m |= q->cond;
					g.test_imm32_mem(FPARAM, 20, (int32_t)m);
					const size_t skip = g.jcc(0x84); // jz：chunk 内依赖的寄存器都没变
					for (const Prim *q : run) emit_one(*q);
					g.patch32(skip, g.pos());
					run.clear();
				};
				for (const Prim &p : prims) {
					if (p.kind != PI_GATE) continue;
					if (p.cond == 0) { // 依赖输入/常量/多驱动：每相位必跑，且会把 chunk 截断
						flush_run();
						emit_one(p);
						continue;
					}
					run.push_back(&p);
					if ((int32_t)run.size() >= cone_chunk) flush_run();
				}
				flush_run();
			}
			g.cmp8_imm_mem(FPARAM, 17, 0);
			skip_latch = g.jcc(0x85); // jne 输出块（重算趟跳过锁存）
			g.st32_imm_mem(FPARAM, 20, 0);
			g.st8_imm_mem(FPARAM, 19, 0); // param[19] = 本相位有没有寄存器翻
			for (const Prim &p : prims) {
				if (p.kind == PI_REG) emit_one(p);
			}
			// 进不进重算趟只看 param[19]（= CPU 的 q_changed）；掩码只是重算趟的脏集。
			g.cmp8_imm_mem(FPARAM, 19, 0);
			const size_t no_flip = g.jcc(0x84); // je 输出块（没人翻，不用重算）
			// seen 跟上：重算趟的门看到的是真 Q（锁存刚写进 buf 的 q 槽），不是 qhist。
			// 掩码里没有的寄存器 newQ == qhist，写一遍是空操作；漏写会让下一相位开头
			// 的 flush 误以为「门已见过真 Q」而跳门。
			for (int32_t i = 0; i < reg_count; i++) {
				g.ld8_mem(FVAL2, MemOp{FG, reg_q[i]});
				g.st8_mem(FVAL2, MemOp{FG, st_seen + i});
			}
			g.st8_imm_mem(FPARAM, 17, 1);
			const size_t again = g.jmp32();
			g.patch32(again, gates_start);
			g.patch32(no_flip, g.pos());
		} else if (reg_count > 0) {
			for (const Prim &p : prims) {
				if (p.kind == PI_GATE) emit_one(p);
			}
			g.cmp8_imm_mem(FPARAM, 17, 0);
			skip_latch = g.jcc(0x85); // jne 输出块（重算趟跳过锁存）
			g.st8_imm_mem(FPARAM, 16, 0); // param[16] = 本拍寄存器 Q 有没有翻
			for (const Prim &p : prims) {
				if (p.kind == PI_REG) emit_one(p);
			}
			g.st8_imm_mem(FPARAM, 17, 1);
			g.cmp8_imm_mem(FPARAM, 16, 0);
			const size_t again = g.jcc(0x85); // jne gates_start
			g.patch32(again, gates_start);
		} else {
			for (const Prim &p : prims) {
				if (p.kind == PI_GATE) emit_one(p);
			}
			if (cntr_count > 0) {
				for (const Prim &p : prims) {
					if (p.kind == PI_COUNTER) emit_one(p);
				}
			}
		}
		const size_t out_start = g.pos();
		g.label("out");
		if (skip_latch != 0) g.patch32(skip_latch, out_start);
		for (const Prim &p : prims) {
			if (p.kind == PI_OUTPUT) emit_one(p);
		}
		g.xor_rr(R_AX, R_AX);
		// ⚠ 弹出顺序必须是压栈的严格逆序：压 r12,r15,r13,r14,rdi → 弹 rdi,r14,r13,r15,r12。
		//   以前弹成 rdi,r15,r14,r13,r12，r13/r14/r15 三者互换，等于把 callee-saved
		//   寄存器全都“还原”成错值：调用方（main / C++ 侧 run()）返回后拿到垃圾指针，
		//   下一次解引用就 SIGSEGV（纯组合电路 run() 一调必崩就撞在这上面）。
		g.pop_r(R_DI);
		g.pop_r(R_14);
		g.pop_r(R_13);
		g.pop_r(R_15);
		g.pop_r(R_12);
		g.ret();
	}

	// ---- main：先把 callee-saved 备份进本帧，再让 rsp 16 对齐 ----
	//   rbp=sret rbx=cycles rdi=inp rsi=out
	//   [rsp+0x00..0x1F] 影子空间  [rsp+0x28..0x50) 备份
	fn_raise = g.pos();
	g.label("main");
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
		// 6 个 push 后 rsp≡8(mod16)（入口 rsp≡8，48 字节不改变奇偶）；再 sub 0x78 才归到
		// 0(mod16)，使 call f 满足 MS x64「调用点 rsp 16 字节对齐」。帧 0x78 = 影子 0x20
		// + 备份 0x30..0x60，尾部留白。
		g.sub_imm32(R_SP, 0x78);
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

		if (need_state) {
			// ⚠ 这里**不能**在每次进入 main 时清 prev / state：
			//   * run(chunk) 会被反复调用（子线程每 chunk 一次），清 prev 会让每个 chunk
			//     开头多出一个假上升沿（clk 由逻辑驱动、且上拍结束时停在 1 的电路会翻倍计数）；
			//   * state 区是寄存器/计数器 Q 的镜像，清了会让分片直接把 Q 抹成 0。
			//   清零交给 VirtualAlloc（零填充）与 reset_state() 负责。
		}

		const size_t loop_pos = g.pos();
		g.label("loop");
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
		g.add_imm32(R_SP, 0x78);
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
	// ⚠ d_inp 必须**恰好等于** buf_bytes（= _state_size()）：_set_buf_base() 用的是
	//   base + _state_size()，以前这里又对 d_inp 做了 8 字节对齐，于是两套偏移差几个字节：
	//   run() 的 out 指针算 buf+st_out_ofs()，而 runner 的 region_out() 算 rp_out_ofs，
	//   子线程把输出写到了 buf 之外，freeze_state() 读回来的 out 区永远是 0。
	const int32_t d_inp = buf_bytes;
	const int32_t d_out = d_inp + idata * 2 + 1;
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
	if (g.log_asm) {
		// 头部摘要给面板状态行用：第一行是「; 代码 N 字节 · ...」，listing() 会原样带上
		char head[512];
		snprintf(head, sizeof(head),
				"; SWCircuitJit x64 机器码（MS ABI）\n"
				"; 代码 %d 字节 · 门 %d · 槽 %d · 寄存器 %d · 输入 %d · 输出 %d · 指令 %d 条\n"
				"; f(sret=rcx, inp=rdx, out=r8, param=r9) = 一个相位；main = 按拍循环调 f",
				(int)g.code.size(), gate_count, slot_count, reg_count, idata, odata, (int)g.asm_log.size());
		// String(const char*) 按 Latin-1 解，头部有中文，必须显式按 UTF-8 构造。
		asm_listing = String::utf8(g.listing(std::string(head)).c_str());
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
	// ⚠ odata==0（无输出端口的电路，存档里常见于中间电路）不再当编译错误：
	//   out 区永远留 odata+8 字节，odata=0 时仍有 8 字节容余，与有输出时同一套模式。
	//   能编译才能参与逐拍对拍，S1 的覆盖范围才盖得住这些电路。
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
// 把 p_inputs 写进 inp 区（低/高两个相位各读一份）。
//
// 长度约定：
//   * size == n_in        两份写同样的值（旧行为，兼容既有调用）；
//   * size >= n_in * 2    前 n_in 个给低相位、后 n_in 个给高相位。
// 为什么需要双份不同：生产电路里 clk 是**普通源**（prog.input_slots 之一），
// 经门传播到 net，不存在 JIT 的 PI_CLOCK 那种「CLOCK 直接写槽」的位置——
// 两个相位的差异只有 clk 一位，必须靠两份输入表达。
static void _fill_inputs(uint8_t *p_inp, int32_t p_n_in, const PackedByteArray &p_inputs) {
	const int32_t pn = (int32_t)p_inputs.size();
	const bool dual = (pn >= p_n_in * 2);
	for (int32_t i = 0; i < p_n_in; i++) {
		const uint8_t lo = (i < pn) ? (uint8_t)(p_inputs[i] & 1) : (uint8_t)0;
		p_inp[i] = lo;
		p_inp[p_n_in + i] = dual ? (uint8_t)(p_inputs[p_n_in + i] & 1) : lo;
	}
}

int32_t SWCircuitJit::run(int32_t p_cycles, const PackedByteArray &p_inputs) {
#ifdef _WIN32
	if (!ready || p_cycles <= 0) return 0;
	const int32_t n = p_cycles > MAX_CYCLES ? MAX_CYCLES : p_cycles;
	// 整拍入口 = main（fn_raise）：一次调用内部跑完 n 拍的「低相位→快照→高相位→快照」，
	// 不再把循环展开到 C++ 侧（那样每拍要两次调用 + 一次 memcpy，比 doc §2.1 实测慢一倍）。
	// ⚠ 不在这里清 prev / state：分片（子线程每 chunk 一次 run）必须与逐拍等价，
	//   清 prev 会在 chunk 边界凭空造出上升沿。
	// ⚠ inp/out/param/状态都在「代码之后」的同一段偏移里：代码与数据必须出自同一块基址。
	_fill_inputs((uint8_t *)_region + rp_inp_ofs, (int32_t)in_slots.size(), p_inputs);
	uint8_t *param = (uint8_t *)_region + rp_param_ofs;
	{
		const uint32_t v = (uint32_t)n;
		param[8] = (uint8_t)(v & 0xFF);
		param[9] = (uint8_t)((v >> 8) & 0xFF);
		param[10] = (uint8_t)((v >> 16) & 0xFF);
		param[11] = (uint8_t)((v >> 24) & 0xFF);
	}
	uint8_t *buf = _runtime_buf();
	uint8_t *out = buf + st_out_ofs();
	FnTy fn = (FnTy)((uint8_t *)_region + fn_raise);
	if (getenv("SW_SEH")) {
		// 调试期开关：开了才用 SEH 包住 JIT 执行，能打印硬件异常位置而不是直接崩进程。
		// 关着时走裸调用（每拍少一层 __try，且免得异常被静默吞掉）。
		const int ec = _seh_call(fn, buf, (uint8_t *)_region + rp_inp_ofs, out, param, (uint8_t *)_region, (int32_t)fn_raise);
		if (ec != 0) {
			char t[192];
			snprintf(t, sizeof(t), "JIT 执行异常 code=%08X rip_off=%lld fault=%p（image=%d inp=%d par=%d st=%d）",
					(unsigned)g_seh_code, (long long)g_seh_rip_off, g_seh_fault,
					(int)image_code_cached, rp_inp_ofs, rp_param_ofs, _state_size());
			// ⚠ 不走 UtilityFunctions::print：JIT 踩坏引擎内存时 print 会二次崩，看不到结果
			fprintf(stderr, "%s\n", t);
			fflush(stderr);
		}
	} else {
		fn(buf, (uint8_t *)_region + rp_inp_ofs, out, param);
	}
	// run() 走整拍边界；与 run_phases 混用时相位游标归零（混用本就不构成完整语义）
	phase_cursor_ = 0;
	return n;
#else
	(void)p_cycles; (void)p_inputs;
	return 0;
#endif
}

// 半拍推进：逐相位调 f，并像 main 一样在每个相位结束时把 prev_slots 快照进 prev 区。
// ⚠ 必须快照：REG/COUNT 的沿判据是 !prev[clk] & cur[clk]，不快照就变成「每个相位都是沿」。
// ⚠ 相位游标跨调用保留：run_phases(1)+run_phases(1) 必须等价于 run_phases(2)。
int32_t SWCircuitJit::run_phases(int32_t p_phases, const PackedByteArray &p_inputs) {
#ifdef _WIN32
	if (!ready || p_phases <= 0) return 0;
	const int32_t n = p_phases > MAX_PHASES ? MAX_PHASES : p_phases;
	uint8_t *base = (uint8_t *)_region;
	uint8_t *inp = base + rp_inp_ofs;
	_fill_inputs(inp, (int32_t)in_slots.size(), p_inputs);
	uint8_t *param = base + rp_param_ofs;
	uint8_t *buf = _runtime_buf();
	// 输出端口写进 buf 的 out 区（buf + final_slot + slot），get_state() 才看得到
	uint8_t *out = buf + st_out_ofs();
	uint8_t *prev = buf + st_prev_ofs();
	FnTy fn = (FnTy)((uint8_t *)_region + fn_body);
	for (int32_t i = 0; i < n; i++) {
		const uint8_t ph = (uint8_t)(phase_cursor_ & 1);
		param[4] = ph;
		param[12] = ph;
		fn(buf, inp, out, param);
		for (size_t k = 0; k < prev_slots.size(); k++) {
			const int32_t s = prev_slots[k];
			prev[s] = buf[s];
		}
		phase_cursor_ ^= 1;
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
PackedInt32Array SWCircuitJit::get_state_layout() const {
	PackedInt32Array out;
	out.resize(5);
	out.set(0, final_slot_count);
	out.set(1, slot_count);
	out.set(2, st_out_ofs());
	// lclk 紧跟 state 区：st_lclk = out 区末 + state_count（与 _emit_program 的 st_lclk 一致）
	out.set(3, st_out_ofs() + (int32_t)out_slots.size() + state_count);
	out.set(4, reg_count);
	return out;
}

PackedInt32Array SWCircuitJit::get_reg_slots() const {
	PackedInt32Array out;
	out.resize(reg_count * 2);
	for (int32_t i = 0; i < reg_count; i++) {
		out.set(i * 2, reg_q[i]);
		out.set(i * 2 + 1, reg_c[i]);
	}
	return out;
}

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
	phase_cursor_ = 0;
	_mark_need_full();
}

void SWCircuitJit::set_state(const PackedByteArray &p_state) {
	if (!ready) return;
	const int32_t sz = _state_size();
	const int32_t n = p_state.size() < sz ? p_state.size() : sz;
	uint8_t *buf = _runtime_buf();
	memset(buf, 0, (size_t)sz);
	if (n > 0) memcpy(buf, p_state.ptr(), (size_t)n);
	phase_cursor_ = 0;
	_mark_need_full();
}

bool SWCircuitJit::copy_state_from(const Ref<SWCircuitJit> &p_other) {
	if (!p_other.is_valid() || !ready || !p_other->ready) return false;
	if (p_other->final_slot_count != final_slot_count || p_other->slot_count != slot_count ||
			p_other->state_kind != state_kind) {
		return false;
	}
	memcpy(_runtime_buf(), p_other->_runtime_buf(), (size_t)_state_size());
	_mark_need_full();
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
// 返回值 = **整拍入口 main**（已带上新基址），0 表示失败。
// ⚠ 返回 main 而不是叶子函数 f：调用方一次调用就能跑完任意拍数（拍数写在 param[8]），
//   每拍只需一次 call；逐半拍调 f 会把循环展开到 C++ 侧，性能差一倍且容易丢相位语义。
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
	return (int64_t)(uintptr_t)((uint8_t *)p + fn_raise);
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

// 释放 alloca_region() 搬出来的整块镜像（传入的是它返回的 main 入口指针；0 忽略）
void SWCircuitJit::free_region(int64_t p_fn) const {
#ifdef _WIN32
	if (p_fn == 0) return;
	uint8_t *base = (uint8_t *)(uintptr_t)p_fn - fn_raise;
	VirtualFree(base, 0, MEM_RELEASE);
#else
	(void)p_fn;
#endif
}

// 镜像内各区的裸地址（全 0 时返回 0）
int64_t SWCircuitJit::region_data(int64_t p_fn) const {
	if (p_fn == 0) return 0;
	return (int64_t)((uint8_t *)(uintptr_t)p_fn - fn_raise + buf_off);
}
int64_t SWCircuitJit::region_inp(int64_t p_fn) const {
	if (p_fn == 0) return 0;
	return (int64_t)((uint8_t *)(uintptr_t)p_fn - fn_raise + rp_inp_ofs);
}
int64_t SWCircuitJit::region_out(int64_t p_fn) const {
	if (p_fn == 0) return 0;
	// ⚠ 输出区就在 buf 内部（buf + st_out_ofs()），不是 buf 之后另一块：
	//   run()/run_phases() 都按这个位置写，get_outputs()/get_state() 也按它读。
	return (int64_t)((uint8_t *)(uintptr_t)p_fn - fn_raise + buf_off + st_out_ofs());
}
int64_t SWCircuitJit::region_param(int64_t p_fn) const {
	if (p_fn == 0) return 0;
	return (int64_t)((uint8_t *)(uintptr_t)p_fn - fn_raise + rp_param_ofs);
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
	s += vformat("code=%d B  slot=%d  final_slot=%d  gates=%d  regs=%d  counters=%d  clock=%s  状态=%d\n",
			(int32_t)code.size(), slot_count, final_slot_count, gate_count, reg_count, cntr_count,
			has_clock ? "yes" : "no", state_count);
	const int32_t st_out = final_slot_count + slot_count;
	const int32_t st_stat = st_out + (int32_t)out_slots.size();
	const int32_t st_lclk = st_stat + state_count;
	const int32_t st_qhist = st_lclk + lclk_bytes;
	s += vformat("缓冲：[slot 0..%d) [prev %d..%d) [out %d..%d) [state %d..%d) [lclk %d..%d) [qhist %d..%d)  共 %d 字节\n",
			final_slot_count, final_slot_count, st_out, st_out, st_stat, st_stat, st_lclk,
			st_lclk, st_qhist, st_qhist, st_qhist + qhist_bytes, _state_size());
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
