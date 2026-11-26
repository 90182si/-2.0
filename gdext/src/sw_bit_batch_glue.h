#ifndef SW_BIT_BATCH_GLUE_H
#define SW_BIT_BATCH_GLUE_H

#include <godot_cpp/classes/ref_counted.hpp>
#include <godot_cpp/variant/array.hpp>
#include <godot_cpp/variant/packed_byte_array.hpp>
#include <godot_cpp/variant/packed_int32_array.hpp>
#include <godot_cpp/variant/packed_int64_array.hpp>

#include "sw_bit_batch_eval.h"

#include <cstdint>
#include <vector>

using namespace godot;

// 组级高相位胶水：把「一组共享位平面的机器人」整拍的纯数据操作一次做完。
//
// 之前 GDScript 侧每拍要做：flush_res_codes（逐台位判断 + 逐字拷）、fill_flat(clk) x2、
// 每条子电路 tick() x2（每次都是一次跨语言 + 9 张平面 COW detach）、refresh_action_masks
// （转置）、refresh_dir_masks（转置）。8kHz 探针里这段占高相位一半以上，而且
// 17 条子电路意味着光 tick 就是 34 次跨语言调用。
//
// 现在整段收进 C++：一次调用里所有子电路的九张平面只 detach 一次，flush/fill/转置
// 全是裸指针操作，两次整拍直接调 SWBitBatchEval::tick_raw（同一份语义）。
// 平面所有权仍归 GDScript：每张按值收、算完按原序接回成员（引用交换）。
//
// ⚠ 只做「整组高相位」，逐台检测（占格查询）仍在 GDScript —— 占格表是实体层的
//   Dictionary<Vector2i, entity>，C++ 侧拿不到，也不该复制一份。
class SWBitBatchGlue : public RefCounted {
	GDCLASS(SWBitBatchGlue, RefCounted)

	// 每条子电路一个原生求值器（与 SWBitBatch 的 _native 是同一个实例）
	std::vector<Ref<SWBitBatchEval>> evals;
	std::vector<int32_t> slot_counts;
	// CSR：[sub, slot] 交替的目标表。offs 是 flat 的**元素**下标区间（每对 2 项）
	std::vector<int32_t> res_offs;
	std::vector<int32_t> res_pairs;
	std::vector<int32_t> clk_pairs;
	std::vector<int32_t> dir_offs;
	std::vector<int32_t> dir_pairs;
	std::vector<int32_t> act_offs;
	std::vector<int32_t> act_pairs;
	int32_t bit_base = 7;
	bool ready = false;
	// flush 用的临时检测码平面（每个 res 名字 w 个字），复用避免每拍分配
	std::vector<int64_t> res_tmp;

	PackedInt32Array make_masks(const std::vector<const int64_t *> &p_bufs,
			const std::vector<int32_t> &p_offs, const std::vector<int32_t> &p_pairs,
			int32_t p_words, int32_t p_n);

protected:
	static void _bind_methods();

public:
	// tables 布局（单 Array 传参，理由同 SWExprEval::upload）：
	//   [0] evals       Array<SWBitBatchEval>   —— 每子电路一个，已 upload + upload_regs
	//   [1] slot_counts PackedInt32Array        —— 每子电路的 value_space()
	//   [2] res_offs    PackedInt32Array        —— 8 个 detect_res 口的 CSR 偏移
	//   [3] res_pairs   PackedInt32Array        —— [sub, slot] 交替
	//   [4] clk_pairs   PackedInt32Array        —— 同上，clk 口
	//   [5] dir_offs    PackedInt32Array        —— 3 个 detect_sig 口的 CSR 偏移
	//   [6] dir_pairs   PackedInt32Array
	//   [7] act_offs    PackedInt32Array        —— 3 个动作口的 CSR 偏移
	//   [8] act_pairs   PackedInt32Array
	//   [9] bit_base    int                     —— DETECT_COUNT - 1
	// 注意：不灌 words。字数由每拍传进来的 buf 尺寸 / slot_count 推出来，
	// 扩容（ensure_capacity）后无需重建。
	bool setup(Array p_tables);

	// 拍首：把方向位平面转置成「每台一个 int」。只读 buf（ptr()，不 detach）。
	// 返回空数组 = 不可用，GDScript 侧自行走原来的 _transpose。
	PackedInt32Array transpose_dir(Array p_bufs, int32_t p_n);

	// 整组高相位：flush 检测码 → clk=0 + 各子电路整拍 → clk=1 + 各子电路整拍
	// → 动作位图转置。p_planes 按子电路顺序排 9 张平面（序同 tick_planes）。
	// p_codes 每台一个 8 位检测码；p_n = next_bit；p_steadies 每子电路一个稳态开关。
	// 返回 [ok(bool), act_masks, 9*sub_count 张平面]；ok=false 时 GDScript 走兜底。
	Array step_high(Array p_planes, PackedInt32Array p_codes, int32_t p_n, PackedByteArray p_steadies);

	bool is_ready() const { return ready; }
};

#endif // SW_BIT_BATCH_GLUE_H
