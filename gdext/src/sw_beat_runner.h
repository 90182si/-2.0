#ifndef SW_BEAT_RUNNER_H
#define SW_BEAT_RUNNER_H

#include <godot_cpp/classes/ref_counted.hpp>
#include <godot_cpp/variant/array.hpp>
#include <godot_cpp/variant/packed_byte_array.hpp>
#include <godot_cpp/variant/packed_int32_array.hpp>
#include <godot_cpp/variant/packed_int64_array.hpp>

#include "sw_beat_glue.h"

#include <atomic>
#include <condition_variable>
#include <cstdint>
#include <mutex>
#include <thread>
#include <vector>

namespace godot {

// 数据链后台 runner：把 SWBeatGlue 的「一相位整拍」放到子线程一直跑。
//
// 为什么能一直跑：数据链（LED/MCU）的 clk 由本 runner 自走，接口传递（方向链 + p3 推格）
// 全在 SWBeatGlue 的扁平表里，组间没有「外部输入」需要逐拍从主线程注入；主线程每帧只
// poll() 采样最新状态（颜色 / data_out / _lvl 差额），不再逐台读写。
//
// 边界：机器人动作电路**不归它管**——动作位图必须与主线程动作同步，仍走主线程节拍。
//
// 线程安全：
//   * setup / start / stop / dump_planes 只在主线程调；
//   * 子线程只碰 SWBeatGlue 的裸指针表、runner 自持的平面缓冲与成员 vector，不创建任何
//     Godot 对象（与 SWCircuitRunner 同一套约束）；
//   * 快照 = 互斥锁 + 「拍数没变返回空」，主线程 poll 拿的是 Packed 拷贝，无人共享引用。
class SWBeatRunner : public RefCounted {
	GDCLASS(SWBeatRunner, RefCounted)

public:
	SWBeatRunner();
	~SWBeatRunner();

	// 建表：glue 必须已 setup 完毕。planes 布局同 SWBeatGlue::beat 的 planes（9*S 张，
	// 按子电路序）；steadies 每子电路 1 字节。平面拷进 runner 自持缓冲（之后子线程独占）。
	bool setup(const Ref<SWBeatGlue> &p_glue, Array p_planes, PackedByteArray p_steadies);
	bool is_ready() const { return ready_; }

	// 启动/停止。half_us = 半拍时长（微秒）；线程按「高相位 → 低相位」一直跑。
	bool start(int32_t p_half_us);
	bool stop();
	bool is_running() const { return running_.load(std::memory_order_acquire); }

	// 主线程每帧：取快照 [col_idx, col_val, dout_idx, dout_val, dirty, lvl_ent, lvl_link, beats]；
	// 没有新拍（同一拍已读过）返回空 Array。
	// lvl_mask / lvl_all：电平差分（lvl_ent）的观测者过滤。
	//   lvl_all = true（默认）：全量产出（sync 模式 / 测试口径，与旧行为一致）；
	//   lvl_all = false：只有 lvl_mask[台号] != 0 的台才产出电平项 —— 主线程随后
	//   不再逐台维护 _lvl，读取方用 get_ent_lvl 单台回灌兜底。sent 镜像两种模式
	//   都全量推进，切换掩码不会把积压的历史变化补出来。
	//   mask 全 0 时走快速路径：lv_e/lv_l/dirty 三段全量扫描直接跳过（必为空）。
	// need_col：颜色基准。false = 调用方颜色走 GPU 纹理、不读 col 差分 ——
	//   跳过 col 差分构造（sent_col 照旧全量推进，切回 true 不会补发历史色差）。
	Array poll(const PackedByteArray &p_lvl_mask = PackedByteArray(), bool p_lvl_all = true,
			bool p_need_col = true);

	// 最新发布槽里某台的 6 口电平镜像（[clk, data_out, led_out_0..2, led_in]，255 = 未写）。
	// 观测者模式下 _lvl 不逐台回灌，读取方（HUD/面板/时序）用它做单台兜底。
	// 只读 ready 槽、不标 read_slot_：写者永不写 ready 槽（与 dump_led_rgba 同口径）。
	PackedByteArray get_ent_lvl(int32_t p_idx) const;

	// 同步推进 n 拍（测试 / 暂停时用），返回实际拍数。
	int32_t step_sync(int32_t p_beats);

	// 半拍时长（可运行中改）。
	void set_half_us(int32_t p_us) { half_us_.store(p_us, std::memory_order_relaxed); }
	int32_t get_half_us() const { return half_us_.load(std::memory_order_relaxed); }
	int64_t get_beats() const { return beats_.load(std::memory_order_relaxed); }

	// 冻结平面（切回逐台 / 存档）：返回 9*S 张（按子电路序），调用前必须 stop()。
	Array dump_planes() const;

	// LED 颜色纹理全量填充（主线程每帧一次）：把最新快照的每台最终色填进 RGBA 缓冲。
	//   slots   = 台号 → 颜色纹理槽（-1 = 非 LED / 无槽）
	//   palette = 颜色下标 → RGBA 字节（8 色 × 4 字节）
	//   base    = 当前图像缓冲（image.get_data()，槽位线性排列：slot*4 起 4 字节）
	// 返回 [PackedByteArray 新缓冲, int32 实际改变的 texel 数]。changed == 0 时直接回传
	// base（COW 共享，不拷贝）：调用方据此跳过上传 → 静止电路零带宽。
	// 只读最新发布槽：写者永不写 ready 槽，无需标记 read_slot_（与 poll 可同帧先后调）。
	Array dump_led_rgba(const PackedInt32Array &p_slots, const PackedByteArray &p_palette,
			const PackedByteArray &p_base);

protected:
	static void _bind_methods();

private:
	void _worker();
	bool _run_phase(bool p_high);
	void _publish();

	Ref<SWBeatGlue> glue_;
	int32_t sub_count_ = 0;
	std::vector<std::vector<int64_t>> buf64_; // S*6 张
	std::vector<std::vector<uint8_t>> buf8_;  // S*3 张
	std::vector<uint8_t> steady_;
	std::vector<int64_t *> p64_;
	std::vector<uint8_t *> p8_;
	bool ready_ = false;

	// 快照：只装「自上次发布以来变了的东西」—— 主线程只处理变化台，不再逐台扫。
	// 三缓冲 + 两个原子槽位：写者写完一个槽再发布，读者标记自己正在读的槽，
	// 写者绕开它。全程无锁；读者慢（跳拍）也只是拿到更新的一拍，不会撕裂。
	struct Snap {
		std::vector<int32_t> col_full; // 全台最终色镜像（差分由读者 poll 里做）
		std::vector<uint8_t> dout_full;
		std::vector<int32_t> dirty;    // 本相位要补时序样本的台
		std::vector<uint8_t> ent_lvl;  // 全量电平镜像（差分基准由读者自己维护）
		std::vector<uint8_t> dlvl;
		int64_t beat = -1;
	};
	Snap snaps_[3];
	std::atomic<int32_t> ready_slot_{ -1 }; // 最近发布完成的槽
	std::atomic<int32_t> read_slot_{ -1 };  // 读者正在读的槽（写者绕开）
	int64_t snap_beat_ = -1;
	// 上次**已送达主线程**的语义镜像：只有 poll 读写。
	// 不能拿「上一拍」做基准：主线程一帧可能跨多拍，中间拍的 _lvl 变化不能丢。
	std::vector<uint8_t> sent_ent_lvl_;
	std::vector<uint8_t> sent_dlvl_;
	// 颜色 / data_out 同理：差分基准必须是「已送达」，否则跨多拍时中间拍的变化会被折叠
	// （第 4 拍变 0、第 5 拍又变回旧值时，若拿「上一拍」做基准，主线程只能看到最后一拍的差分）。
	std::vector<int32_t> sent_col_;
	std::vector<uint8_t> sent_dout_;
	// 高相位的全台颜色：低相位只给脏台补色（其余填 -1），发布时以这份为底，
	// 否则一拍低相位就会把本拍刚算出的颜色整体抹掉（颜色滞后一拍）。
	std::vector<int32_t> hi_col_;

	std::atomic<int64_t> beats_{ 0 };
	std::atomic<int32_t> half_us_{ 20000 };
	std::atomic<bool> running_{ false };
	std::atomic<bool> stop_req_{ false };
	std::thread th_;
	std::mutex ctrl_mtx_;
	std::condition_variable cv_;
	// 相位锁：子线程跑一拍期间持有；主线程 dump_planes（帧末读共享内存）要等这一拍
	// 跑完再拷。一拍只有几微秒，主线程最多阻塞一相位。
	mutable std::mutex beat_mtx_;
};

} // namespace godot

#endif // SW_BEAT_RUNNER_H