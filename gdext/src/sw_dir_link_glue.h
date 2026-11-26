#ifndef SW_DIR_LINK_GLUE_H
#define SW_DIR_LINK_GLUE_H

#include <godot_cpp/classes/ref_counted.hpp>
#include <godot_cpp/variant/array.hpp>
#include <godot_cpp/variant/packed_int32_array.hpp>
#include <godot_cpp/variant/packed_int64_array.hpp>

#include <cstdint>
#include <vector>

using namespace godot;

// 方向链（物品间「输出端口 -> 邻居输入端口」推送）SoA 原生扫描胶水。
// 方向链占每拍真实耗时约 64%，瓶颈是 GDScript 逐 link 的函数调用 + 字典/数组索引 +
// variant 装箱（数百条 link 每条都走一遍 _read_out_masked + sent 比对）。
//
// 本胶水把「读发送方输出位 + 与上次推送值比对 + 收集变更」这段收进 C++ 持久 SoA：
//   每 link 存 [swi(发送方输出字下标), sbit(位号&63), rid(接收方 instance_id)]，
//   外加持久 sent 缓存 [sent_val, sent_id]（镜像 GDScript e.dir_sent[d][idx]）。
//   scan 每相位只收一小撮发送方输出整字（#组×#名×字数，不是整平面），
//   内循环纯整数抽位 + 比对，变更才 emit(li, v)。
//
// 语义与 _step_dir_links（scene/entity/sw_entity_layer_system.gd）逐位一致：
//   v = (sender_words[swi] >> sbit) & 1；sent_val==v 且 sent_id==rid → 跳过；
//   否则更新 sent_val=v, sent_id=rid 并 emit。scan 乐观更新 sent；
//   接收方 null/!alive 时 GDScript 调 reset_sent(li) 回退（下次重推，匹配 GDScript）。
// 写回（io_slot.set_input + 标脏）仍在 GDScript（实体对象绑定）；本胶水只做扫描。
class SWDirLinkGlue : public RefCounted {
	GDCLASS(SWDirLinkGlue, RefCounted)

	std::vector<int32_t> swi;      // 发送方输出字下标（含 bit>>6 的字偏移）
	std::vector<int32_t> sbit;     // 发送方位号 & 63
	std::vector<int64_t> rid;      // 接收方 instance_id
	std::vector<int32_t> sent_val; // 上次推送值（初 -1，强制首推）
	std::vector<int64_t> sent_id;  // 上次推送的接收方 id（初 0）
	bool ready = false;
	std::vector<int32_t> out_buf;  // emit 复用缓冲

protected:
	static void _bind_methods();

public:
	// links 布局（单 Array 传参）：
	//   [0] swi  PackedInt32Array  每 link 发送方输出字下标
	//   [1] sbit PackedInt32Array  每 link 发送方位号 & 63
	//   [2] rid  PackedInt64Array  每 link 接收方 instance_id
	// 三者等长 = link 数。sent 初始化为 -1 / 0（首推必发）。
	bool setup(Array p_links);

	// 扫描一相位。sender_words = 发送方输出整字（按 swi 索引）。
	// 返回 PackedInt32Array [li_0, v_0, li_1, v_1, ...]：仅变更的 link。
	PackedInt32Array scan(PackedInt64Array p_sender_words);

	// 接收方失效（null/!alive）时回退该 link 的 sent，使下一相位重推。
	void reset_sent(int p_li);

	bool is_ready() const { return ready; }
	int size() const { return (int)swi.size(); }
};

#endif // SW_DIR_LINK_GLUE_H