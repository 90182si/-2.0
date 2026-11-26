#include "sw_robot_beat.h"

#include "sw_expr_eval.h"

#include <godot_cpp/core/class_db.hpp>
#include <godot_cpp/core/memory.hpp>

#include <algorithm>
#include <cstring>

// 把 Variant 里的包变体显式转成 std::vector<int32_t>。
// 显式构造 PackedInt32Array 而不是依赖隐式转换：见 SWExprEval::upload 的注释
// （某些 godot-cpp 版本上隐式转换会在后续调用时崩溃）。
static void copy_in(std::vector<int32_t> &p_dst, const PackedInt32Array &p_src) {
	const int32_t n = p_src.size();
	p_dst.resize((size_t)std::max(n, 0));
	if (n <= 0) {
		return;
	}
	const int32_t *p = p_src.ptr();
	std::memcpy(p_dst.data(), p, (size_t)n * sizeof(int32_t));
}

void SWRobotBeat::_flush_sources() {
	if (expr.is_null()) {
		return;
	}
	const int32_t vn = (int32_t)expr->values.size();
	int32_t *v = expr->values.data();
	const int32_t n = (int32_t)in_slot.size();
	const int32_t sn = (int32_t)src.size();
	for (int32_t i = 0; i < n && i < sn; i++) {
		const int32_t s = in_slot[(size_t)i];
		if (s >= 0 && s < vn) {
			v[s] = src[(size_t)i];
		}
	}
}

bool SWRobotBeat::setup(const Array &p_tables) {
	ready = false;
	if (p_tables.size() < 10) {
		ERR_PRINT("SWRobotBeat.setup: tables 至少需要 10 项");
		return false;
	}
	// tables[0] 是已有的 SWExprEval（SWLogicRuntime.expr.native_eval）。
	// 共用同一个实例而不是自己再建一份：寄存器锁存与值缓冲都在它内部，
	// 两边共用就天然一致，不需要每拍或每变更后做一次同步（也就不会走叉）。
	Ref<SWExprEval> given = Ref<SWExprEval>(Object::cast_to<SWExprEval>(static_cast<Object *>(p_tables[0])));
	if (given.is_null()) {
		ERR_PRINT("SWRobotBeat.setup: tables[0] 必须是已 upload 的 SWExprEval");
		return false;
	}
	expr = given;
	copy_in(in_slot, PackedInt32Array(p_tables[1]));
	const PackedInt32Array init = PackedInt32Array(p_tables[2]);
	src.assign(in_slot.size(), 0);
	for (size_t i = 0; i < src.size() && (int32_t)i < init.size(); i++) {
		src[i] = init[(int32_t)i];
	}
	clk_src = (int32_t)p_tables[3];
	copy_in(sig_off, PackedInt32Array(p_tables[4]));
	copy_in(sig_flat, PackedInt32Array(p_tables[5]));
	copy_in(res_src, PackedInt32Array(p_tables[6]));
	copy_in(act_off, PackedInt32Array(p_tables[7]));
	copy_in(act_flat, PackedInt32Array(p_tables[8]));
	slot_count = (int32_t)p_tables[9];
	if (slot_count < 0) {
		slot_count = 0;
	}
	// values 的长度由 SWExprEval::set_values 决定；刚 upload 完可能还是空的
	if ((int32_t)expr->values.size() < slot_count) {
		expr->values.resize((size_t)slot_count, 0);
	}
	_flush_sources();
	ready = true;
	return true;
}

int32_t SWRobotBeat::read_sig_dir() const {
	if (!ready || expr.is_null()) {
		return 0;
	}
	const std::vector<int32_t> &v = expr->values;
	const int32_t vn = (int32_t)v.size();
	const int32_t n = (int32_t)sig_off.size() - 1;
	int32_t dir = 0;
	for (int32_t i = 0; i < n; i++) {
		const int32_t from = sig_off[(size_t)i];
		const int32_t to = sig_off[(size_t)i + 1];
		for (int32_t k = from; k < to; k++) {
			const int32_t s = sig_flat[(size_t)k];
			if (s >= 0 && s < vn && v[(size_t)s] != 0) {
				// 编号小的在左：sig_0 权重最高
				dir |= 1 << (n - 1 - i);
				break;
			}
		}
	}
	return dir;
}

int32_t SWRobotBeat::read_action_mask() const {
	if (!ready || expr.is_null()) {
		return 0;
	}
	const std::vector<int32_t> &v = expr->values;
	const int32_t vn = (int32_t)v.size();
	const int32_t n = (int32_t)act_off.size() - 1;
	int32_t m = 0;
	for (int32_t i = 0; i < n; i++) {
		const int32_t from = act_off[(size_t)i];
		const int32_t to = act_off[(size_t)i + 1];
		for (int32_t k = from; k < to; k++) {
			const int32_t s = act_flat[(size_t)k];
			if (s >= 0 && s < vn && v[(size_t)s] != 0) {
				m |= 1 << i;
				break;
			}
		}
	}
	return m;
}

int32_t SWRobotBeat::step_high(int32_t p_code) {
	if (!ready || expr.is_null()) {
		return 0;
	}
	// 1) 8 位检测码 -> detect_res_i 的源电平（编号小的在左 = 高位）
	const int32_t rn = (int32_t)res_src.size();
	const int32_t sn = (int32_t)src.size();
	for (int32_t i = 0; i < rn; i++) {
		const int32_t si = res_src[(size_t)i];
		if (si >= 0 && si < sn) {
			src[(size_t)si] = (p_code >> (rn - 1 - i)) & 1;
		}
	}
	const bool has_clk = (clk_src >= 0 && clk_src < sn);
	// 2) 低相位：clk = 0 → 摊源 + tick（与 set_input("clk",0) 后 tick_fast 同口径）
	if (has_clk) {
		src[(size_t)clk_src] = 0;
	}
	_flush_sources();
	expr->tick_once();
	// 3) 高相位：clk = 1 → 摊源 + tick（这才是上升沿，寄存器在这里锁存）
	if (has_clk) {
		src[(size_t)clk_src] = 1;
	}
	_flush_sources();
	expr->tick_once();
	// 4) 动作位图（读的是高相位 tick 之后的稳定输出）
	return read_action_mask();
}

void SWRobotBeat::step_low() {
	if (!ready || expr.is_null()) {
		return;
	}
	if (clk_src >= 0 && clk_src < (int32_t)src.size()) {
		src[(size_t)clk_src] = 0;
		_flush_sources();
	}
}

void SWRobotBeat::init_reg_state(const PackedInt32Array &p_q, const PackedInt32Array &p_last_clk) {
	if (expr.is_null()) {
		return;
	}
	expr->set_lock_state(p_q, p_last_clk);
}

void SWRobotBeat::init_prev(const PackedInt32Array &p_slots) {
	if (expr.is_null()) {
		return;
	}
	const int32_t n = (int32_t)std::min((int32_t)p_slots.size(), (int32_t)expr->values.size());
	int32_t *v = expr->values.data();
	const int32_t *p = p_slots.ptr();
	for (int32_t i = 0; i < n; i++) {
		v[i] = p[i];
	}
}

void SWRobotBeat::reset() {
	if (expr.is_null()) {
		return;
	}
	std::fill(src.begin(), src.end(), 0);
	std::fill(expr->values.begin(), expr->values.end(), 0);
	const int32_t rn = expr->get_lock_count();
	if (rn > 0) {
		PackedInt32Array q;
		PackedInt32Array lc;
		q.resize(rn);
		lc.resize(rn);
		for (int32_t i = 0; i < rn; i++) {
			q.set(i, 0);
			lc.set(i, -1);
		}
		expr->set_lock_state(q, lc);
	}
	_flush_sources();
}

PackedInt32Array SWRobotBeat::get_values() const {
	if (expr.is_null()) {
		return PackedInt32Array();
	}
	return expr->get_values();
}

PackedInt32Array SWRobotBeat::get_lock_state() const {
	if (expr.is_null()) {
		return PackedInt32Array();
	}
	return expr->get_lock_state();
}

int32_t SWRobotBeat::get_src_level(int32_t p_i) const {
	if (p_i < 0 || p_i >= (int32_t)src.size()) {
		return 0;
	}
	return src[(size_t)p_i];
}

void SWRobotBeat::set_src(int32_t p_i, int32_t p_level) {
	if (p_i < 0 || p_i >= (int32_t)src.size()) {
		return;
	}
	src[(size_t)p_i] = p_level != 0 ? 1 : 0;
}

void SWRobotBeat::_bind_methods() {
	ClassDB::bind_method(D_METHOD("setup", "tables"), &SWRobotBeat::setup);
	ClassDB::bind_method(D_METHOD("read_sig_dir"), &SWRobotBeat::read_sig_dir);
	ClassDB::bind_method(D_METHOD("step_high", "code"), &SWRobotBeat::step_high);
	ClassDB::bind_method(D_METHOD("step_low"), &SWRobotBeat::step_low);
	ClassDB::bind_method(D_METHOD("read_action_mask"), &SWRobotBeat::read_action_mask);
	ClassDB::bind_method(D_METHOD("init_reg_state", "q", "last_clk"), &SWRobotBeat::init_reg_state);
	ClassDB::bind_method(D_METHOD("init_prev", "slots"), &SWRobotBeat::init_prev);
	ClassDB::bind_method(D_METHOD("reset"), &SWRobotBeat::reset);
	ClassDB::bind_method(D_METHOD("get_values"), &SWRobotBeat::get_values);
	ClassDB::bind_method(D_METHOD("get_lock_state"), &SWRobotBeat::get_lock_state);
	ClassDB::bind_method(D_METHOD("get_src_level", "i"), &SWRobotBeat::get_src_level);
	ClassDB::bind_method(D_METHOD("set_src", "i", "level"), &SWRobotBeat::set_src);
	ClassDB::bind_method(D_METHOD("get_slot_count"), &SWRobotBeat::get_slot_count);
	ClassDB::bind_method(D_METHOD("is_ready"), &SWRobotBeat::is_ready);
}
