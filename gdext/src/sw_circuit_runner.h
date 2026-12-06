#ifndef SW_CIRCUIT_RUNNER_H
#define SW_CIRCUIT_RUNNER_H

#include <godot_cpp/classes/ref_counted.hpp>
#include <godot_cpp/variant/array.hpp>
#include <godot_cpp/variant/callable.hpp>
#include <godot_cpp/variant/packed_byte_array.hpp>

#include <atomic>
#include <condition_variable>
#include <cstdint>
#include <mutex>
#include <thread>
#include <vector>

namespace godot {

class SWCircuitJit;

// 子线程 JIT 电路运行器（docs/子线程JIT电路仿真实施方案.md §3/§6 S0）。
//
// 分工：
//   * 主线程：compile()（VirtualAlloc + 机器码）→ start() → 每帧 get_led_snapshot()
//     读稳定快照；玩家操作时 submit_inputs() 原子换缓冲；退出时 stop()。
//   * 子线程：**只调 SWCircuitJit::run()**（run 本身是自包含纯函数，不摸 Godot 对象），
//     按 chunk 推进 → 读 JIT 输出区 → 走 seq 协议发布 LED 快照。
//
// 为什么不能在子线程碰 Ref<SWCircuitJit> / PackedByteArray：
//   Godot 的引用计数对象与 Packed* 都是 COW + 引用计数，跨线程传会撕裂/竞争。
//   所以子线程拿的是构造期缓存的**裸指针**（jit 由主线程持着活引用），
//   输入也只是一块裸内存（双缓冲 + 原子生效端），全程不分配 Godot 对象。
//
// seq 发布协议（防撕裂）：
//   seq 偶数 = 快照稳定，奇数 = 正在写。子线程 fetch_add(1) → 写 led 区 →
//   fetch_add(1)。主线程 s0=load；奇数则重试；读 led；s1=load；s0!=s1 重试。
//   最多重试 2 次，失败返回上一帧缓存（60Hz 下丢一帧无人察觉）。
//
// 生命周期铁律：析构里强制 stop()（running_.exchange(false) → notify → join）。
//   不 join 就析构 = 进程退出时 std::terminate；GDScript 的 _notification 不可靠，
//   所以 stop() 必须在 C++ 侧兜底，GDScript 侧还应显式调一次。
//
// 改图必须 stop() → 重新 compile() → start() 三步串行；运行中改 jit 状态 =
//   读已释放机器码。

class SWCircuitRunner : public RefCounted {
	GDCLASS(SWCircuitRunner, RefCounted)

public:
	SWCircuitRunner();
	~SWCircuitRunner();

	// 启动。p_max_outputs = LED 快照容量（跑起来后不可改，改需 restart）。
	// jit 必须已 compile 成功；失败返回 false（原因见 get_last_error）。
	// 与 SWCircuitJit 一样只支持 Windows x64。
	bool start(const Ref<SWCircuitJit> &p_jit, int32_t p_chunk, int32_t p_gap_us, int32_t p_max_outputs);
	// 停止并 join。可重入；未启动时是 no-op。返回是否为「真的停掉了一个在跑的线程」。
	bool stop();
	bool is_running() const {
		return std::atomic_load_explicit(&running_, std::memory_order_acquire);
	}

	// 主线程每帧调用：走 seq 协议返回稳定快照（拷贝）。失败时返回上一帧缓存。
	PackedByteArray get_led_snapshot();
	// 上一帧快照 + 单调递增的代次（同值不增）。主线程可据此「无变化不刷色」。
	PackedByteArray get_led_snapshot_cached();

	// —— 全状态快照（电路界面接线用） ——
	// 除 LED 外再把镜像状态区前 p_bytes 字节随每个 chunk 一起发布：
	// 主线程用它拿全部 slot 电平与寄存器 last_clk（布局见 SWCircuitJit.get_state_layout）。
	// 缓冲在 start() 里按它分配，所以**必须在 start 之前设置**；运行中改要 stop→改→start。
	void set_snapshot_bytes(int32_t p_bytes);
	int32_t get_snapshot_bytes() const { return snap_bytes_; }
	// 主线程每帧调用：seq 协议保护，与 LED 快照同一发布代次。
	// 未设置快照字节 / 撕裂重试耗尽时返回上一帧缓存（可能是空）。
	PackedByteArray get_state_snapshot();
	int64_t get_snapshot_generation() const {
		return std::atomic_load_explicit(&snap_gen_atomic_, std::memory_order_relaxed);
	}
	// 重试耗尽、只能沿用旧缓存/空快照的次数（诊断撕裂压力）
	int64_t get_snapshot_misses() const {
		return std::atomic_load_explicit(&snap_misses_, std::memory_order_relaxed);
	}

	// 主线程提交输入（布局同 SWCircuitJit::run 的 inputs）。内部双缓冲 + 原子切换，
	// 子线程每次 chunk 开始换端，因此一个 chunk 内输入恒定。
	void submit_inputs(const PackedByteArray &p_inputs);
	int32_t get_input_count() const { return (int32_t)in_cap_; }

	// 频率控制（可在运行中改，均为原子）
	void set_chunk(int32_t p_chunk);
	int32_t get_chunk() const { return std::atomic_load_explicit(&chunk_, std::memory_order_relaxed); }
	void set_gap_us(int32_t p_gap_us);
	int32_t get_gap_us() const { return std::atomic_load_explicit(&gap_us_, std::memory_order_relaxed); }
	void set_max_run_us(int32_t p_us); // 0 = 不限（默认，向后兼容）
	void set_low_priority(bool p_on);

	// 统计
	int64_t get_total_cycles() const {
		return std::atomic_load_explicit(&total_cycles_, std::memory_order_relaxed);
	}
	int64_t get_chunks() const { return std::atomic_load_explicit(&chunks_, std::memory_order_relaxed); }
	double get_cycles_per_sec();   // 最近一拍测量窗口的实跑拍/秒
	int64_t get_last_error_code() const;

	String get_last_error() const { return last_error; }

	// 冻结当前 JIT 状态（= 下一次 run() 从这里起步）。
	// 调用方必须先 stop()：run() 每拍要么整拍跑完、要么还没开始，所以停稳后
	// 状态一定是整数拍边界。返回状态字节（slot/prev/out/state 各区，与
	// SWCircuitJit.get_state() 同一布局），可灌进任何同布局的 SWCircuitJit。
	// ⚠ 读的是**镜像**（子线程真正操作的那块），不是 jit 自己的缓冲：
	//   子线程从不回写 jit 的 COW 缓冲区。
	PackedByteArray freeze_state();

	// 持有中的 JIT（主线程侧只用；子线程只拿它的裸指针）。
	Ref<SWCircuitJit> get_jit() const { return jit_; }
	// 临时接口：镜像整块数据（收尾删除）
	PackedByteArray debug_img_dump() const;


	// —— 同步接口（不启线程即可验证语义，单测里大量使用） ——
	// 主线程分片推进 n 个 clk 周期（走同一套 JIT + 同一输入缓冲），返回实际推进拍数。
	int32_t step_main(int32_t p_cycles, const PackedByteArray &p_inputs);
	// 分片推进 n 个 JIT 相位（1 = 一个半拍，奇数相位不构成完整拍也无所谓——只用于逐半拍对拍）
	int32_t run_phases_sync(int32_t p_phases, const PackedByteArray &p_inputs);
	// 已推进的拍数（step_main 口径，一拍 = 一次 run(1)）
	int64_t get_step_cycles() const { return step_cycles_; }
	void reset_probe();

	static constexpr int32_t MAX_OUTPUTS = 4096;
	static constexpr int32_t DEFAULT_CHUNK = 1000;
	static constexpr int32_t MAX_CHUNK_CYCLES = 100000;

protected:
	static void _bind_methods();

private:
	void _worker();
	void _publish(uint64_t p_gen);
	void _clear_shared();

	// —— 跨线程共享区（裸内存，无 Godot 对象） ——
	mutable std::mutex publish_mtx_;
	mutable std::mutex ctrl_mtx_;
	std::condition_variable cv_;
	std::thread th_;
	std::atomic<bool> running_{ false };
	std::atomic<bool> stop_req_{ false };

	std::atomic<uint32_t> seq_{ 0 };
	std::vector<uint8_t> led_;
	std::atomic<int32_t> led_n_{ 0 };
	int32_t max_out_ = 0;
	// 全状态快照（slot 电平 + 寄存器 lclk）。与 LED 在同一 seq 临界区写入，
	// 所以主线程读到的一份状态与 LED 属于同一拍，不会出现「灯亮着但槽还没翻」。
	std::vector<uint8_t> snap_state_;
	int32_t snap_bytes_ = 0;
	std::atomic<int64_t> gen_{ 0 };

	// 输入双缓冲 + 生效端（子线程读 active 端；主线程写 !active 端，写完置 dirty，
	// 子线程在下一个 chunk 边界才切端）。
	// ⚠ dirty 不能省：以前子线程每个 chunk 都无条件翻转 side，而主线程只提交过一次时，
	//   另一端的旧值（全 0）会被隔一个 chunk 吃一次，输入于是“隔一拍变一次”。
	std::atomic<uint8_t> *in_buf_[2] = { nullptr, nullptr };
	std::atomic<uint8_t> in_active_{ 0 };
	std::atomic<bool> in_dirty_{ false };
	int32_t in_cap_ = 0;

	std::atomic<int32_t> chunk_{ DEFAULT_CHUNK };
	std::atomic<int32_t> gap_us_{ 0 };
	std::atomic<int32_t> max_run_us_{ 0 };
	std::atomic<bool> low_prio_{ false };
	std::atomic<int64_t> total_cycles_{ 0 };
	std::atomic<int64_t> chunks_{ 0 };

	// 子线程镜像（裸内存，代码+数据同基址）；jit_ 仅主线程活引用
	Ref<SWCircuitJit> jit_;
	int64_t img_fn_ = 0;
	uint8_t *img_ = nullptr;
	uint8_t *img_inp_ = nullptr;
	uint8_t *img_out_ = nullptr;
	uint8_t *img_param_ = nullptr;
	int32_t img_out_n_ = 0;
	int32_t img_in_n_ = 0;
	int32_t _img_last_got_ = 0;
	// 子线程侧的输入暂存（镜像 inp 区要写两份，先用栈外的小缓冲收齐生效端数据）
	std::vector<uint8_t> in_scratch_;
	bool _img_alloc();
	void _img_free();
	int32_t _img_step(int32_t p_cycles);
	void _img_write_inputs(const uint8_t *p_src, int32_t p_n);
	void _img_run(int32_t p_cycles);
	int64_t snap_gen_ = -1;
	PackedByteArray cache_;
	std::atomic<int64_t> snap_gen_atomic_{ 0 };
	std::atomic<int64_t> snap_misses_{ 0 };
	mutable std::mutex cache_mtx_;
	std::atomic<int64_t> step_cycles_{ 0 };

	// Hz 测量窗口（只有子线程写，主线程读）
	int64_t win_start_us_ = 0;
	int64_t win_cycles_ = 0;
	std::atomic<int64_t> hz_last_{ 0 };
	std::atomic<int64_t> hz_start_us_{ 0 };

	String last_error;
};

} // namespace godot

#endif // SW_CIRCUIT_RUNNER_H
