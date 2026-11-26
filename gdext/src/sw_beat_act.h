#ifndef SW_BEAT_ACT_H
#define SW_BEAT_ACT_H

#include <godot_cpp/classes/ref_counted.hpp>
#include <godot_cpp/variant/array.hpp>
#include <godot_cpp/variant/packed_byte_array.hpp>
#include <godot_cpp/variant/packed_int32_array.hpp>
#include <godot_cpp/variant/packed_int64_array.hpp>

#include <cstdint>
#include <unordered_map>

using namespace godot;

// 低相位「动作执行 / 占格搬移」整批下沉。
//
// GDScript 版每台要：按动作位图逐位过表 → 函数调用 move_entity / push_entity /
// rotate_entity → 算目标格 → 一趟 Dictionary 查 + 一趟 erase + 一趟写入 →
// 推箱时再套一层 _push_box 的三次字典操作。上千台时这段是低相位的绝对大头。
//
// 现在 GDScript 只把本拍要动的台打包（uid / 位置 / 朝向 / 动作位图），一次跨语言调用：
// 掩码解码、朝向推进、目标格计算、占格查询、推箱判定与搬移全在 C++ 完成。
// 本类持有**权威的占格镜像**（动作路径直接改它），GDScript 侧只按返回结果做
// 实体字段写回 + 视觉登记；非动作路径（放/删实体）通过 apply_deltas 增量同步。
//
// 为什么镜像放在这里而不是继续用 SWBeatDetect 那份：动作每拍都在改占格表，
// 若两边各存一份就要双份增量同步，实测（native_detect）那份同步本身就比
// 它省下的查询更贵。所以改为单一镜像：detect 通过 set_cell_source 借用这一份。
class SWBeatAct : public RefCounted {
	GDCLASS(SWBeatAct, RefCounted)

	// 占格镜像：(x<<32 | y&0xffffffff) -> (uid << 1) | is_box。
	// uid 恒 > 0（0 保留给「删除」），最低位标记箱子。
	std::unordered_map<int64_t, int64_t> cells;

	// 4 个 DIR4 方向的格子偏移（已乘 GRID_SIZE），与位置同打包格式。
	// 下标即朝向：0 上 / 1 右 / 2 下 / 3 左。
	PackedInt64Array dir4;
	// 动作位图每一位对应的动作种类 id（与 GDScript ACTIONS.ACTION_KIND_IDS 同序）
	PackedInt32Array kind_ids;
	int32_t kind_rotate = 0;
	int32_t kind_move = 1;
	int32_t kind_push = 2;
	bool ready = false;

protected:
	static void _bind_methods();

public:
	// tables 布局（单 Array 打包，理由同 SWExprEval::upload）：
	//   [0] dir4       PackedInt64Array  4 个 DIR4_VECS * GRID_SIZE，同 pos 打包格式
	//   [1] kind_ids   PackedInt32Array  动作位图每一位的动作种类（ACTION_KIND_IDS）
	//   [2] kind_rotate int
	//   [3] kind_move   int
	//   [4] kind_push   int
	bool setup(Array p_tables);

	// 增量同步占格表：tables = [keys(PackedInt64Array), vals(PackedInt64Array)]。
	// val < 0 清空整表；val == 0 删除该格；val > 0 写入 (uid << 1) | is_box。
	// 只在**非动作路径**（放置/删除/清场）调用；动作路径由 apply 自己改镜像。
	void apply_deltas(Array p_tables);

	// 执行本拍动作：tables = [n, uids, pos, dirs, masks]。
	//   uids  PackedInt64Array  实体稳定 uid（>0）
	//   pos   PackedInt64Array  当前格（同打包格式）
	//   dirs  PackedByteArray   当前朝向 0..3
	//   masks PackedInt32Array  本拍动作位图
	// 返回：
	//   [0] ok bool
	//   [1] out_pos   PackedInt64Array  执行后的格（未移动 == 原值）
	//   [2] out_dir   PackedByteArray   执行后的朝向
	//   [3] flags     PackedByteArray   bit0 转过 / bit1 移动成功 / bit2 acted / bit3 推了箱
	//   [4] rot_times PackedByteArray   本次累计转向次数（0/1）
	//   [5] moved_n   int               真正前进的台数（推箱动作不计）
	//   [6] push_uid  PackedInt64Array  被推动的箱子 uid
	//   [7] push_from PackedInt64Array  箱子原格
	//   [8] push_to   PackedInt64Array  箱子新格
	// 校验失败（数组长度不足等）返回空 Array 且**不修改任何状态**，
	// 调用方必须走 GDScript 兜底。
	Array apply(Array p_tables);

	// 全量快照（对拍用）：[keys(PackedInt64Array), vals(PackedInt64Array)]。顺序不保证。
	Array dump_cells();

	bool is_ready() const { return ready; }
	// 某格上的物品码：0 空 / 1 机器人 / 2 箱子（检测码用）
	int32_t item_at(int64_t p_key) const;
	bool has_cell(int64_t p_key) const;
	int32_t get_cell_count() const { return (int32_t)cells.size(); }
};

#endif // SW_BEAT_ACT_H
