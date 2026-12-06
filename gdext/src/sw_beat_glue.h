#ifndef SW_BEAT_GLUE_H
#define SW_BEAT_GLUE_H

#include <godot_cpp/classes/ref_counted.hpp>
#include <godot_cpp/variant/array.hpp>
#include <godot_cpp/variant/packed_byte_array.hpp>
#include <godot_cpp/variant/packed_int32_array.hpp>
#include <godot_cpp/variant/packed_int64_array.hpp>

#include "sw_io_batch_glue.h"

#include <cstdint>
#include <vector>

using namespace godot;

// 数据链「整拍 + 实体镜像」编排胶水（灰度，默认关）。
//
// 为什么要有这个：到 S3 为止，一相位仍然是三四次跨语言调用 + 三次平面搬运
// （p1p2 一次、dir 扫描一次、flush 一次），而且方向链写回、p3 推格、脏台补算
// 都要逐台回到 GDScript 摸一遍实体字段。真正的结构成本不是求值，是**记账的
// 跨语言层数**：每多一层就要把九张平面搬进搬出一次。
//
// 本类把一相位的六件事收成一次调用：
//   ① 全台写 clk（高=1 / 低=0）
//   ② 逐组整拍求值（复用 SWIoBatchGlue 的 evals/slot_counts/cascade/loop）
//   ③ 读输出（data_out 全部台 / 颜色只 LED 台）
//   ④ 方向链推送（发送方输出段 → 接收方输入段，含 sent 比对）
//   ⑤ p3 推格（本台 led_in ← 左邻本相位 data_out，仅高相位）
//   ⑥ 脏组回算一次 + 脏台补色
//
// 平面所有权仍归 GDScript（每相位一次进出，不再 3 次）。实体镜像（台→组/位号、
// 名字→平面段、左邻、方向链收发段、_lvl 语义镜像、sent）全在本类，GDScript 只按
// 返回值做「字段回写 + 刷色 + 样本」。
//
// ⚠ 语义等价前提（不满足时 GDScript 不开整拍，逐台路径照旧）：
//   - 所有数据链台都是批量 IO 台（io_slot == bundle，bundle == io_slot，io_batch 非空）
//   - 所有方向 link 的收发双方也都是批量 IO 台
//   - 方向 link 的接收端口名与 p3 写的 led_in 不重叠（各写各的口）
// 以上任一条破，cascade / 环电路的求值次数就会与逐台路径不同（多算一次会把环往前推一步）。
class SWBeatGlue : public RefCounted {
	GDCLASS(SWBeatGlue, RefCounted)

	// ===== 组 =====
	std::vector<Ref<SWIoBatchGlue>> glues; // 每组一个（其 subs 与组内 batches 一一对应）
	std::vector<int32_t> gsub; // 每组子电路起点（长 G+1，末位 = 子电路总数 S）
	// ===== 子电路 =====
	std::vector<int32_t> subw; // 每子电路字数（同组必须一致，与 _collect_planes 同前提）
	std::vector<int32_t> subslots; // 每子电路 value_space()
	std::vector<int32_t> subregs; // 每子电路寄存器个数
	// ===== 台（实体镜像）=====
	int32_t n_ent = 0;
	std::vector<int32_t> ent_group;
	std::vector<int32_t> ent_bit;
	std::vector<uint8_t> ent_led;
	// 名字段：0=clk(输入) 1=data_out(输出) 2..4=led_out_0..2(输出) 5=led_in(输入)
	std::vector<int32_t> noff; // 长 n*6+1（段起点，末位 = npair 总数）
	std::vector<int32_t> npair; // [sub, base, ...]（sub 为全局子电路号）
	// _lvl 语义镜像（0xFF = 没写过），与 SWIoSlot._lvl / push_input_raw 逐位同口径。
	// 它决定「真变没变 → 标不标脏」，所以不能拿平面真值代替（缺名 + 0 的种子位会走反）。
	std::vector<uint8_t> ent_lvl; // 长 n*6
	// ===== 方向链 =====
	int32_t n_link = 0;
	std::vector<int32_t> dsoff, dspair, dsbit; // 发送方输出段
	std::vector<int32_t> droff, drpair, drbit; // 接收方输入段
	std::vector<int32_t> drent; // 接收方台号
	std::vector<int64_t> drid; // 接收方实例 id（换绑要重推）
	std::vector<int32_t> sent_val; // -1 = 还没推过
	std::vector<int64_t> sent_id;
	std::vector<uint8_t> dlvl; // 每 link 的接收方 _lvl 镜像（0xFF = 没写过）
	// ===== p3 =====
	std::vector<int32_t> left_ent; // 每台左邻台号（-1 = 无/不在表里）
	// ===== 每相位复用缓冲 =====
	std::vector<int32_t> col;
	std::vector<uint8_t> dout;
	std::vector<uint8_t> edirty;
	std::vector<uint8_t> gdirty;
	std::vector<int32_t> dirty_list;
	// 本相位「_lvl 镜像真的变了」的口（GDScript 侧要按这个逐条回灌 slot._lvl）：
	//   lvl_log_ent  = [ent*6+k, v, ...]（k 只有 0=clk / 5=led_in 会变）
	//   lvl_log_link = [link, v, ...]（接收方的 _lvl[in_name]）
	// 为什么只记差额不整份回灌：整拍全部回灌（n*6 次字典写）就把省下的记账成本又花回去了，
	// 而这两类口正是 input_level() / 早退判据唯一的读者。
	std::vector<int32_t> lvl_log_ent;
	std::vector<int32_t> lvl_log_link;

	// ===== 名字段展开表（setup 时构建一次）=====
	// 站点 = (子电路, 字偏移, 位掩码)：与 _seg_read/_seg_write 逐位同口径，
	// 但把「每台每名字遍历 pairs + 边界检查」预先压平——_beat_core 的位读写
	// 只剩一次 load/store + and/or。构建时剔越界项；读保持「段内任一为 1 即 1」。
	struct NameSite {
		int32_t sub;
		int32_t off;
		int64_t mask;
	};
	// 同一 (sub, off) 的站点归一组：读时每段只取一次字，组内逐台移位。
	struct NameGroup {
		int32_t sub;
		int32_t off;
		int32_t first; // 指向 rd_ent/rd_bit（或 clk_mask）的下标
		int32_t count;
	};
	std::vector<NameSite> site; // 全部站点（按 台×名字 顺序）
	std::vector<int32_t> site_off; // n*6+1：每台每名字的站点段
	std::vector<NameGroup> rd_group[5]; // 读分组，下标 = 名字 k（1..4 用，0/5 不读）
	std::vector<int32_t> rd_ent[5];
	std::vector<int32_t> rd_bit[5];
	std::vector<NameGroup> clk_group; // clk 写分组：同 (sub, off) 的掩码合并后每相位只写一次
	std::vector<int64_t> clk_mask; // 与 clk_group 平行
	// 颜色批量读的中间缓冲（n 字节，复用）
	std::vector<uint8_t> name_tmp0;
	std::vector<uint8_t> name_tmp1;
	std::vector<uint8_t> name_tmp2;
	bool ready = false;

	void _build_sites();
	// 单台单名字的站点读/写（无 pairs 遍历；越界项已在构建期剔除）
	int32_t _site_read(int32_t p_e, int32_t p_k, const std::vector<int64_t *> &p64) const;
	void _site_write(int32_t p_e, int32_t p_k, int32_t p_v, const std::vector<int64_t *> &p64) const;
	// 整名批量读（OR 口径）：每段只读一次字，组内逐台移位累加
	void _read_name(int32_t p_k, uint8_t *r_out, const std::vector<int64_t *> &p64) const;

	int32_t _seg_read(const std::vector<int32_t> &p_pr, int32_t p_o0, int32_t p_o1, int32_t p_bit,
			const std::vector<int64_t *> &p64) const;
	void _seg_write(const std::vector<int32_t> &p_pr, int32_t p_o0, int32_t p_o1, int32_t p_bit, int32_t p_v,
			const std::vector<int64_t *> &p64) const;
	// 一相位整拍本体（裸指针版）：beat() 收完 Array 后调它，后台 runner 在子线程直接调它。
	// 全程只碰成员 vector 与裸指针，不创建任何 Godot 对象。
	// p_log = false 时不记 lvl_log（后台 runner 用全量镜像 ent_lvl/dlvl 做差分，
	// 不需要逐条差额；每相位 n*2 次 push 在 144 台时是纯浪费）。
	void _beat_core(int32_t p_clk, bool p_high, const std::vector<int64_t *> &p64,
			const std::vector<uint8_t *> &p8, const uint8_t *p_st, bool p_log = true);
	// 方向链 + 左邻表装载（setup 与 update_links 共用；校验过才 swap）
	bool _load_links(const Array &p_tables, int32_t p_base);

protected:
	static void _bind_methods();

public:
	// tables（单 Array 传参，理由同 SWExprEval::upload）：
	//   [0]  glues      Array<SWIoBatchGlue>  G 个
	//   [1]  gsub       PackedInt32Array      G+1（每组子电路起点，末位 = S）
	//   [2]  sub_words  PackedInt32Array      S 个字数
	//   [3]  ent_group  PackedInt32Array      n 个：台 → 组
	//   [4]  ent_bit    PackedInt32Array      n 个：台 → 组内位号
	//   [5]  ent_led    PackedByteArray       n 个：是否 LED
	//   [6]  name_off   PackedInt32Array      n*6+1
	//   [7]  name_pairs PackedInt32Array      [sub, base, ...]（sub 全局）
	//   [8]  ds_off     PackedInt32Array      L+1
	//   [9]  ds_pairs   PackedInt32Array
	//   [10] ds_bit     PackedInt32Array      L
	//   [11] dr_off     PackedInt32Array      L+1
	//   [12] dr_pairs   PackedInt32Array
	//   [13] dr_bit     PackedInt32Array      L
	//   [14] dr_ent     PackedInt32Array      L
	//   [15] dr_rid     PackedInt64Array      L
	//   [16] left_ent   PackedInt32Array      n（-1 = 无）
	//   [17] dlvl_init  PackedByteArray       L（255 = 没写过）
	//   [18] lvl_init   PackedByteArray       n*6（255 = 没写过；建表时从各 slot._lvl 抬过来）
	// 两个初值必须带：灰度切回再切回来时，镜像若从 0xFF 重开，会把「本来没变」的口
	// 判成变了 —— 多标一次脏 = 环电路多求值一次。sent 不传，永远从 -1 开始（只多算不少算）。
	bool setup(Array p_tables);

	// 一相位（高/低）。
	// args：[0] planes Array（9*S 张，序同 setup 的子电路序）
	//       [1] steadies PackedByteArray（S）
	//       [2] clk int（1 高相位 / 0 低相位）
	//       [3] high int（1 = 还要读全部台颜色 + 跑 p3；0 = 只补脏台颜色）
	// 返回 Array：[ok(bool), planes(9*S), colors(PackedInt32Array n),
	//             douts(PackedByteArray n), dirty(PackedInt32Array 需补样本的台号),
	//             lvl_ent(PackedInt32Array [ent*6+k, v, ...]),
	//             lvl_link(PackedInt32Array [link, v, ...])]
	// 最后两项是本相位 _lvl 镜像真的变了的差额，GDScript 逐条回灌（见成员注释）。
	// 失败（尺寸/就绪校验没过）时平面没被动过，调用方整相位回退逐台。
	Array beat(Array p_args);

	// 只换「方向链 + 左邻」这一动半：台/组/名字段不变，但实体移动会改邻居。
	// 为什么需要：建表实测 1586 µs（126 台），而 _dir_gen 每次移动都递增，
	// 不拆开的话机器人每走一格就重建一次整表。本接口只重算几十条 link + n 个左邻。
	// tables：[0] ds_off [1] ds_pairs [2] ds_bit [3] dr_off [4] dr_pairs [5] dr_bit
	//         [6] dr_ent [7] dr_rid [8] left_ent [9] dlvl_init
	// 失败时旧表不动，调用方回退逐台。sent/dlvl 随新表重置（与 _ensure_dir_glue 重建同口径）。
	bool update_links(Array p_tables);

	// ===== 后台 runner 用的裸指针接口（子线程专用，不碰 Godot 对象）=====
	// 一相位整拍：p64/p8 按子电路序排（每子电路 6 张 i64 + 3 张 u8），p_st 每子电路 1 字节。
	// 调用方保证尺寸足够（见 setup 的 subw/subslots/subregs），失败返回 false。
	// 结果留在 col / dout / dirty_list / lvl_log_ent / lvl_log_link，由 runner 拷进快照。
	bool beat_raw(int32_t p_clk, bool p_high, const std::vector<int64_t *> &p64,
			const std::vector<uint8_t *> &p8, const uint8_t *p_st);
	// 每子电路的平面尺寸（供 runner 分配裸缓冲）：[words, slots, regs] × S。
	Array get_sub_layout() const;
	int32_t get_ent_count() const { return n_ent; }
	// 上一相位的结果（主线程同步调用时读；子线程由 runner 自己拷，不调这里）。
	Array snapshot_result() const;
	// 裸结果引用：后台 runner 在子线程直接 memcpy 到自己的快照（不创建 Godot 对象）。
	const std::vector<int32_t> &col_ref() const { return col; }
	const std::vector<uint8_t> &dout_ref() const { return dout; }
	const std::vector<int32_t> &dirty_ref() const { return dirty_list; }
	const std::vector<int32_t> &lvl_ent_ref() const { return lvl_log_ent; }
	const std::vector<int32_t> &lvl_link_ref() const { return lvl_log_link; }
	// 完整语义镜像（ent_lvl = 每台×6 个名字，dlvl = 每 link）。
	// 后台 runner 用它做「对上次已送达镜像的差分」：跨相位累加，不丢高相位的变化。
	const std::vector<uint8_t> &ent_lvl_ref() const { return ent_lvl; }
	const std::vector<uint8_t> &dlvl_ref() const { return dlvl; }
	// 每 link 的接收方台号（观测者过滤用：lv_l 只发接收台在掩码里的项）。
	const std::vector<int32_t> &drent_ref() const { return drent; }

	// 灰度切回逐台路径用：把 _lvl 语义镜像全部吐回。
	// 返回 [ent_lvl(PackedByteArray n*6), dlvl(PackedByteArray L)]，255 = 没写过。
	// 整拍期间 GDScript 的 slot._lvl 完全没维护，不回灌的话逐台路径会拿陈旧电平做
	// 早退 → 少推一拍（或反方向：把重复写当成变更而多标脏）。
	Array dump_lvl();

	bool is_ready() const { return ready; }
};

#endif // SW_BEAT_GLUE_H