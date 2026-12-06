// 子线程 JIT 电路运行器。接口与语义见同名 .h。
#include "sw_circuit_runner.h"

#include "sw_circuit_jit.h"

#include <godot_cpp/core/class_db.hpp>
#include <godot_cpp/variant/string.hpp>

#include <chrono>
#include <cstring>

#ifdef _WIN32
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#endif
#include <cstring>

namespace godot {

namespace {
int64_t _now_us() {
	return (int64_t)std::chrono::duration_cast<std::chrono::microseconds>(
				   std::chrono::steady_clock::now().time_since_epoch())
			.count();
}
} // namespace

SWCircuitRunner::SWCircuitRunner() {
	in_buf_[0] = new std::atomic<uint8_t>[64];
	in_buf_[1] = new std::atomic<uint8_t>[64];
	in_cap_ = 64;
	for (int32_t i = 0; i < in_cap_; i++) {
		in_buf_[0][i].store(0, std::memory_order_relaxed);
		in_buf_[1][i].store(0, std::memory_order_relaxed);
	}
	led_.assign((size_t)MAX_OUTPUTS, 0);
	hz_start_us_.store(_now_us(), std::memory_order_relaxed);
}

SWCircuitRunner::~SWCircuitRunner() {
	// 铁律：析构必须先 join，否则进程退出时 std::terminate
	stop();
	_img_free();
	_clear_shared();
}

// ============================================================================
// 子线程镜像
// ============================================================================
// 整块拷贝 JIT 镜像到自持裸内存：代码与数据同基址，
// 子线程只碰这块内存，与 Godot 的 COW 缓冲完全隔离。
bool SWCircuitRunner::_img_alloc() {
#if !defined(_WIN32)
	return false;
#else
	if (!jit_.is_valid()) {
		last_error = "_img_alloc: jit 无效";
		return false;
	}
	SWCircuitJit *j = jit_.ptr();
	img_fn_ = j->alloca_region();
	if (img_fn_ == 0) {
		last_error = "_img_alloc: alloca_region 失败";
		return false;
	}
	img_ = (uint8_t *)j->region_data(img_fn_);
	img_inp_ = (uint8_t *)j->region_inp(img_fn_);
	img_out_ = (uint8_t *)j->region_out(img_fn_);
	img_param_ = (uint8_t *)j->region_param(img_fn_);
	img_out_n_ = j->get_output_count();
	img_in_n_ = j->get_input_count();
	// 镜像 param 区清零：拍数每次由 _img_step 写
	std::memset(img_param_, 0, 24);
	// ⚠ param[18] = 「下一相位跑全量门」（SWCircuitJit 锥剪枝）。
	//   镜像是从主线程那次 compile 后的状态拷过来的，那次可能已经跑过（标志被清），
	//   而子线程起步时槽值/镜像 Q 之间没有推进关系——必须全量一趟再开始剪枝。
	img_param_[18] = 1;
	// 镜像 inp 区清零（两份：低/高相位各读一份）
	std::memset(img_inp_, 0, (size_t)img_in_n_ * 2 + 1);
	// 与 inp 区同长：生产电路 clk 是输入槽，两份要能分别给 0/1，
	// 所以暂存区按 2*n 分配（旧调用方只提交 n 字节时由 _img_write_inputs 复制两份）。
	in_scratch_.assign((size_t)img_in_n_ * 2, 0);
	return true;
#endif
}

void SWCircuitRunner::_img_free() {
#if defined(_WIN32)
	if (img_fn_ != 0) {
		// 镜像只在 jit 活着时分配；jit_ 一直是活引用，这里直接释放
		if (jit_.is_valid()) jit_->free_region(img_fn_);
	}
#endif
	img_fn_ = 0;
	img_ = nullptr;
	img_inp_ = nullptr;
	img_out_ = nullptr;
	img_param_ = nullptr;
	img_out_n_ = 0;
	img_in_n_ = 0;
}

void SWCircuitRunner::_clear_shared() {
	delete[] in_buf_[0];
	delete[] in_buf_[1];
	in_buf_[0] = nullptr;
	in_buf_[1] = nullptr;
	in_cap_ = 0;
	in_active_.store(0, std::memory_order_relaxed);
	in_dirty_.store(false, std::memory_order_relaxed);
}

// ============================================================================
// 启停
// ============================================================================
bool SWCircuitRunner::start(const Ref<SWCircuitJit> &p_jit, int32_t p_chunk, int32_t p_gap_us, int32_t p_max_outputs) {
#ifdef _WIN32
	last_error = String();
	if (!p_jit.is_valid() || !p_jit->is_ready()) {
		last_error = "start: jit 无效或尚未 compile 成功";
		return false;
	}
	if (running_.load(std::memory_order_acquire)) {
		last_error = "start: 已在运行，先 stop()";
		return false;
	}
	if (th_.joinable()) th_.join(); // 上一轮已自然退出但没 join 干净
	const int32_t outs = p_max_outputs > 0 ? p_max_outputs : p_jit->get_output_count();
	if (outs > MAX_OUTPUTS || outs < 0) {
		last_error = vformat("start: max_outputs 超上限（%d > %d）", outs, MAX_OUTPUTS);
		return false;
	}
	jit_ = p_jit;
	_img_free();
	if (!_img_alloc()) {
		jit_ = Ref<SWCircuitJit>();
		return false;
	}
	max_out_ = outs;
	led_.assign((size_t)MAX_OUTPUTS, 0);
	led_n_.store(0, std::memory_order_relaxed);
	// 全状态快照缓冲：start 前已设 snap_bytes_ 则立即分配并灌入当前镜像（首帧就有合法状态）。
	// 只灌前 snap_bytes_ 字节：上游传进 jit.get_state_size() 就覆盖整个状态区。
	snap_state_.assign((size_t)snap_bytes_, 0);
	if (snap_bytes_ > 0 && img_ != nullptr) {
		const int32_t sz = p_jit->get_state_size();
		const int32_t n = snap_bytes_ < sz ? snap_bytes_ : sz;
		if (n > 0) std::memcpy(snap_state_.data(), img_, (size_t)n);
	}
	seq_.store(0, std::memory_order_relaxed);
	gen_.store(0, std::memory_order_relaxed);
	total_cycles_.store(0, std::memory_order_relaxed);
	chunks_.store(0, std::memory_order_relaxed);
	hz_last_.store(0, std::memory_order_relaxed);
	// ⚠ 先发布「合法快照」再启线程：否则主线程在第一个 chunk 发布前读到的
	//   led_n_==0 → 返回空快照（get_led_snapshot()[0] 越界）。
	{
		const int32_t n0 = p_jit->get_output_count();
		const int32_t cap0 = n0 < outs ? n0 : outs;
		const PackedByteArray raw0 = cap0 > 0 ? p_jit->get_outputs() : PackedByteArray();
		const int32_t m0 = (int32_t)raw0.size();
		if (m0 > 0) std::memcpy(led_.data(), raw0.ptr(), (size_t)m0);
		led_n_.store(m0 > 0 ? m0 : cap0, std::memory_order_relaxed);
	}
	{
		std::lock_guard<std::mutex> lk(cache_mtx_);
		cache_ = PackedByteArray();
		snap_gen_ = -1;
	}
	chunk_.store(p_chunk > 0 ? p_chunk : DEFAULT_CHUNK, std::memory_order_relaxed);
	gap_us_.store(p_gap_us > 0 ? p_gap_us : 0, std::memory_order_relaxed);
	running_.store(true, std::memory_order_release);
	stop_req_.store(false, std::memory_order_release);
	win_start_us_ = _now_us();
	win_cycles_ = 0;
	hz_start_us_.store(win_start_us_, std::memory_order_relaxed);
	th_ = std::thread(&SWCircuitRunner::_worker, this);
	return true;
#else
	(void)p_jit; (void)p_chunk; (void)p_gap_us; (void)p_max_outputs;
	last_error = "本二进制未启用 _WIN32（子线程运行器仅 Windows x64）";
	return false;
#endif
}

bool SWCircuitRunner::stop() {
	if (th_.joinable()) {
		running_.store(false, std::memory_order_release);
		stop_req_.store(true, std::memory_order_release);
		{
			std::lock_guard<std::mutex> lk(ctrl_mtx_);
		}
		cv_.notify_all();
		th_.join();
		return true;
	}
	running_.store(false, std::memory_order_release);
	return false;
}

// ============================================================================
// 子线程主循环
// ============================================================================
void SWCircuitRunner::_img_run(int32_t p_cycles) {
	// 子线程循环体：一次调用跑完整个 chunk（入口 = main，拍数在 param[8]）。
	// ⚠ 这里不分配任何 Godot 对象（COW/引用计数跨线程会撕裂），输出由 _publish 直接拿镜像。
	_img_last_got_ = _img_step(p_cycles);
}

int32_t SWCircuitRunner::_img_step(int32_t p_cycles) {
#if defined(_WIN32)
	if (img_ == nullptr || img_param_ == nullptr || img_fn_ == 0 || p_cycles <= 0) return 0;
	// 一次调用跑完整 chunk：入口是 JIT 的 main（alloca_region 返回它），
	// 拍数写在 param[8]（32 位小端），main 内部就是「低相位→快照→高相位→快照」的循环。
	// ⚠ 以前这里是逐拍调叶子函数 f（param[8]=1）：每拍一次 call，而且绕过快照逻辑，
	//   带 clk 的电路会把每个半拍都当成上升沿。
	typedef void(__cdecl *FnTy)(void *, const void *, void *, const void *);
	FnTy fn = (FnTy)(void *)(uintptr_t)img_fn_;
	const int32_t n = p_cycles > MAX_CHUNK_CYCLES ? MAX_CHUNK_CYCLES : p_cycles;
	const uint32_t v = (uint32_t)n;
	img_param_[8] = (uint8_t)(v & 0xFF);
	img_param_[9] = (uint8_t)((v >> 8) & 0xFF);
	img_param_[10] = (uint8_t)((v >> 16) & 0xFF);
	img_param_[11] = (uint8_t)((v >> 24) & 0xFF);
	fn(img_, img_inp_, img_out_, img_param_);
	return n;
#else
	(void)p_cycles;
	return 0;
#endif
}

// 把一份输入写进镜像 inp 区：
//   * p_n >= 2*in_n（新语义，生产电路）：p_src 已含低/高两份，原样落位；
//   * p_n <  2*in_n（旧语义，S0 单测）：第一份复制两份。
// 生产电路的 clk 是普通输入槽，寄存器靠「低相位 0 / 高相位 1」的输入差异采样，
// 两份必须能不同——无条件复制会让 clk 永远不翻，寄存器永不锁存。
void SWCircuitRunner::_img_write_inputs(const uint8_t *p_src, int32_t p_n) {
	if (img_inp_ == nullptr) return;
	const int32_t two = img_in_n_ * 2;
	if (p_n >= two) {
		for (int32_t i = 0; i < two; i++) img_inp_[i] = (uint8_t)(p_src[i] & 1);
		return;
	}
	for (int32_t i = 0; i < img_in_n_; i++) {
		const uint8_t v = (i < p_n) ? (uint8_t)(p_src[i] & 1) : (uint8_t)0;
		img_inp_[i] = v;
		img_inp_[img_in_n_ + i] = v;
	}
}

void SWCircuitRunner::_worker() {
#ifdef _WIN32
	if (low_prio_.load(std::memory_order_relaxed)) {
		SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_BELOW_NORMAL);
	}
	uint8_t side = in_active_.load(std::memory_order_relaxed);
	last_error = String();
	win_start_us_ = _now_us();
	win_cycles_ = 0;
	while (running_.load(std::memory_order_acquire) && !stop_req_.load(std::memory_order_acquire)) {
		const int64_t t_beat = _now_us();
		const int32_t chunk = chunk_.load(std::memory_order_relaxed);
		// 每次 chunk 换输入端：只有主线程**确实提交过**新输入（in_dirty_）才切。
		// 无条件翻转会让只提交一次的调用方隔一个 chunk 吃到另一端旧值（全 0）。
		if (in_dirty_.exchange(false, std::memory_order_acq_rel)) {
			side ^= 1;
			in_active_.store(side, std::memory_order_release);
		}
		{
			// 直接把生效端的输入拷进镜像 inp 区（主线程只写另一份）。
			// 按 2*n 拷：生产电路提交的是「低相位 n + 高相位 n」两份（clk 靠它翻）。
			std::lock_guard<std::mutex> lk(ctrl_mtx_);
			const int32_t two = img_in_n_ * 2;
			const int32_t n = in_cap_ < two ? in_cap_ : two;
			for (int32_t i = 0; i < n; i++) in_scratch_[i] = in_buf_[side][i].load(std::memory_order_relaxed);
			for (int32_t i = n; i < two; i++) in_scratch_[i] = 0;
		}
		_img_write_inputs(in_scratch_.data(), img_in_n_ * 2);
		_img_run(chunk);
		const int32_t got = _img_last_got_;
		if (got <= 0) {
			// JIT 已失效（如被 reset）——不让线程空转烧 CPU
			last_error = "worker: jit.run 返回 0，运行器退出";
			break;
		}
		const int64_t total = total_cycles_.fetch_add(got, std::memory_order_relaxed) + got;
		chunks_.fetch_add(1, std::memory_order_relaxed);
		win_cycles_ += got;
		const int64_t now = _now_us();
		const int64_t win = now - win_start_us_;
		if (win >= 1000000) {
			hz_last_.store((int64_t)((double)win_cycles_ * 1e6 / (double)(win > 0 ? win : 1)), std::memory_order_relaxed);
			win_start_us_ = now;
			win_cycles_ = 0;
		}
		_publish((uint64_t)total);
		const int32_t gap = gap_us_.load(std::memory_order_relaxed);
		if (gap > 0) {
			// gap 是**目标周期**（含本次 chunk 的耗时），不是「跑完再睡满 gap」。
			// 旧语义在 chunk 很重时会白睡整份 gap：100MHz 设定下 chunk=100000 本身要
			// ~3.3ms，再睡 31250µs → 占空比只有 ~64%，实测 1.10M 拍/s（机器码上限 1.76M）。
			const int64_t spent = _now_us() - t_beat;
			const int64_t wait_us = (int64_t)gap - spent;
			if (wait_us > 0) {
				std::unique_lock<std::mutex> lk(ctrl_mtx_);
				cv_.wait_for(lk, std::chrono::microseconds(wait_us), [this]() {
					return !running_.load(std::memory_order_acquire);
				});
			}
		}
	}
	running_.store(false, std::memory_order_release);
#endif
}

void SWCircuitRunner::_publish(uint64_t p_gen) {
	const int32_t n = img_out_n_;
	const int32_t cap = n < max_out_ ? n : max_out_;
	const uint8_t *src = (cap > 0 && img_out_ != nullptr) ? img_out_ : nullptr;
	const int32_t m = (src != nullptr) ? cap : 0;
	// odd = 正在写
	seq_.fetch_add(1, std::memory_order_acq_rel);
	if (m > 0) std::memcpy(led_.data(), src, (size_t)m);
	// 状态区与 LED 在同一临界区：主线程一次读到的是同一拍的灯和槽。
	// slot 区在镜像开头（[0, slot_count)），寄存器 last_clk 在尾部（见 get_state_layout）。
	if (snap_bytes_ > 0 && img_ != nullptr) {
		const int32_t sz = jit_.is_valid() ? jit_->get_state_size() : 0;
		const int32_t n = snap_bytes_ < sz ? snap_bytes_ : sz;
		if (n > 0) std::memcpy(snap_state_.data(), img_, (size_t)n);
	}
	led_n_.store(cap, std::memory_order_relaxed);
	gen_.store((int64_t)p_gen, std::memory_order_relaxed);
	seq_.fetch_add(1, std::memory_order_release);
}

// ============================================================================
// 主线程读快照
// ============================================================================
PackedByteArray SWCircuitRunner::get_led_snapshot() {
	PackedByteArray out;
	const bool alive = (img_out_ != nullptr);
	const uint32_t limit = alive ? 8u : 2u;
	for (uint32_t attempt = 0; attempt < limit; attempt++) {
		const uint32_t s0 = seq_.load(std::memory_order_acquire);
		if (s0 & 1u) continue; // 正在写
		const int32_t n = led_n_.load(std::memory_order_relaxed);
		out.resize(n);
		if (n > 0) std::memcpy(out.ptrw(), led_.data(), (size_t)n);
		const uint32_t s1 = seq_.load(std::memory_order_acquire);
		if (s0 == s1) return out;
	}
	// 撕裂压力过大：沿用上一帧缓存（60Hz 下丢一帧不可察觉）
	snap_misses_.fetch_add(1, std::memory_order_relaxed);
	std::lock_guard<std::mutex> lk(cache_mtx_);
	if (!cache_.is_empty()) return cache_;
	// ⚠ 首次撕裂时 cache_ 还是空的（它只由 get_led_snapshot_cached() 填充）：
	//   这里必须退化成「不校验 seq 的尽力读」而不是返回空数组——
	//   否则 chunk=1/gap=0 这种高频发布下，主线程每 8 次重试都被写窗口撞满，
	//   调用方拿到空快照后 `snap[0]` 直接越界（实测 380 万次读里有 7611 次返回空）。
	//   快照每字节都是 0/1，撕裂最多让某几路 LED 慢/早一帧，不会读出非二值也不会越界。
	out.resize(led_n_.load(std::memory_order_relaxed));
	if (out.size() > 0) std::memcpy(out.ptrw(), led_.data(), (size_t)out.size());
	return out;
}

PackedByteArray SWCircuitRunner::get_led_snapshot_cached() {
	PackedByteArray snap = get_led_snapshot();
	const int64_t g = gen_.load(std::memory_order_relaxed);
	std::lock_guard<std::mutex> lk(cache_mtx_);
	if (g != snap_gen_) {
		cache_ = snap;
		snap_gen_ = g;
		snap_gen_atomic_.store(g, std::memory_order_relaxed);
	}
	return cache_;
}

void SWCircuitRunner::set_snapshot_bytes(int32_t p_bytes) {
	snap_bytes_ = p_bytes > 0 ? p_bytes : 0;
	if ((int32_t)snap_state_.size() < snap_bytes_) snap_state_.assign((size_t)snap_bytes_, 0);
}

// 全状态快照：与 get_led_snapshot 同一套 seq 协议（同一临界区写入）。
// 撕裂重试耗尽时退化为「不校验 seq 的尽力读」——每字节都是 0/1，
// 最多个别槽慢一帧，但绝不能返回空数组（调用方按 slot_count 建数组会越界）。
PackedByteArray SWCircuitRunner::get_state_snapshot() {
	PackedByteArray out;
	const int32_t want = snap_bytes_;
	if (want <= 0) return out;
	const bool alive = (img_fn_ != 0);
	const uint32_t limit = alive ? 8u : 2u;
	for (uint32_t attempt = 0; attempt < limit; attempt++) {
		const uint32_t s0 = seq_.load(std::memory_order_acquire);
		if (s0 & 1u) continue; // 正在写
		out.resize(want);
		std::memcpy(out.ptrw(), snap_state_.data(), (size_t)want);
		const uint32_t s1 = seq_.load(std::memory_order_acquire);
		if (s0 == s1) return out;
	}
	snap_misses_.fetch_add(1, std::memory_order_relaxed);
	out.resize(want);
	if (want > 0) std::memcpy(out.ptrw(), snap_state_.data(), (size_t)want);
	return out;
}

void SWCircuitRunner::submit_inputs(const PackedByteArray &p_inputs) {
	std::lock_guard<std::mutex> lk(ctrl_mtx_);
	const uint8_t target = in_active_.load(std::memory_order_relaxed) ^ 1u;
	const int32_t n = (int32_t)p_inputs.size();
	if (n > in_cap_) {
		// 扩容：两份都换新（旧内容保留到新容量）
		std::atomic<uint8_t> *a = new std::atomic<uint8_t>[n > 64 ? n : 64];
		std::atomic<uint8_t> *b = new std::atomic<uint8_t>[n > 64 ? n : 64];
		const int32_t cap = n > 64 ? n : 64;
		for (int32_t i = 0; i < cap; i++) {
			const uint8_t v0 = in_buf_[0] != nullptr && i < in_cap_ ? in_buf_[0][i].load() : 0;
			const uint8_t v1 = in_buf_[1] != nullptr && i < in_cap_ ? in_buf_[1][i].load() : 0;
			a[i].store(v0);
			b[i].store(v1);
		}
		delete[] in_buf_[0];
		delete[] in_buf_[1];
		in_buf_[0] = a;
		in_buf_[1] = b;
		in_cap_ = cap;
	}
	const uint8_t *src = p_inputs.ptr();
	for (int32_t i = 0; i < n && i < in_cap_; i++) in_buf_[target][i].store((uint8_t)(src[i] & 1));
	for (int32_t i = n; i < in_cap_; i++) in_buf_[target][i].store(0);
	// 发布：子线程在下一个 chunk 边界看到 dirty 才把生效端切到刚写好的这份
	in_dirty_.store(true, std::memory_order_release);
}

// ============================================================================
// 频率控制 / 统计
// ============================================================================
void SWCircuitRunner::set_chunk(int32_t p_chunk) {
	chunk_.store(p_chunk > 0 ? p_chunk : DEFAULT_CHUNK, std::memory_order_relaxed);
}

void SWCircuitRunner::set_gap_us(int32_t p_gap_us) {
	gap_us_.store(p_gap_us > 0 ? p_gap_us : 0, std::memory_order_relaxed);
	cv_.notify_all();
}

void SWCircuitRunner::set_max_run_us(int32_t p_us) {
	max_run_us_.store(p_us > 0 ? p_us : 0, std::memory_order_relaxed);
}

void SWCircuitRunner::set_low_priority(bool p_on) {
	low_prio_.store(p_on, std::memory_order_relaxed);
#ifdef _WIN32
	if (th_.joinable() && p_on) {
		// 跨线程改优先级：用 GetCurrentThread 不行，这里只能对「当前线程」设；
		// 运行中改由 GDScript 侧 restart 生效（见 set_low_priority 文档）。
	}
#endif
}

double SWCircuitRunner::get_cycles_per_sec() {
	const int64_t hz = hz_last_.load(std::memory_order_relaxed);
	if (hz > 0) return (double)hz;
	const int64_t t = _now_us() - hz_start_us_.load(std::memory_order_relaxed);
	const int64_t c = total_cycles_.load(std::memory_order_relaxed);
	if (t <= 0) return 0.0;
	return (double)c * 1e6 / (double)t;
}

int64_t SWCircuitRunner::get_last_error_code() const {
	return last_error.is_empty() ? 0 : 1;
}

// ============================================================================
// 同步分片（单测对拍；与子线程同一套 JIT/输入缓冲语义）
// ============================================================================
int32_t SWCircuitRunner::step_main(int32_t p_cycles, const PackedByteArray &p_inputs) {
	// 主线程同步推进：走与子线程完全相同的镜像路径（单拍调用），不碰 jit.run()。
	// 只有分片粒度与 run(K) 的差异；run(K) 本身在带 clk 的电路上有已知崩溃
	// （见 sw_circuit_jit.cpp 的 run() 注释），镜像路径刻意绕开它。
	if (!jit_.is_valid() || p_cycles <= 0) return 0;
	if (img_fn_ == 0) {
		if (!_img_alloc()) return 0;
	}
	// 输入写进镜像 inp 区（两份拷贝，多余的一格清 0）
	_img_write_inputs(p_inputs.ptr(), (int32_t)p_inputs.size());
	const int32_t got = _img_step(p_cycles);
	step_cycles_ += got;
	total_cycles_.fetch_add(got, std::memory_order_relaxed);
	_publish((uint64_t)total_cycles_.load(std::memory_order_relaxed));
	return got;
}

int32_t SWCircuitRunner::run_phases_sync(int32_t p_phases, const PackedByteArray &p_inputs) {
	if (!jit_.is_valid() || p_phases <= 0) return 0;
	const int32_t got = jit_->run_phases(p_phases, p_inputs);
	_publish((uint64_t)total_cycles_.load(std::memory_order_relaxed));
	return got;
}

void SWCircuitRunner::reset_probe() {
	if (jit_.is_valid()) jit_->reset_state();
	step_cycles_ = 0;
	total_cycles_.store(0, std::memory_order_relaxed);
	gen_.store(0, std::memory_order_relaxed);
}

// ============================================================================
// 冻结副本（S1 对拍用：先把运行器停稳，再拿一份独立状态）
// ============================================================================
PackedByteArray SWCircuitRunner::freeze_state() {
	stop(); // 停线程 → 状态停在整数拍边界
	PackedByteArray out;
	if (img_ == nullptr || !jit_.is_valid()) return out;
	const int32_t sz = jit_->get_state_size();
	if (sz <= 0) return out;
	out.resize(sz);
	std::memcpy(out.ptrw(), img_, (size_t)sz);
	return out;
}

// 临时：镜像整块数据（收尾删除）
PackedByteArray SWCircuitRunner::debug_img_dump() const {
	PackedByteArray out;
	if (img_ == nullptr || img_fn_ == 0 || !jit_.is_valid()) return out;
	out.resize(jit_->get_data_size());
	std::memcpy(out.ptrw(), img_, (size_t)jit_->get_data_size());
	return out;
}

void SWCircuitRunner::_bind_methods() {
	ClassDB::bind_method(D_METHOD("start", "jit", "chunk", "gap_us", "max_outputs"), &SWCircuitRunner::start,
			DEFVAL(DEFAULT_CHUNK), DEFVAL(0), DEFVAL(0));
	ClassDB::bind_method(D_METHOD("stop"), &SWCircuitRunner::stop);
	ClassDB::bind_method(D_METHOD("is_running"), &SWCircuitRunner::is_running);
	ClassDB::bind_method(D_METHOD("get_led_snapshot"), &SWCircuitRunner::get_led_snapshot);
	ClassDB::bind_method(D_METHOD("get_led_snapshot_cached"), &SWCircuitRunner::get_led_snapshot_cached);
	ClassDB::bind_method(D_METHOD("set_snapshot_bytes", "bytes"), &SWCircuitRunner::set_snapshot_bytes);
	ClassDB::bind_method(D_METHOD("get_snapshot_bytes"), &SWCircuitRunner::get_snapshot_bytes);
	ClassDB::bind_method(D_METHOD("get_state_snapshot"), &SWCircuitRunner::get_state_snapshot);
	ClassDB::bind_method(D_METHOD("get_snapshot_generation"), &SWCircuitRunner::get_snapshot_generation);
	ClassDB::bind_method(D_METHOD("get_snapshot_misses"), &SWCircuitRunner::get_snapshot_misses);
	ClassDB::bind_method(D_METHOD("submit_inputs", "inputs"), &SWCircuitRunner::submit_inputs);
	ClassDB::bind_method(D_METHOD("get_input_count"), &SWCircuitRunner::get_input_count);
	ClassDB::bind_method(D_METHOD("set_chunk", "chunk"), &SWCircuitRunner::set_chunk);
	ClassDB::bind_method(D_METHOD("get_chunk"), &SWCircuitRunner::get_chunk);
	ClassDB::bind_method(D_METHOD("set_gap_us", "us"), &SWCircuitRunner::set_gap_us);
	ClassDB::bind_method(D_METHOD("get_gap_us"), &SWCircuitRunner::get_gap_us);
	ClassDB::bind_method(D_METHOD("set_max_run_us", "us"), &SWCircuitRunner::set_max_run_us);
	ClassDB::bind_method(D_METHOD("set_low_priority", "on"), &SWCircuitRunner::set_low_priority);
	ClassDB::bind_method(D_METHOD("get_total_cycles"), &SWCircuitRunner::get_total_cycles);
	ClassDB::bind_method(D_METHOD("get_chunks"), &SWCircuitRunner::get_chunks);
	ClassDB::bind_method(D_METHOD("get_cycles_per_sec"), &SWCircuitRunner::get_cycles_per_sec);
	ClassDB::bind_method(D_METHOD("get_last_error"), &SWCircuitRunner::get_last_error);
	ClassDB::bind_method(D_METHOD("get_jit"), &SWCircuitRunner::get_jit);
	ClassDB::bind_method(D_METHOD("step_main", "cycles", "inputs"), &SWCircuitRunner::step_main,
			DEFVAL(PackedByteArray()));
	ClassDB::bind_method(D_METHOD("run_phases_sync", "phases", "inputs"), &SWCircuitRunner::run_phases_sync,
			DEFVAL(PackedByteArray()));
	ClassDB::bind_method(D_METHOD("get_step_cycles"), &SWCircuitRunner::get_step_cycles);
	ClassDB::bind_method(D_METHOD("reset_probe"), &SWCircuitRunner::reset_probe);
	ClassDB::bind_method(D_METHOD("freeze_state"), &SWCircuitRunner::freeze_state);
	ClassDB::bind_method(D_METHOD("debug_img_dump"), &SWCircuitRunner::debug_img_dump);
}

} // namespace godot
