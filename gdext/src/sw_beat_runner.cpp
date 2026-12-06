// 数据链后台 runner。接口与语义见同名 .h。
#include "sw_beat_runner.h"

#include <godot_cpp/core/class_db.hpp>

#include <chrono>
#include <cstring>
#include <limits>

#if defined(_MSC_VER)
#include <intrin.h>
#define SW_CPU_RELAX() _mm_pause()
#elif defined(__GNUC__) || defined(__clang__)
#define SW_CPU_RELAX() __builtin_ia32_pause()
#else
#define SW_CPU_RELAX() std::this_thread::yield()
#endif

using namespace godot;

namespace {
int64_t _now_us() {
	return (int64_t)std::chrono::duration_cast<std::chrono::microseconds>(
				   std::chrono::steady_clock::now().time_since_epoch())
			.count();
}
} // namespace

void SWBeatRunner::_bind_methods() {
	ClassDB::bind_method(D_METHOD("setup", "glue", "planes", "steadies"), &SWBeatRunner::setup);
	ClassDB::bind_method(D_METHOD("is_ready"), &SWBeatRunner::is_ready);
	ClassDB::bind_method(D_METHOD("start", "half_us"), &SWBeatRunner::start);
	ClassDB::bind_method(D_METHOD("stop"), &SWBeatRunner::stop);
	ClassDB::bind_method(D_METHOD("is_running"), &SWBeatRunner::is_running);
	ClassDB::bind_method(D_METHOD("poll", "lvl_mask", "lvl_all", "need_col"), &SWBeatRunner::poll,
			DEFVAL(PackedByteArray()), DEFVAL(true), DEFVAL(true));
	ClassDB::bind_method(D_METHOD("get_ent_lvl", "ent_idx"), &SWBeatRunner::get_ent_lvl);
	ClassDB::bind_method(D_METHOD("step_sync", "beats"), &SWBeatRunner::step_sync);
	ClassDB::bind_method(D_METHOD("set_half_us", "us"), &SWBeatRunner::set_half_us);
	ClassDB::bind_method(D_METHOD("get_half_us"), &SWBeatRunner::get_half_us);
	ClassDB::bind_method(D_METHOD("get_beats"), &SWBeatRunner::get_beats);
	ClassDB::bind_method(D_METHOD("dump_planes"), &SWBeatRunner::dump_planes);
	ClassDB::bind_method(D_METHOD("dump_led_rgba", "slots", "palette", "base"),
			&SWBeatRunner::dump_led_rgba);
}

SWBeatRunner::SWBeatRunner() {}

SWBeatRunner::~SWBeatRunner() {
	// 铁律：析构必须先 join，否则进程退出时 std::terminate
	stop();
}

bool SWBeatRunner::setup(const Ref<SWBeatGlue> &p_glue, Array p_planes, PackedByteArray p_steadies) {
	stop();
	ready_ = false;
	if (!p_glue.is_valid() || !p_glue->is_ready()) {
		return false;
	}
	const Array layout = p_glue->get_sub_layout(); // [words, slots, regs] × S
	const int32_t S = (int32_t)layout.size() / 3;
	if (S <= 0 || p_planes.size() < (int64_t)S * 9) {
		return false;
	}
	glue_ = p_glue;
	sub_count_ = S;
	buf64_.assign((size_t)S * 6, std::vector<int64_t>());
	buf8_.assign((size_t)S * 3, std::vector<uint8_t>());
	steady_.assign((size_t)S, 0);
	for (int32_t i = 0; i < S; ++i) {
		const int32_t w = int32_t(layout[i * 3 + 0]);
		const int32_t slots = int32_t(layout[i * 3 + 1]);
		const int32_t regs = int32_t(layout[i * 3 + 2]);
		if (w <= 0 || slots <= 0) {
			return false;
		}
		const size_t scw = (size_t)slots * (size_t)w;
		const size_t rnw = (size_t)regs * (size_t)w;
		buf64_[(size_t)i * 6 + 0].assign(scw, 0);
		for (int32_t j = 1; j <= 4; ++j) {
			buf64_[(size_t)i * 6 + (size_t)j].assign(rnw, 0);
		}
		buf64_[(size_t)i * 6 + 5].assign(scw, 0);
		for (int32_t j = 0; j < 3; ++j) {
			buf8_[(size_t)i * 3 + (size_t)j].assign((size_t)w, 0);
		}
		// 源平面拷进自持缓冲（平面所有权从此归 runner，子线程独占）
		for (int32_t j = 0; j < 6; ++j) {
			const PackedInt64Array src = PackedInt64Array(p_planes[(int64_t)i * 9 + j]);
			std::vector<int64_t> &dst = buf64_[(size_t)i * 6 + (size_t)j];
			const int64_t n = (int64_t)src.size();
			if (n <= 0) {
				continue;
			}
			const int64_t take = n < (int64_t)dst.size() ? n : (int64_t)dst.size();
			memcpy(dst.data(), src.ptr(), (size_t)take * sizeof(int64_t));
		}
		for (int32_t j = 0; j < 3; ++j) {
			const PackedByteArray src = PackedByteArray(p_planes[(int64_t)i * 9 + 6 + j]);
			std::vector<uint8_t> &dst = buf8_[(size_t)i * 3 + (size_t)j];
			const int64_t n = (int64_t)src.size();
			if (n <= 0) {
				continue;
			}
			const int64_t take = n < (int64_t)dst.size() ? n : (int64_t)dst.size();
			memcpy(dst.data(), src.ptr(), (size_t)take);
		}
	}
	p64_.assign((size_t)S * 6, nullptr);
	p8_.assign((size_t)S * 3, nullptr);
	for (size_t k = 0; k < buf64_.size(); ++k) {
		p64_[k] = buf64_[k].empty() ? nullptr : buf64_[k].data();
	}
	for (size_t k = 0; k < buf8_.size(); ++k) {
		p8_[k] = buf8_[k].empty() ? nullptr : buf8_[k].data();
	}
	const int32_t sn = p_steadies.size();
	for (int32_t i = 0; i < S && i < sn; ++i) {
		steady_[(size_t)i] = p_steadies[i];
	}
	// 快照槽复位：sent_* 清空 → 首次 poll 全量送达
	for (int32_t i = 0; i < 3; ++i) {
		snaps_[i].col_full.clear();
		snaps_[i].dout_full.clear();
		snaps_[i].dirty.clear();
		snaps_[i].ent_lvl.clear();
		snaps_[i].dlvl.clear();
		snaps_[i].beat = -1;
	}
	ready_slot_.store(-1, std::memory_order_relaxed);
	read_slot_.store(-1, std::memory_order_relaxed);
	sent_col_.clear();
	sent_dout_.clear();
	// 起点镜像 = 建表初值（_io_full_read_lvl0 已把 slot._lvl 灌进 ent_lvl）：
	// 首帧不该把全部口当「刚变」重写一遍。
	sent_ent_lvl_.assign(p_glue->ent_lvl_ref().begin(), p_glue->ent_lvl_ref().end());
	sent_dlvl_.assign(p_glue->dlvl_ref().begin(), p_glue->dlvl_ref().end());
	hi_col_.assign((size_t)p_glue->get_ent_count(), -1);
	snap_beat_ = -1;
	beats_.store(0, std::memory_order_relaxed);
	ready_ = true;
	return true;
}

bool SWBeatRunner::start(int32_t p_half_us) {
	if (!ready_) {
		return false;
	}
	if (running_.load(std::memory_order_acquire)) {
		return true;
	}
	if (th_.joinable()) {
		th_.join();
	}
	half_us_.store(p_half_us > 0 ? p_half_us : 20000, std::memory_order_relaxed);
	stop_req_.store(false, std::memory_order_release);
	running_.store(true, std::memory_order_release);
	th_ = std::thread(&SWBeatRunner::_worker, this);
	return true;
}

bool SWBeatRunner::stop() {
	const bool had = th_.joinable();
	if (had) {
		stop_req_.store(true, std::memory_order_release);
		running_.store(false, std::memory_order_release);
		{
			std::lock_guard<std::mutex> lk(ctrl_mtx_);
			cv_.notify_all();
		}
		th_.join();
	} else {
		running_.store(false, std::memory_order_release);
	}
	stop_req_.store(false, std::memory_order_release);
	return had;
}

bool SWBeatRunner::_run_phase(bool p_high) {
	if (!glue_.is_valid()) {
		return false;
	}
	// 相位锁：与主线程 dump_planes 互斥。求值期间不让别人读到半拍的平面。
	std::lock_guard<std::mutex> lk(beat_mtx_);
	const bool ok = glue_->beat_raw(p_high ? 1 : 0, p_high, p64_, p8_, steady_.data());
	if (ok && p_high) {
		// 颜色只有高相位才全台重读；低相位只给脏台补色、其余填 -1。
		// 这里把高相位那份留作底，发布时与低相位的脏台补色合并。
		hi_col_.assign(glue_->col_ref().begin(), glue_->col_ref().end());
	}
	return ok;
}

void SWBeatRunner::_publish() {
	if (!glue_.is_valid()) {
		return;
	}
	const std::vector<int32_t> &c = glue_->col_ref();
	const std::vector<uint8_t> &d = glue_->dout_ref();
	const std::vector<int32_t> &di = glue_->dirty_ref();
	// 选槽：写「发布槽的下一格」；读者正在读它就被占用，换下一格。
	// 读者只读 ready_slot_，所以正常情况下写者不会撞上它。
	const int32_t rdy = ready_slot_.load(std::memory_order_relaxed);
	int32_t slot = (rdy + 1) % 3;
	if (slot == read_slot_.load(std::memory_order_acquire)) {
		slot = (slot + 1) % 3;
	}
	Snap &s = snaps_[slot];
	// 全台最终色：低相位带 -1（非脏台），用高相位那份补上；脏台的低相位值是最终色，优先。
	s.col_full.resize(c.size());
	for (size_t i = 0; i < c.size(); ++i) {
		s.col_full[i] = (c[i] >= 0 || i >= hi_col_.size()) ? c[i] : hi_col_[i];
	}
	s.dout_full.assign(d.begin(), d.end());
	s.dirty.assign(di.begin(), di.end());
	// 全量电平镜像：差分（与上次已送达比较）由读者 poll 里算 ——
	// 这样写者除了自己的差分基准外不碰任何共享可变状态，快照槽可以无锁交接。
	s.ent_lvl.assign(glue_->ent_lvl_ref().begin(), glue_->ent_lvl_ref().end());
	s.dlvl.assign(glue_->dlvl_ref().begin(), glue_->dlvl_ref().end());
	s.beat = beats_.load(std::memory_order_relaxed);
	ready_slot_.store(slot, std::memory_order_release);
}

int32_t SWBeatRunner::step_sync(int32_t p_beats) {
	if (!ready_ || p_beats <= 0) {
		return 0;
	}
	int32_t n = 0;
	for (int32_t i = 0; i < p_beats; ++i) {
		if (!_run_phase(true)) {
			break;
		}
		if (!_run_phase(false)) {
			break;
		}
		beats_.fetch_add(1, std::memory_order_relaxed);
		_publish();
		++n;
	}
	return n;
}

void SWBeatRunner::_worker() {
	// 节拍精度：Windows 上 cv_.wait_for 的实际睡眠粒度是 ~0.5-1ms（定时器 tick + 调度延迟），
	// 周期小于该粒度时每拍都被吞掉一截——实测 runner 拍率被死压在 ~1.6kHz，滑条再往上调
	// 也只是「限速 ×N」。对策：混合等待——先粗睡到目标前 spin_us，最后一段自旋收尾，
	// 把唤醒误差压到 µs 级。自旋窗口按实测「cv 超睡量」自适应放宽（宁宽勿窄：窄了就退化
	// 成超时降速），上限 2.5ms，避免某个异常值永久拖高占用。
	int64_t spin_us = 600;
	const int64_t spin_min_room = 600; // 粗睡请求至少这么多，太短的请求在粒度面前纯浪费
	const int64_t spin_max = 2500;
	int64_t t_beat = _now_us(); // 本拍起点：下一拍目标 = t_beat + period
	while (!stop_req_.load(std::memory_order_acquire)) {
		// ---- 节拍等待：睡/自旋到 t_beat + period（周期可被 set_half_us 中途改小，逐轮重算）----
		for (;;) {
			if (stop_req_.load(std::memory_order_acquire)) {
				running_.store(false, std::memory_order_release);
				return;
			}
			const int64_t period = (int64_t)half_us_.load(std::memory_order_relaxed) * 2;
			const int64_t remain = (t_beat + period) - _now_us();
			if (remain <= 0) {
				break; // 到点；已落后（exec 超过周期）则直接连拍，不做补偿性追赶
			}
			if (remain > spin_us + spin_min_room) {
				// 粗睡：留出 spin_us 做末尾自旋
				const int64_t sleep_us = remain - spin_us;
				const int64_t wake_target = _now_us() + sleep_us;
				std::unique_lock<std::mutex> lk(ctrl_mtx_);
				cv_.wait_for(lk, std::chrono::microseconds(sleep_us),
						[this]() { return stop_req_.load(std::memory_order_acquire); });
				// 实测超睡量 → 自适应放宽自旋窗口（只增不减，防震荡）
				const int64_t overslept = _now_us() - wake_target;
				if (overslept > 0) {
					const int64_t want = overslept + 200;
					if (want > spin_us) {
						spin_us = want > spin_max ? spin_max : want;
					}
				}
			} else {
				// 自旋收尾：用 pause 纯占核，不用 yield——yield 会让出调度，被切走一次就是几十 µs，
				// 高 clk（周期接近 exec 成本）时会把拍率拽下来。
				SW_CPU_RELAX();
			}
		}
		// ---- 跑一拍 ----
		const int64_t t0 = _now_us();
		if (!_run_phase(true)) {
			break;
		}
		if (!_run_phase(false)) {
			break;
		}
		beats_.fetch_add(1, std::memory_order_relaxed);
		_publish();
		// 下一拍基准：正常从本拍起点按周期推进；exec 已超周期则从此刻重新起算（不追赶）
		const int64_t period_after = (int64_t)half_us_.load(std::memory_order_relaxed) * 2;
		const int64_t t_now = _now_us();
		t_beat = (t0 + period_after > t_now) ? t0 : t_now;
	}
	running_.store(false, std::memory_order_release);
}

Array SWBeatRunner::poll(const PackedByteArray &p_lvl_mask, bool p_lvl_all, bool p_need_col) {
	Array out;
	if (!ready_) {
		return out;
	}
	// 无锁取快照：读 ready_slot_ 拿最新发布槽，并标记「正在读」让写者绕开。
	// 三槽轮转下写者永远写「发布槽 +1」，和正在读的槽至少隔一格。
	const int32_t slot = ready_slot_.load(std::memory_order_acquire);
	if (slot < 0) {
		return out;
	}
	Snap &s = snaps_[slot];
	if (s.beat < 0 || s.beat == snap_beat_) {
		return out;
	}
	read_slot_.store(slot, std::memory_order_release);
	snap_beat_ = s.beat;
	out.resize(8);
	// 观测掩码全 0：没人看电平 → lv_e/lv_l/dirty 必为空，跳过三段全量扫描
	// （台数×6 口 ×2 遍是全链路最贵的扫描）。sent_* 仍全量推进（见下）。
	bool any_watch = p_lvl_all;
	if (!p_lvl_all) {
		const int64_t mask_n = p_lvl_mask.size();
		for (int64_t mi = 0; mi < mask_n; ++mi) {
			if (p_lvl_mask[mi] != 0) {
				any_watch = true;
				break;
			}
		}
	}
	// 颜色 / data_out 差分：当前全量镜像 vs 上次**已送达**（读者私有基准，跨多拍不丢）。
	// 差分在 C++ 里算（O(台数) 整数比较，~µs），主线程只拿到变化清单。
	// need_col=false（颜色走 GPU 纹理）时 col 差分没人读，整段跳过构造。
	PackedInt32Array col_idx;
	PackedInt32Array col_val;
	if (p_need_col) {
		const std::vector<int32_t> &cf = s.col_full;
		int32_t cnt = 0;
		for (size_t i = 0; i < cf.size(); ++i) {
			if (i >= sent_col_.size() || sent_col_[i] != cf[i]) {
				++cnt;
			}
		}
		col_idx.resize((int64_t)cnt);
		col_val.resize((int64_t)cnt);
		if (cnt > 0) {
			int32_t *wi = col_idx.ptrw();
			int32_t *wv = col_val.ptrw();
			int32_t k = 0;
			for (size_t i = 0; i < cf.size(); ++i) {
				if (i >= sent_col_.size() || sent_col_[i] != cf[i]) {
					wi[k] = (int32_t)i;
					wv[k] = cf[i];
					++k;
				}
			}
		}
	}
	PackedInt32Array dout_idx;
	PackedByteArray dout_val;
	{
		const std::vector<uint8_t> &df = s.dout_full;
		int32_t cnt = 0;
		for (size_t i = 0; i < df.size(); ++i) {
			if (i >= sent_dout_.size() || sent_dout_[i] != df[i]) {
				++cnt;
			}
		}
		dout_idx.resize((int64_t)cnt);
		dout_val.resize((int64_t)cnt);
		if (cnt > 0) {
			int32_t *wi = dout_idx.ptrw();
			uint8_t *wv = dout_val.ptrw();
			int32_t k = 0;
			for (size_t i = 0; i < df.size(); ++i) {
				if (i >= sent_dout_.size() || sent_dout_[i] != df[i]) {
					wi[k] = (int32_t)i;
					wv[k] = df[i];
					++k;
				}
			}
		}
	}
	PackedInt32Array dirty;
	if (any_watch) {
		// 观测者过滤（与 lvl 同掩码）：dirty 只用于主线程补时序样本，非观测台
		// 拉过去也会被 trace_active 判掉，不如在 C++ 里直接滤掉（省逐项跨语言搬运）。
		const int64_t mask_n = p_lvl_mask.size();
		int32_t cnt = 0;
		for (size_t i = 0; i < s.dirty.size(); ++i) {
			const int32_t ti = s.dirty[i];
			if (!p_lvl_all && (ti < 0 || ti >= mask_n || p_lvl_mask[ti] == 0)) {
				continue;
			}
			++cnt;
		}
		dirty.resize((int64_t)cnt);
		if (cnt > 0) {
			int32_t *w = dirty.ptrw();
			int32_t k = 0;
			for (size_t i = 0; i < s.dirty.size(); ++i) {
				const int32_t ti = s.dirty[i];
				if (!p_lvl_all && (ti < 0 || ti >= mask_n || p_lvl_mask[ti] == 0)) {
					continue;
				}
				w[k++] = ti;
			}
		}
	}
	// 电平差分：当前完整镜像 vs 上次**已送达**的镜像（读者私有基准）。
	// 为什么不用 glues 内部的 lvl_log_*：那份每相位清一次，主线程一帧跨多拍时
	// 中间相位的变化会被后一相位覆盖（高相位更新的 led_in / 方向口会丢）。
	const std::vector<uint8_t> &el = s.ent_lvl;
	const std::vector<uint8_t> &dl = s.dlvl;
	PackedInt32Array lv_e;
	if (any_watch) {
		// 观测者过滤：lvl_all = false 时只产出掩码台的项（主线程只维护 trace 台的 _lvl）。
		// sent 镜像照旧全量推进：掩码变来变去不会把历史积压的变化补发一遍。
		const int64_t mask_n = p_lvl_mask.size();
		int32_t cnt = 0;
		for (size_t i = 0; i < el.size(); ++i) {
			if (i >= sent_ent_lvl_.size() || sent_ent_lvl_[i] != el[i]) {
				if (!p_lvl_all) {
					const int64_t ti = (int64_t)i / 6;
					if (ti >= mask_n || p_lvl_mask[ti] == 0) {
						continue;
					}
				}
				++cnt;
			}
		}
		lv_e.resize((int64_t)cnt * 2);
		if (cnt > 0) {
			int32_t *w = lv_e.ptrw();
			int32_t k = 0;
			for (size_t i = 0; i < el.size(); ++i) {
				if (i >= sent_ent_lvl_.size() || sent_ent_lvl_[i] != el[i]) {
					if (!p_lvl_all) {
						const int64_t ti = (int64_t)i / 6;
						if (ti >= mask_n || p_lvl_mask[ti] == 0) {
							continue;
						}
					}
					w[k++] = (int32_t)i;
					w[k++] = (int32_t)el[i];
				}
			}
		}
	}
	PackedInt32Array lv_l;
	if (any_watch) {
		// 观测者过滤（同 lv_e）：lv_l 写的是**接收方**的方向输入口 _lvl。runner live 时
		// 全台都是批量台，方向口读取（read_input_level / _trace_level）全走组平面，
		// 这段回灌主线程没有读者；不过滤等于每帧白写数千条 GDScript 字典。
		// 接收台号用 glue 的 drent（建表时定型，跑动中不变）；sent 镜像照旧全量推进。
		const std::vector<int32_t> &dent = glue_->drent_ref();
		const int64_t mask_n = p_lvl_mask.size();
		int32_t cnt = 0;
		for (size_t i = 0; i < dl.size(); ++i) {
			if (i >= sent_dlvl_.size() || sent_dlvl_[i] != dl[i]) {
				if (!p_lvl_all) {
					const int32_t ti = (i < dent.size()) ? dent[i] : -1;
					if (ti < 0 || ti >= mask_n || p_lvl_mask[ti] == 0) {
						continue;
					}
				}
				++cnt;
			}
		}
		lv_l.resize((int64_t)cnt * 2);
		if (cnt > 0) {
			int32_t *w = lv_l.ptrw();
			int32_t k = 0;
			for (size_t i = 0; i < dl.size(); ++i) {
				if (i >= sent_dlvl_.size() || sent_dlvl_[i] != dl[i]) {
					if (!p_lvl_all) {
						const int32_t ti = (i < dent.size()) ? dent[i] : -1;
						if (ti < 0 || ti >= mask_n || p_lvl_mask[ti] == 0) {
							continue;
						}
					}
					w[k++] = (int32_t)i;
					w[k++] = (int32_t)dl[i];
				}
			}
		}
	}
	// 记为已送达：下次差分拿这份做基准，中间拍的变化不会重复也不会丢
	sent_ent_lvl_.assign(el.begin(), el.end());
	sent_dlvl_.assign(dl.begin(), dl.end());
	sent_col_.assign(s.col_full.begin(), s.col_full.end());
	sent_dout_.assign(s.dout_full.begin(), s.dout_full.end());
	out[0] = col_idx;
	out[1] = col_val;
	out[2] = dout_idx;
	out[3] = dout_val;
	out[4] = dirty;
	out[5] = lv_e;
	out[6] = lv_l;
	out[7] = s.beat;
	read_slot_.store(-1, std::memory_order_release);
	return out;
}

// 单台 6 口电平镜像：观测者模式下主线程不再逐台回灌 _lvl，读取方（HUD 面板/
// read_input_level/时序补样本）在真正要读时按台补一次。只读 ready 槽不标记
// read_slot_：写者永不写 ready 槽，与 poll 可同帧先后调。
PackedByteArray SWBeatRunner::get_ent_lvl(int32_t p_idx) const {
	PackedByteArray out;
	if (!ready_ || p_idx < 0) {
		return out;
	}
	const int32_t slot = ready_slot_.load(std::memory_order_acquire);
	if (slot < 0) {
		return out;
	}
	const std::vector<uint8_t> &el = snaps_[slot].ent_lvl;
	const size_t o = (size_t)p_idx * 6;
	if (o + 6 > el.size()) {
		return out;
	}
	out.resize(6);
	memcpy(out.ptrw(), el.data() + o, 6);
	return out;
}


Array SWBeatRunner::dump_planes() const {
	Array out;
	const int32_t S = sub_count_;
	if (S <= 0) {
		return out;
	}
	// 帧末读共享内存：等子线程当前这一相位跑完再拷（跑动中读半拍平面会读到撕裂的寄存器/组合值）
	std::lock_guard<std::mutex> lk(beat_mtx_);
	out.resize((int64_t)S * 9);
	for (int32_t i = 0; i < S; ++i) {
		for (int32_t j = 0; j < 6; ++j) {
			const std::vector<int64_t> &src = buf64_[(size_t)i * 6 + (size_t)j];
			PackedInt64Array a;
			a.resize((int64_t)src.size());
			if (!src.empty()) {
				memcpy(a.ptrw(), src.data(), src.size() * sizeof(int64_t));
			}
			out[(int64_t)i * 9 + j] = a;
		}
		for (int32_t j = 0; j < 3; ++j) {
			const std::vector<uint8_t> &src = buf8_[(size_t)i * 3 + (size_t)j];
			PackedByteArray a;
			a.resize((int64_t)src.size());
			if (!src.empty()) {
				memcpy(a.ptrw(), src.data(), src.size());
			}
			out[(int64_t)i * 9 + 6 + j] = a;
		}
	}
	return out;
}

Array SWBeatRunner::dump_led_rgba(const PackedInt32Array &p_slots, const PackedByteArray &p_palette,
		const PackedByteArray &p_base) {
	// 返回值：[缓冲, 改变数]；什么都没变时缓冲与 base 同引用（changed == 0 让调用方跳过上传）
	Array res;
	res.resize(2);
	res[1] = 0;
	if (!ready_ || p_palette.size() < 4) {
		res[0] = p_base;
		return res;
	}
	// 只读最新发布槽：写者只写「发布槽 +1」，永不写 ready 槽，无需标记 read_slot_。
	const int32_t slot = ready_slot_.load(std::memory_order_acquire);
	if (slot < 0) {
		res[0] = p_base;
		return res;
	}
	const std::vector<int32_t> &cf = snaps_[slot].col_full;
	const int32_t n_ent = (int32_t)cf.size();
	const int32_t n_slot = p_slots.size();
	const int32_t n_ent_use = n_ent < n_slot ? n_ent : n_slot;
	const int32_t n_pal = (int32_t)p_palette.size() / 4;
	const int32_t n_bytes = (int32_t)p_base.size();
	if (n_ent_use <= 0 || n_bytes < 4) {
		res[0] = p_base;
		return res;
	}
	const uint8_t *pal = p_palette.ptr();
	const uint8_t *base = p_base.ptr();
	const int32_t *slots = p_slots.ptr();
	// 第一遍只数：与 base 相同就什么也不做（静止电路零拷贝零上传）。
	int32_t changed = 0;
	for (int32_t i = 0; i < n_ent_use; ++i) {
		const int32_t sl = slots[i];
		const int32_t ci = cf[i];
		if (sl < 0 || ci < 0 || ci >= n_pal) {
			continue;
		}
		const int32_t o = sl * 4;
		if (o + 3 >= n_bytes) {
			continue;
		}
		const uint8_t *p = pal + ci * 4;
		if (base[o] != p[0] || base[o + 1] != p[1] || base[o + 2] != p[2] || base[o + 3] != p[3]) {
			++changed;
		}
	}
	if (changed <= 0) {
		res[0] = p_base;
		return res;
	}
	// 第二遍真写：PackedByteArray 是 COW，ptrw 在这里才真正拷贝一次。
	PackedByteArray buf = p_base;
	uint8_t *w = buf.ptrw();
	for (int32_t i = 0; i < n_ent_use; ++i) {
		const int32_t sl = slots[i];
		const int32_t ci = cf[i];
		if (sl < 0 || ci < 0 || ci >= n_pal) {
			continue;
		}
		const int32_t o = sl * 4;
		if (o + 3 >= n_bytes) {
			continue;
		}
		const uint8_t *p = pal + ci * 4;
		w[o] = p[0];
		w[o + 1] = p[1];
		w[o + 2] = p[2];
		w[o + 3] = p[3];
	}
	res[0] = buf;
	res[1] = changed;
	return res;
}