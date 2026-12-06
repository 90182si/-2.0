#include "sw_bit_batch_eval.h"

#include <godot_cpp/core/class_db.hpp>

#ifdef _WIN32
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>

#include <intrin.h>
#endif

#include <cstring>
#include <utility>

using namespace godot;

void SWBitBatchEval::_bind_methods() {
	ClassDB::bind_method(D_METHOD("upload", "tables"), &SWBitBatchEval::upload);
	ClassDB::bind_method(D_METHOD("upload_regs", "regs"), &SWBitBatchEval::upload_regs);
	ClassDB::bind_method(D_METHOD("tick_planes", "planes", "words", "slot_count", "steady"), &SWBitBatchEval::tick_planes);
	ClassDB::bind_method(D_METHOD("tick_beat", "planes", "words", "slot_count", "steady", "clk_slot"), &SWBitBatchEval::tick_beat);
	ClassDB::bind_method(D_METHOD("eval", "buf", "words", "active"), &SWBitBatchEval::eval);
	ClassDB::bind_method(D_METHOD("is_ready"), &SWBitBatchEval::is_ready);
	ClassDB::bind_method(D_METHOD("get_expr_count"), &SWBitBatchEval::get_expr_count);
	ClassDB::bind_method(D_METHOD("set_jit_enabled", "on"), &SWBitBatchEval::set_jit_enabled);
	ClassDB::bind_method(D_METHOD("is_jit_enabled"), &SWBitBatchEval::is_jit_enabled);
	ClassDB::bind_method(D_METHOD("get_jit_code_bytes"), &SWBitBatchEval::get_jit_code_bytes);
}

SWBitBatchEval::SWBitBatchEval() {}
SWBitBatchEval::~SWBitBatchEval() {}

namespace {

// ============================================================================
// 位切片 x64 编码器（只覆盖本 JIT 需要的指令子集）
//
// 生成的是一段**叶子函数**：void fn(int64_t *buf)
//   * Microsoft x64 ABI：buf 在 rcx；
//   * 全程只用 rax，不碰 callee-saved，不开栈帧，不调子函数；
//   * 每条指令都是「读一/两字 → 位运算 → 写回一字」，没有分支。
// 平面语义：buf[slot*words + word] 的第 b 位 = 第 b 台（与 eval_pass 完全一致）。
// ============================================================================
class SliceX64 {
public:
	std::vector<uint8_t> code;
	bool avx2 = false;
	bool avx_used = false;

	void b8(uint8_t v) { code.push_back(v); }
	void b32(int32_t v) {
		for (int i = 0; i < 4; ++i) code.push_back((uint8_t)((uint32_t)v >> (8 * i)));
	}
	// [rcx + disp] 的 ModRM(+disp)：reg 字段固定 0（rax 或扩展码 0）。
	// disp8 / disp32 自适应：槽号大多在 ±128 字内，disp8 每条约省 3 字节，
	// 直接减少 I-cache 占用（段表几百上千门时这是主要成本）。
	void _mem(int32_t disp) {
		if (disp >= -128 && disp <= 127) {
			b8(0x41); // mod=01, reg=000, rm=001(rcx)
			b8((uint8_t)(disp & 0xFF));
		} else {
			b8(0x81); // mod=10, reg=000, rm=001(rcx)
			b32(disp);
		}
	}
	void load_rax(int32_t disp) { b8(0x48); b8(0x8B); _mem(disp); }        // mov rax, [rcx+disp]
	void store_rax(int32_t disp) { b8(0x48); b8(0x89); _mem(disp); }       // mov [rcx+disp], rax
	void and_rax(int32_t disp) { b8(0x48); b8(0x23); _mem(disp); }         // and rax, [rcx+disp]
	void not_rax() { b8(0x48); b8(0xF7); b8(0xD0); }                       // not rax
	void store_imm(int32_t disp, int32_t imm) {                            // mov qword [rcx+disp], imm32
		b8(0x48); b8(0xC7); _mem(disp); b32(imm);
	}
	// ---- AVX2（VEX-256）：ymm0 = 数据，ymm1 = 全 1（NOT 用）----
	// ymm0/ymm1 都是 caller-saved，不碰 callee-saved，与标量路径同一 ABI。
	void vmovdqu_ld(int32_t disp) { b8(0xC5); b8(0xFE); b8(0x6F); _mem(disp); } // vmovdqu ymm0, [rcx+d]
	void vmovdqu_st(int32_t disp) { b8(0xC5); b8(0xFE); b8(0x7F); _mem(disp); } // vmovdqu [rcx+d], ymm0
	void vpand(int32_t disp) { b8(0xC5); b8(0xFD); b8(0xDB); _mem(disp); }      // vpand ymm0, ymm0, [rcx+d]
	void vpxor_y0_y1() { b8(0xC5); b8(0xFD); b8(0xEF); b8(0xC1); }              // vpxor ymm0, ymm0, ymm1
	void vzeroupper() { b8(0xC5); b8(0xF8); b8(0x77); }
	void _need_ones() {
		if (!ones_done) {
			// vpcmpeqd ymm1, ymm1, ymm1（VEX2 第二字节：R=1 vvvv=~1=1110 L=1 pp=01 → 0xF5）
			b8(0xC5); b8(0xF5); b8(0x76); b8(0xC9);
			ones_done = true;
		}
	}
	// 段内逐字运算（同 slot 的 word 连续）：n 字 = 4 字向量块 + 尾数标量。
	// 跨 slot 的区间互不重叠，向量块与逐字 load/store 语义一致。
	void copy_run(int32_t sb, int32_t db, int32_t n) { // dst = src
		int32_t x = 0;
		if (avx2) {
			avx_used = true;
			for (; x + 4 <= n; x += 4) {
				vmovdqu_ld(sb + x * 8);
				vmovdqu_st(db + x * 8);
			}
		}
		for (; x < n; ++x) {
			load_rax(sb + x * 8);
			store_rax(db + x * 8);
		}
	}
	void op3_run(int32_t db, int32_t sb0, int32_t sb1, int32_t n) { // dst = a & b
		int32_t x = 0;
		if (avx2) {
			avx_used = true;
			for (; x + 4 <= n; x += 4) {
				vmovdqu_ld(sb0 + x * 8);
				vpand(sb1 + x * 8);
				vmovdqu_st(db + x * 8);
			}
		}
		for (; x < n; ++x) {
			load_rax(sb0 + x * 8);
			and_rax(sb1 + x * 8);
			store_rax(db + x * 8);
		}
	}
	void not_run(int32_t sb, int32_t db, int32_t n) { // dst = ~src
		int32_t x = 0;
		if (avx2) {
			avx_used = true;
			_need_ones();
			for (; x + 4 <= n; x += 4) {
				vmovdqu_ld(sb + x * 8);
				vpxor_y0_y1();
				vmovdqu_st(db + x * 8);
			}
		}
		for (; x < n; ++x) {
			load_rax(sb + x * 8);
			not_rax();
			store_rax(db + x * 8);
		}
	}
	void const_run(int32_t db, int32_t n, int32_t v) {
		for (int32_t x = 0; x < n; ++x) {
			store_imm(db + x * 8, v);
		}
	}
	void ret() { b8(0xC3); }

private:
	bool ones_done = false;
};

// AVX2 可用性（缓存一次）：不可用就退回标量机器码，行为完全不变。
// 不用 IsProcessorFeaturePresent(40)：旧系统上对 AVX2 有误报（返回 false）。
// 直接查 CPUID.7.EBX[5] + XCR0 的 XMM/YMM 位（OS 真的开了 AVX 状态才可用）。
static bool _cpu_has_avx2() {
#if defined(_MSC_VER) && (defined(_M_X64) || defined(_M_IX86))
	static int cached = -1;
	if (cached < 0) {
		int r[4] = { 0, 0, 0, 0 };
		__cpuid(r, 1);
		const bool avx = (r[2] & (1 << 28)) != 0;
		const bool osxsave = (r[2] & (1 << 27)) != 0;
		bool ok = false;
		if (avx && osxsave) {
			__cpuidex(r, 7, 0);
			ok = (r[1] & (1 << 5)) != 0; // CPUID.7.EBX[5] = AVX2
			ok = ok && ((_xgetbv(0) & 0x6) == 0x6);
		}
		cached = ok ? 1 : 0;
	}
	return cached != 0;
#else
	return false;
#endif
}

} // namespace

// ============================================================================
// 位切片机器码编译器：把段表发射成直线函数（一相位一次调用）。
//
// 为什么不是「标量 JIT」：位平面下 64 台共享一条指令（每 64 位字并算 64 台），
// 而 SWCircuitJit 是逐台标量机器码。实测位切片比逐台快 78~300 倍（metrics 改造三十五），
// 所以「汇编化」只能是把**段表解释器**换成机器码，不能换回逐台。
//
// 与 eval_pass 的对应关系：同一张段表、同一顺序发射，语义逐位一致。
// 差异只有两处：解释器的下标边界检查在编译期完成（越界项直接不发射）；
// 活跃字列表只服务 partial 路径（编译产物固定走全字 0..words-1）。
// ============================================================================
class SWBitSliceJit {
public:
	~SWBitSliceJit() {
#ifdef _WIN32
		if (mem_) {
			VirtualFree(mem_, 0, MEM_RELEASE);
		}
#endif
	}

	bool compile(const SWBitBatchEval &e, int32_t p_w, int32_t p_sc);

	bool ok() const { return fn_ != nullptr; }
	void run(int64_t *buf) const { fn_(buf); }
	int32_t code_bytes() const { return (int32_t)code_.size(); }

private:
	std::vector<uint8_t> code_;
	uint8_t *mem_ = nullptr;
	void (*fn_)(int64_t *) = nullptr;
};

bool SWBitSliceJit::compile(const SWBitBatchEval &e, int32_t p_w, int32_t p_sc) {
#ifdef _WIN32
	const int32_t w = p_w;
	const int32_t sc = p_sc;
	if (w <= 0 || sc <= 0) {
		return false;
	}
	const int32_t stride = w * 8; // 一个 slot 跨的字节数
	auto off = [&](int32_t slot, int32_t word) { return slot * stride + word * 8; };
	auto bad = [&](int32_t s) { return s < 0 || s >= sc; };

	// 与 eval_pass 同源的表尺寸（只取用到的几张）
	const int32_t seg_cnt = (int32_t)e.seg_kind.size();
	const int32_t dst_size = (int32_t)e.seg_dst.size();
	const int32_t s0_size = (int32_t)e.seg_src0.size();
	const int32_t s1_size = (int32_t)e.seg_src1.size();
	const int32_t n_size = (int32_t)e.seg_n.size();
	const int32_t off_size = (int32_t)e.seg_off.size();
	const int32_t const_size = (int32_t)e.seg_const.size();
	const int32_t flat_size = (int32_t)e.src_flat.size();

	SliceX64 g;
	g.avx2 = _cpu_has_avx2();
	g.code.reserve(64 * 1024);
	for (int32_t seg = 0; seg < seg_cnt; ++seg) {
		const int32_t kind = e.seg_kind[seg];
		const int32_t base = e.seg_start[seg];
		const int32_t end = base + e.seg_count[seg];
		if (base < 0 || end > dst_size || end > s0_size) {
			continue;
		}
		if (kind == 1) { // NOT
			for (int32_t k = base; k < end; ++k) {
				const int32_t ds = e.seg_dst[k];
				const int32_t ss = e.seg_src0[k];
				if (bad(ds) || bad(ss)) {
					continue;
				}
				g.not_run(off(ss, 0), off(ds, 0), w);
			}
		} else if (kind == 2) { // AND
			if (end > n_size) {
				continue;
			}
			for (int32_t k = base; k < end; ++k) {
				const int32_t ds = e.seg_dst[k];
				if (bad(ds)) {
					continue;
				}
				const int32_t ln = e.seg_n[k];
				if (ln == 2) {
					if (k >= s1_size) {
						continue;
					}
					const int32_t as = e.seg_src0[k];
					const int32_t bs = e.seg_src1[k];
					if (bad(as) || bad(bs)) {
						continue;
					}
					g.op3_run(off(ds, 0), off(as, 0), off(bs, 0), w);
				} else if (ln == 1) {
					const int32_t as = e.seg_src0[k];
					if (bad(as)) {
						continue;
					}
					g.copy_run(off(as, 0), off(ds, 0), w);
				} else if (ln == 0) {
					g.const_run(off(ds, 0), w, 0);
				} else {
					if (k >= off_size) {
						continue;
					}
					const int32_t fo = e.seg_off[k];
					if (fo < 0 || fo + ln > flat_size) {
						continue;
					}
					const int32_t fs = e.src_flat[fo];
					if (bad(fs)) {
						continue;
					}
					// 与解释器同序：先整字写 s0，再逐项 and 回 dst（遇非法下标就停，已写部分保留）
					g.copy_run(off(fs, 0), off(ds, 0), w);
					for (int32_t j = 1; j < ln; ++j) {
						const int32_t sps = e.src_flat[fo + j];
						if (bad(sps)) {
							break;
						}
						g.op3_run(off(ds, 0), off(ds, 0), off(sps, 0), w);
					}
				}
			}
		} else if (kind == 4) { // ALIAS
			for (int32_t k = base; k < end; ++k) {
				const int32_t ds = e.seg_dst[k];
				const int32_t ss = e.seg_src0[k];
				if (bad(ds) || bad(ss)) {
					continue;
				}
				g.copy_run(off(ss, 0), off(ds, 0), w);
			}
		} else { // CONST
			if (end > const_size) {
				continue;
			}
			for (int32_t k = base; k < end; ++k) {
				const int32_t ds = e.seg_dst[k];
				if (bad(ds)) {
					continue;
				}
				const int32_t v = (e.seg_const[k] != 0) ? -1 : 0;
				g.const_run(off(ds, 0), w, v);
			}
		}
	}

	// 附加写目标：同一表达式服务的其余 slot 跟着主目标走
	const int32_t xs_size = (int32_t)e.extra_start.size();
	const int32_t xd_size = (int32_t)e.extra_dst.size();
	const int32_t pri_size = (int32_t)e.primary.size();
	if (xd_size > 0 && xs_size > e.expr_count && pri_size >= e.expr_count) {
		for (int32_t i = 0; i < e.expr_count; ++i) {
			const int32_t s = e.extra_start[i];
			const int32_t e2 = e.extra_start[i + 1];
			if (s == e2 || s < 0 || e2 > xd_size) {
				continue;
			}
			const int32_t ps = e.primary[i];
			if (bad(ps)) {
				continue;
			}
			for (int32_t j = s; j < e2; ++j) {
				const int32_t dds = e.extra_dst[j];
				if (bad(dds)) {
					continue;
				}
				g.copy_run(off(ps, 0), off(dds, 0), w);
			}
		}
	}
	if (g.avx_used) {
		g.vzeroupper();
	}
	g.ret();

	if (g.code.size() > 16u * 1024u * 1024u) {
		return false; // 代码过大：宁可回退解释器，也不吃掉几十 MB 执行页
	}

	code_ = std::move(g.code);
	// W^X 拆分（代码页 RX）见 SWCircuitJit 同款 TODO；这里整页 RWX 与现有 JIT 一致。
	mem_ = (uint8_t *)VirtualAlloc(nullptr, (SIZE_T)code_.size(),
			MEM_COMMIT | MEM_RESERVE, PAGE_EXECUTE_READWRITE);
	if (mem_ == nullptr) {
		return false;
	}
	memcpy(mem_, code_.data(), code_.size());
	fn_ = (void (*)(int64_t *))mem_;
	return true;
#else
	(void)e;
	(void)p_w;
	(void)p_sc;
	return false; // 位切片 JIT 只做 Windows x64（与 SWCircuitJit 一致）
#endif
}

bool SWBitBatchEval::_jit_ready(int32_t w, int32_t sc) {
	if (jit_off || jit_dead) {
		return false;
	}
	if (jit_ && jit_w == w && jit_sc == sc) {
		return true;
	}
	if (!uploaded || w <= 0 || sc <= 0) {
		return false;
	}
	auto j = std::make_unique<SWBitSliceJit>();
	if (!j->compile(*this, w, sc)) {
		jit_dead = true; // 编译失败不每拍重试
		return false;
	}
	jit_ = std::move(j);
	jit_w = w;
	jit_sc = sc;
	return true;
}

int32_t SWBitBatchEval::get_jit_code_bytes() const {
	return jit_ ? jit_->code_bytes() : 0;
}


// 把 Variant 里的 PackedInt32Array 拷进 std::vector（显式转换，理由同 SWExprEval::upload）
static void _to_vec(const Variant &p_v, std::vector<int32_t> &r_out) {
	const PackedInt32Array a = PackedInt32Array(p_v);
	const int32_t n = a.size();
	r_out.resize(n);
	if (n > 0) {
		const int32_t *src = a.ptr();
		for (int32_t i = 0; i < n; ++i) {
			r_out[i] = src[i];
		}
	}
}

bool SWBitBatchEval::upload(Array p_tables) {
	if (p_tables.size() < 14) {
		ERR_PRINT("SWBitBatchEval.upload: tables 至少需要 14 项");
		return false;
	}
	_to_vec(p_tables[0], seg_kind);
	_to_vec(p_tables[1], seg_start);
	_to_vec(p_tables[2], seg_count);
	_to_vec(p_tables[3], seg_dst);
	_to_vec(p_tables[4], seg_src0);
	_to_vec(p_tables[5], seg_src1);
	_to_vec(p_tables[6], seg_n);
	_to_vec(p_tables[7], seg_off);
	_to_vec(p_tables[8], seg_const);
	_to_vec(p_tables[9], src_flat);
	_to_vec(p_tables[10], extra_start);
	_to_vec(p_tables[11], extra_dst);
	_to_vec(p_tables[12], primary);
	expr_count = static_cast<int32_t>(p_tables[13]);
	uploaded = true;
	return true;
}

bool SWBitBatchEval::upload_regs(Array p_regs) {
	if (p_regs.size() < 3) {
		ERR_PRINT("SWBitBatchEval.upload_regs: 需要 [q_slots, clk_slots, d_slots] 三项");
		return false;
	}
	std::vector<int32_t> q, c, d;
	_to_vec(p_regs[0], q);
	_to_vec(p_regs[1], c);
	_to_vec(p_regs[2], d);
	if (q.size() != c.size() || q.size() != d.size()) {
		ERR_PRINT("SWBitBatchEval.upload_regs: 三张寄存器表长度不一致");
		return false;
	}
	reg_count = (int32_t)q.size();
	reg_meta.resize(reg_count * 3);
	for (int32_t i = 0; i < reg_count; ++i) {
		reg_meta[i * 3 + 0] = q[i];
		reg_meta[i * 3 + 1] = c[i];
		reg_meta[i * 3 + 2] = d[i];
	}
	regs_uploaded = true;
	return true;
}

PackedInt64Array SWBitBatchEval::eval(PackedInt64Array p_buf, int32_t p_words, PackedInt32Array p_active) {
	const int32_t w = p_words;
	if (!uploaded || w <= 0 || p_buf.size() == 0) {
		return p_buf;
	}
	// 写时复制在这里发生一次（整块 detach）：GDScript 侧还握着旧引用。
	// 之后全程裸指针原地改写，返回时 GDScript `buf = ...` 只是引用交换。
	int64_t *buf = p_buf.ptrw();
	const int32_t slot_cap = p_buf.size() / w;

	// 字列表：active 为空 = 全部字（all_words 复用，避免每遍分配）
	const int32_t *wx = nullptr;
	int32_t wn = 0;
	if (p_active.size() > 0) {
		wx = p_active.ptr();
		wn = p_active.size();
	} else {
		if ((int32_t)all_words.size() < w) {
			const int32_t old = (int32_t)all_words.size();
			all_words.resize(w);
			for (int32_t i = old; i < w; ++i) {
				all_words[i] = i;
			}
		}
		wx = all_words.data();
		wn = w;
	}
	// 全字模式走机器码（partial 活跃字仍是解释器：JIT 产物固定全字 0..words-1）
	if (wn == w && _jit_ready(w, slot_cap)) {
		jit_->run(buf);
	} else {
		eval_pass(buf, w, slot_cap, wx, wn);
	}
	return p_buf;
}

// 一遍组合求值（段 → 条 → 字）：与 GDScript 版 _eval 逐位一致。
// slot 下标统一做边界检查（防御脏数据）；字下标来自调用方的活跃列表，信任之。
void SWBitBatchEval::eval_pass(int64_t *buf, int32_t w, int32_t slot_cap, const int32_t *wx, int32_t wn) {
	if (wn <= 0) {
		return;
	}
	// std::vector 自持表，生命周期内指针稳定，直接取 data()
	const int32_t *m_kind = seg_kind.data();
	const int32_t *m_start = seg_start.data();
	const int32_t *m_count = seg_count.data();
	const int32_t *m_dst = seg_dst.data();
	const int32_t *m_s0 = seg_src0.data();
	const int32_t *m_s1 = seg_src1.data();
	const int32_t *m_n = seg_n.data();
	const int32_t *m_off = seg_off.data();
	const int32_t *m_const = seg_const.data();
	const int32_t *m_flat = src_flat.data();
	const int32_t seg_cnt = (int32_t)seg_kind.size();
	const int32_t dst_size = (int32_t)seg_dst.size();
	const int32_t s0_size = (int32_t)seg_src0.size();
	const int32_t s1_size = (int32_t)seg_src1.size();
	const int32_t n_size = (int32_t)seg_n.size();
	const int32_t off_size = (int32_t)seg_off.size();
	const int32_t const_size = (int32_t)seg_const.size();
	const int32_t flat_size = (int32_t)src_flat.size();

	// ---- 主循环：段 → 条 → 字。与 GDScript 版 _eval 逐位一致 ----
	// slot 下标统一做边界检查（防御脏数据）；字下标来自调用方的活跃列表，信任之。
	for (int32_t seg = 0; seg < seg_cnt; ++seg) {
		const int32_t kind = m_kind[seg];
		const int32_t base = m_start[seg];
		const int32_t end = base + m_count[seg];
		if (base < 0 || end > dst_size || end > s0_size) {
			continue;
		}
		if (kind == EX_NOT) {
			for (int32_t k = base; k < end; ++k) {
				const int32_t ds = m_dst[k];
				const int32_t ss = m_s0[k];
				if (ds < 0 || ds >= slot_cap || ss < 0 || ss >= slot_cap) {
					continue;
				}
				const int32_t d = ds * w;
				const int32_t s0 = ss * w;
				for (int32_t i = 0; i < wn; ++i) {
					const int32_t x = wx[i];
					buf[d + x] = ~buf[s0 + x];
				}
			}
		} else if (kind == EX_AND) {
			if (end > n_size) {
				continue;
			}
			for (int32_t k = base; k < end; ++k) {
				const int32_t ds = m_dst[k];
				if (ds < 0 || ds >= slot_cap) {
					continue;
				}
				const int32_t d = ds * w;
				const int32_t ln = m_n[k];
				if (ln == 2) {
					if (k >= s1_size) {
						continue;
					}
					const int32_t as = m_s0[k];
					const int32_t bs = m_s1[k];
					if (as < 0 || as >= slot_cap || bs < 0 || bs >= slot_cap) {
						continue;
					}
					const int32_t s0 = as * w;
					const int32_t s1 = bs * w;
					for (int32_t i = 0; i < wn; ++i) {
						const int32_t x = wx[i];
						buf[d + x] = buf[s0 + x] & buf[s1 + x];
					}
				} else if (ln == 1) {
					const int32_t as = m_s0[k];
					if (as < 0 || as >= slot_cap) {
						continue;
					}
					const int32_t s0 = as * w;
					for (int32_t i = 0; i < wn; ++i) {
						buf[d + wx[i]] = buf[s0 + wx[i]];
					}
				} else if (ln == 0) {
					for (int32_t i = 0; i < wn; ++i) {
						buf[d + wx[i]] = 0;
					}
				} else {
					if (k >= off_size) {
						continue;
					}
					const int32_t off = m_off[k];
					if (off < 0 || off + ln > flat_size) {
						continue;
					}
					const int32_t fs = m_flat[off];
					if (fs < 0 || fs >= slot_cap) {
						continue;
					}
					const int32_t s0 = fs * w;
					for (int32_t i = 0; i < wn; ++i) {
						const int32_t x = wx[i];
						buf[d + x] = buf[s0 + x];
					}
					for (int32_t j = 1; j < ln; ++j) {
						const int32_t sps = m_flat[off + j];
						if (sps < 0 || sps >= slot_cap) {
							break;
						}
						const int32_t sp = sps * w;
						for (int32_t i = 0; i < wn; ++i) {
							const int32_t x = wx[i];
							buf[d + x] = buf[d + x] & buf[sp + x];
						}
					}
				}
			}
		} else if (kind == EX_ALIAS) {
			for (int32_t k = base; k < end; ++k) {
				const int32_t ds = m_dst[k];
				const int32_t ss = m_s0[k];
				if (ds < 0 || ds >= slot_cap || ss < 0 || ss >= slot_cap) {
					continue;
				}
				const int32_t d = ds * w;
				const int32_t s0 = ss * w;
				for (int32_t i = 0; i < wn; ++i) {
					buf[d + wx[i]] = buf[s0 + wx[i]];
				}
			}
		} else { // EX_CONST
			if (end > const_size) {
				continue;
			}
			for (int32_t k = base; k < end; ++k) {
				const int32_t ds = m_dst[k];
				if (ds < 0 || ds >= slot_cap) {
					continue;
				}
				const int32_t d = ds * w;
				const int64_t v = (m_const[k] != 0) ? -1 : 0;
				for (int32_t i = 0; i < wn; ++i) {
					buf[d + wx[i]] = v;
				}
			}
		}
	}

	// ---- 附加写目标：同一表达式服务的其余 slot 跟着主目标走 ----
	const int32_t xs_size = (int32_t)extra_start.size();
	const int32_t xd_size = (int32_t)extra_dst.size();
	const int32_t pri_size = (int32_t)primary.size();
	if (xd_size > 0 && xs_size > expr_count && pri_size >= expr_count) {
		const int32_t *m_xs = extra_start.data();
		const int32_t *m_xd = extra_dst.data();
		const int32_t *m_pri = primary.data();
		for (int32_t i = 0; i < expr_count; ++i) {
			const int32_t s = m_xs[i];
			const int32_t e2 = m_xs[i + 1];
			if (s == e2 || s < 0 || e2 > xd_size) {
				continue;
			}
			const int32_t ps = m_pri[i];
			if (ps < 0 || ps >= slot_cap) {
				continue;
			}
			const int32_t p = ps * w;
			for (int32_t j = s; j < e2; ++j) {
				const int32_t dds = m_xd[j];
				if (dds < 0 || dds >= slot_cap) {
					continue;
				}
				const int32_t dd = dds * w;
				for (int32_t q = 0; q < wn; ++q) {
					buf[dd + wx[q]] = buf[p + wx[q]];
				}
			}
		}
	}
}

// 整拍下沉：与 GDScript 版 SWBitBatch.tick() 逐条对齐。
// 平面所有权仍归 GDScript：每张平面按值收、ptrw 各触发一次 COW detach，
// 返回后 GDScript 逐个接回成员（引用交换不再拷贝）。
Array SWBitBatchEval::tick_planes(Array p_planes, int32_t p_words, int32_t p_slot_count, bool p_steady) {
	const int32_t w = p_words;
	const int32_t sc = p_slot_count;
	// 防御：表没灌齐 / 尺寸不对 / 平面数不对 → 原样返回，GDScript 侧自行兜底
	if (!uploaded || !regs_uploaded || w <= 0 || sc <= 0 || p_planes.size() < 9) {
		return p_planes;
	}
	PackedInt64Array a_buf = p_planes[0];
	PackedInt64Array a_dsnap = p_planes[1];
	PackedInt64Array a_rq = p_planes[2];
	PackedInt64Array a_rclk = p_planes[3];
	PackedInt64Array a_rvalid = p_planes[4];
	PackedInt64Array a_wsnap = p_planes[5];
	PackedByteArray a_wact = p_planes[6];
	PackedByteArray a_wdirty = p_planes[7];
	PackedByteArray a_wchg = p_planes[8];
	if (a_buf.size() < sc * w ||
			(p_steady && a_wsnap.size() < sc * w) ||
			a_dsnap.size() < reg_count * w || a_rq.size() < reg_count * w ||
			a_rclk.size() < reg_count * w || a_rvalid.size() < reg_count * w ||
			a_wact.size() < w || a_wdirty.size() < w || a_wchg.size() < w) {
		return p_planes;
	}
	int64_t *buf = a_buf.ptrw();
	int64_t *dsnap = a_dsnap.ptrw();
	int64_t *rq = a_rq.ptrw();
	int64_t *rclk = a_rclk.ptrw();
	int64_t *rvalid = a_rvalid.ptrw();
	// steady 关时 tick_raw 完全不碰 wsnap：不取 ptrw，避免每拍白拷一整份 buf
	int64_t *wsnap = p_steady ? a_wsnap.ptrw() : nullptr;
	uint8_t *wact = a_wact.ptrw();
	uint8_t *wdirty = a_wdirty.ptrw();
	uint8_t *wchg = a_wchg.ptrw();

	tick_raw(buf, dsnap, rq, rclk, rvalid, wsnap, wact, wdirty, wchg, w, sc, p_steady);

	Array out;
	out.resize(9);
	out[0] = a_buf;
	out[1] = a_dsnap;
	out[2] = a_rq;
	out[3] = a_rclk;
	out[4] = a_rvalid;
	out[5] = a_wsnap;
	out[6] = a_wact;
	out[7] = a_wdirty;
	out[8] = a_wchg;
	return out;
}

// 整拍打包：两个相位（clk=0 / clk=1）在同一次跨语言调用里跑完。
// 平面校验 / detach 与 tick_planes 同一套（steady 关时同样不碰 wsnap）。
Array SWBitBatchEval::tick_beat(Array p_planes, int32_t p_words, int32_t p_slot_count,
		bool p_steady, int32_t p_clk_slot) {
	const int32_t w = p_words;
	const int32_t sc = p_slot_count;
	if (!uploaded || !regs_uploaded || w <= 0 || sc <= 0 || p_planes.size() < 9 ||
			p_clk_slot < 0 || p_clk_slot >= sc) {
		return p_planes;
	}
	PackedInt64Array a_buf = p_planes[0];
	PackedInt64Array a_dsnap = p_planes[1];
	PackedInt64Array a_rq = p_planes[2];
	PackedInt64Array a_rclk = p_planes[3];
	PackedInt64Array a_rvalid = p_planes[4];
	PackedInt64Array a_wsnap = p_planes[5];
	PackedByteArray a_wact = p_planes[6];
	PackedByteArray a_wdirty = p_planes[7];
	PackedByteArray a_wchg = p_planes[8];
	if (a_buf.size() < sc * w ||
			(p_steady && a_wsnap.size() < sc * w) ||
			a_dsnap.size() < reg_count * w || a_rq.size() < reg_count * w ||
			a_rclk.size() < reg_count * w || a_rvalid.size() < reg_count * w ||
			a_wact.size() < w || a_wdirty.size() < w || a_wchg.size() < w) {
		return p_planes;
	}
	int64_t *buf = a_buf.ptrw();
	int64_t *dsnap = a_dsnap.ptrw();
	int64_t *rq = a_rq.ptrw();
	int64_t *rclk = a_rclk.ptrw();
	int64_t *rvalid = a_rvalid.ptrw();
	int64_t *wsnap = p_steady ? a_wsnap.ptrw() : nullptr;
	uint8_t *wact = a_wact.ptrw();
	uint8_t *wdirty = a_wdirty.ptrw();
	uint8_t *wchg = a_wchg.ptrw();

	const int32_t cbase = p_clk_slot * w;
	for (int32_t x = 0; x < w; ++x) {
		buf[cbase + x] = 0;
	}
	tick_raw(buf, dsnap, rq, rclk, rvalid, wsnap, wact, wdirty, wchg, w, sc, p_steady);
	for (int32_t x = 0; x < w; ++x) {
		buf[cbase + x] = -1;
	}
	tick_raw(buf, dsnap, rq, rclk, rvalid, wsnap, wact, wdirty, wchg, w, sc, p_steady);

	Array out;
	out.resize(9);
	out[0] = a_buf;
	out[1] = a_dsnap;
	out[2] = a_rq;
	out[3] = a_rclk;
	out[4] = a_rvalid;
	out[5] = a_wsnap;
	out[6] = a_wact;
	out[7] = a_wdirty;
	out[8] = a_wchg;
	return out;
}

// 裸指针版整拍：组级胶水一次跨语言调用里对多条子电路连跑两遍时用。
// 逻辑与上面的 tick_planes 完全同一份（不要在这里另改语义）。
bool SWBitBatchEval::tick_raw(int64_t *buf, int64_t *dsnap, int64_t *rq, int64_t *rclk,
		int64_t *rvalid, int64_t *wsnap, uint8_t *wact, uint8_t *wdirty,
		uint8_t *wchg, int32_t p_words, int32_t p_slot_count, bool p_steady) {
	const int32_t w = p_words;
	const int32_t sc = p_slot_count;

	// ---- 活跃字列表（稳态跳过）：_wact 非零的字本拍要求值 ----
	const bool partial = p_steady;
	work_words.clear();
	if (p_steady) {
		for (int32_t x = 0; x < w; ++x) {
			if (wact[x] != 0) {
				work_words.push_back(x);
			}
		}
		for (int32_t x = 0; x < w; ++x) {
			wchg[x] = 0;
		}
		// 求值前快照（只拍活跃字）：求值后逐字比对，零变化才是真不动点
		for (int32_t s = 0; s < sc; ++s) {
			const int32_t base = s * w;
			for (int32_t x : work_words) {
				wsnap[base + x] = buf[base + x];
			}
		}
	} else {
		if ((int32_t)all_words.size() < w) {
			const int32_t old = (int32_t)all_words.size();
			all_words.resize(w);
			for (int32_t i = old; i < w; ++i) {
				all_words[i] = i;
			}
		}
		for (int32_t x = 0; x < w; ++x) {
			work_words.push_back(x);
		}
	}
	const int32_t *wx = work_words.data();
	int32_t wn = (int32_t)work_words.size();

	// ---- D 快照：必须全字拍（被跳过字的 d_snap 陈旧会让上升沿采错 D）----
	for (int32_t i = 0; i < reg_count; ++i) {
		const int32_t ds = reg_meta[i * 3 + 2];
		const int32_t dbase = i * w;
		if (ds < 0 || ds >= sc) {
			for (int32_t x = 0; x < w; ++x) {
				dsnap[dbase + x] = 0;
			}
			continue;
		}
		const int32_t sbase = ds * w;
		for (int32_t x = 0; x < w; ++x) {
			dsnap[dbase + x] = buf[sbase + x];
		}
	}

	// ---- Q 写回（活跃字）----
	auto apply_q = [&]() {
		for (int32_t i = 0; i < reg_count; ++i) {
			const int32_t qs = reg_meta[i * 3 + 0];
			if (qs < 0 || qs >= sc) {
				continue;
			}
			const int32_t d = qs * w;
			const int32_t s = i * w;
			for (int32_t j = 0; j < wn; ++j) {
				const int32_t x = wx[j];
				buf[d + x] = rq[s + x];
			}
		}
	};
	// ---- 不动点比对：字主序 + 早退（活跃字大多前几个 slot 就判出变化）----
	auto mark_changed = [&]() {
		for (int32_t j = 0; j < wn; ++j) {
			const int32_t x = wx[j];
			if (wchg[x] != 0) {
				continue;
			}
			for (int32_t s = 0; s < sc; ++s) {
				const int32_t o = s * w + x;
				if (buf[o] != wsnap[o]) {
					wchg[x] = 1;
					break;
				}
			}
		}
	};

	// ---- 组合求值：全字模式走机器码，partial（steady 跳过字）走解释器 ----
	// JIT 产物是把段表展开成直线指令，一相位一次调用；解释器仍是语义参照。
	auto combo_eval = [&]() {
		if (wn == w && _jit_ready(w, sc)) {
			jit_->run(buf);
		} else {
			eval_pass(buf, w, sc, wx, wn);
		}
	};

	apply_q();
	combo_eval();
	if (p_steady) {
		mark_changed();
	}

	// ---- 锁存：全字跑。clk 读本拍 buf，D 读拍前快照（按寄存器序号紧凑存）----
	bool changed = false;
	for (int32_t i = 0; i < reg_count; ++i) {
		const int32_t cs = reg_meta[i * 3 + 1];
		const int32_t ds = reg_meta[i * 3 + 2];
		const int32_t base = i * w;
		const bool has_clk = (cs >= 0 && cs < sc);
		const bool has_d = (ds >= 0 && ds < sc);
		const int32_t cbase = cs * w;
		for (int32_t x = 0; x < w; ++x) {
			const int64_t clk_v = has_clk ? buf[cbase + x] : 0;
			const int64_t d_v = has_d ? dsnap[base + x] : 0;
			// 首拍（valid = 0）只对齐 last_clk，不采样
			const int64_t rise = rvalid[base + x] & ~rclk[base + x] & clk_v;
			const int64_t q_old = rq[base + x];
			const int64_t q_new = (q_old & ~rise) | (d_v & rise);
			if (q_new != q_old) {
				changed = true;
				if (p_steady && partial && wact[x] == 0) {
					// 被跳过的字在上升沿翻 Q（clk 不记脏）：补进活跃列表并补拍快照，
					// 否则第二遍组合不覆盖它，下游晚一拍见新 Q
					work_words.push_back(x);
					wact[x] = 1;
					for (int32_t s = 0; s < sc; ++s) {
						wsnap[s * w + x] = buf[s * w + x];
					}
				}
			}
			rq[base + x] = q_new;
			rclk[base + x] = clk_v;
			rvalid[base + x] = -1;
		}
	}
	if (changed) {
		// 锁存可能补了新字：重取列表指针（vector 扩容会迁移）
		wx = work_words.data();
		wn = (int32_t)work_words.size();
		apply_q();
		combo_eval();
		if (p_steady) {
			mark_changed();
		}
	}

	// ---- 稳态簿记：无输入变化且求值零变化 = 真不动点 → 下拍跳过 ----
	if (p_steady) {
		for (int32_t x = 0; x < w; ++x) {
			wact[x] = (wdirty[x] == 0 && wchg[x] == 0) ? 0 : 1;
			wdirty[x] = 0;
		}
	}
	return changed;
}