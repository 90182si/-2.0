#ifndef SW_BEAT_DETECT_H
#define SW_BEAT_DETECT_H

#include <godot_cpp/classes/ref_counted.hpp>
#include <godot_cpp/variant/array.hpp>
#include <godot_cpp/variant/packed_byte_array.hpp>
#include <godot_cpp/variant/packed_int32_array.hpp>
#include <godot_cpp/variant/packed_int64_array.hpp>

#include <cstdint>
#include <unordered_map>
#include <vector>

#include "sw_beat_act.h"

using namespace godot;

// 高相位「逐台检测码」批量下沉。
//
// GDScript 版每台要：读方向位图 → 算绝对方位 → Vector2i 加/乘 → 一次占格表
// Dictionary 查 → 读 other.is_box → 组装 8 位码 → 写回组里的 codes 平面。
// 上千台时这段占高相位一大半，且全是解释器的属性读 / Variant 装箱 / 哈希查。
//
// 现在 GDScript 只把每台的位置/朝向/组号/bit 打包进平面，一次跨语言调用：
// 方位换算、坐标运算、占格表查询、物品判定、码组装、按 (组, bit) 写回全在 C++。
// 占格表按引用传（Dictionary 不拷贝），实体仍是权威数据源。
class SWBeatDetect : public RefCounted {
	GDCLASS(SWBeatDetect, RefCounted)

	// 占格表的原生镜像：(x<<32 | y&0xffffffff) -> item code（1 机器人 / 2 箱子）。
	// 由 GDScript 在每次 _occupied 变更后增量同步；检测时不再过 Variant / Dictionary /
	// 对象反射，纯 unordered_map 查一次。
	std::unordered_map<int64_t, int32_t> cells;

	// 动作路径的占格镜像（SWBeatAct）优先：动作每拍都在改占格表，
	// 两边各存一份就得双份增量同步，实测那份同步比它省下的查询更贵。
	// 挂上之后本类的 cells 就只是独立使用（无 act）时的兜底。
	Ref<SWBeatAct> cell_src;

protected:
	static void _bind_methods();

public:
	// 共享占格镜像：传 null 退回自己那份 cells
	void set_cell_source(const Ref<SWBeatAct> &p_src);

	// tables 布局（单 Array，理由同 SWExprEval::upload）：
	//   [0] 保留（占格表走 apply_deltas 增量同步，不再逐次传 Dictionary）
	//   [1] pos        PackedInt64Array  每台 (x << 32) | (y & 0xffffffff)
	//   [2] dirs       PackedByteArray   每台朝向 0..3
	//   [3] bits       PackedInt32Array  每台 batch_bit
	//   [4] gids       PackedInt32Array  每台所属组下标
	//   [5] dir_masks  Array<PackedInt32Array>  每组的方向位图（按 bit 索引）
	//   [6] offsets    PackedInt64Array  8 个 DIR8_VECS * GRID_SIZE，同 pos 打包格式
	//   [7] 保留（gs 已烘进 offsets）
	//   [8] group_n    int
	//   [9] code_sizes PackedInt32Array  每组 codes 数组长度
	//   [10] item_bits int               ITEM_BITS（方向占高位的位移）
	//   [11] item_robot int
	//   [12] item_box   int
	//   [13] n         int               本拍打包进去的台数（打包数组按容量预分配）
	// 返回 Array<PackedInt32Array>：每组一个 codes 平面；长度 != group_n 表示不可用，
	// 调用方必须自己走 GDScript 兜底（检测码不能被悄悄丢掉）。
	Array detect_codes(Array p_tables);

	// 增量同步占格表：tables = [keys(PackedInt64Array), codes(PackedInt32Array)]。
	// code = 0 删除该格；< 0 清空整表；> 0 写入 item code。
	// 冷启动时 GDScript 先把已有占格表全量灌一次。
	void apply_deltas(Array p_tables);
};

#endif // SW_BEAT_DETECT_H
