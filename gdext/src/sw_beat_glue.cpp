#include "sw_beat_glue.h"

#include <godot_cpp/core/class_db.hpp>

#include <algorithm>
#include <cstring>

using namespace godot;

void SWBeatGlue::_bind_methods() {
	ClassDB::bind_method(D_METHOD("setup", "tables"), &SWBeatGlue::setup);
	ClassDB::bind_method(D_METHOD("update_links", "tables"), &SWBeatGlue::update_links);
	ClassDB::bind_method(D_METHOD("beat", "args"), &SWBeatGlue::beat);
	ClassDB::bind_method(D_METHOD("dump_lvl"), &SWBeatGlue::dump_lvl);
	ClassDB::bind_method(D_METHOD("is_ready"), &SWBeatGlue::is_ready);
	ClassDB::bind_method(D_METHOD("get_sub_layout"), &SWBeatGlue::get_sub_layout);
	ClassDB::bind_method(D_METHOD("get_ent_count"), &SWBeatGlue::get_ent_count);
	ClassDB::bind_method(D_METHOD("snapshot_result"), &SWBeatGlue::snapshot_result);
}

static void _to_i32(const Variant &p_v, std::vector<int32_t> &r_out) {
	const PackedInt32Array a = PackedInt32Array(p_v);
	const int32_t n = a.size();
	r_out.resize(n > 0 ? (size_t)n : 0);
	const int32_t *src = n > 0 ? a.ptr() : nullptr;
	for (int32_t i = 0; i < n; ++i) {
		r_out[(size_t)i] = src[i];
	}
}

static void _to_u8(const Variant &p_v, std::vector<uint8_t> &r_out) {
	const PackedByteArray a = PackedByteArray(p_v);
	const int32_t n = a.size();
	r_out.resize(n > 0 ? (size_t)n : 0);
	const uint8_t *src = n > 0 ? a.ptr() : nullptr;
	for (int32_t i = 0; i < n; ++i) {
		r_out[(size_t)i] = src[i];
	}
}

static void _to_i64(const Variant &p_v, std::vector<int64_t> &r_out) {
	const PackedInt64Array a = PackedInt64Array(p_v);
	const int32_t n = a.size();
	r_out.resize(n > 0 ? (size_t)n : 0);
	const int64_t *src = n > 0 ? a.ptr() : nullptr;
	for (int32_t i = 0; i < n; ++i) {
		r_out[(size_t)i] = src[i];
	}
}

bool SWBeatGlue::setup(Array p_tables) {
	ready = false;
	if (p_tables.size() < 17) {
		ERR_PRINT("SWBeatGlue.setup: tables 至少需要 17 项");
		return false;
	}
	// ① 组：每组的胶水必须已就绪，且子电路数与 gsub 段长一致
	const Array gl = p_tables[0];
	const int32_t G = (int32_t)gl.size();
	if (G <= 0) {
		return false;
	}
	glues.assign((size_t)G, Ref<SWIoBatchGlue>());
	for (int32_t g = 0; g < G; ++g) {
		SWIoBatchGlue *p = Object::cast_to<SWIoBatchGlue>(static_cast<Object *>(gl[g]));
		if (p == nullptr || !p->is_ready()) {
			ERR_PRINT("SWBeatGlue.setup: 组的 SWIoBatchGlue 没就绪");
			return false;
		}
		glues[(size_t)g] = Ref<SWIoBatchGlue>(p);
	}
	_to_i32(p_tables[1], gsub);
	if ((int32_t)gsub.size() != G + 1 || gsub[0] != 0) {
		return false;
	}
	for (int32_t g = 0; g < G; ++g) {
		if (gsub[(size_t)g + 1] < gsub[(size_t)g]) {
			return false;
		}
		if (glues[(size_t)g]->sub_count() != gsub[(size_t)g + 1] - gsub[(size_t)g]) {
			ERR_PRINT("SWBeatGlue.setup: 组内子电路数与 gsub 不符");
			return false;
		}
	}
	const int32_t S = gsub[(size_t)G];
	if (S <= 0) {
		return false;
	}
	// ② 子电路：字数必须**同组一致**（SWIoBatchGlue 的 _tick_all 只有一个 p_w），
	//    跨组可以不同（本类按组切指针，各组用自己的 w）
	_to_i32(p_tables[2], subw);
	if ((int32_t)subw.size() != S) {
		return false;
	}
	subslots.assign((size_t)S, 0);
	subregs.assign((size_t)S, 0);
	for (int32_t g = 0; g < G; ++g) {
		const int32_t w = subw[(size_t)gsub[(size_t)g]];
		for (int32_t s = gsub[(size_t)g]; s < gsub[(size_t)g + 1]; ++s) {
			if (subw[(size_t)s] != w || subw[(size_t)s] <= 0) {
				return false;
			}
			subslots[(size_t)s] = glues[(size_t)g]->slot_count_at(s - gsub[(size_t)g]);
			subregs[(size_t)s] = glues[(size_t)g]->reg_count_at(s - gsub[(size_t)g]);
			if (subslots[(size_t)s] <= 0) {
				return false;
			}
		}
	}
	// ③ 台
	_to_i32(p_tables[3], ent_group);
	_to_i32(p_tables[4], ent_bit);
	_to_u8(p_tables[5], ent_led);
	const int32_t n = (int32_t)ent_group.size();
	if (n <= 0 || (int32_t)ent_bit.size() != n || (int32_t)ent_led.size() != n) {
		return false;
	}
	for (int32_t e = 0; e < n; ++e) {
		if (ent_group[(size_t)e] < 0 || ent_group[(size_t)e] >= G || ent_bit[(size_t)e] < 0) {
			return false;
		}
	}
	n_ent = n;
	// ④ 名字段
	_to_i32(p_tables[6], noff);
	_to_i32(p_tables[7], npair);
	if ((int32_t)noff.size() != n * 6 + 1 || noff[(size_t)n * 6] != (int32_t)npair.size()) {
		return false;
	}
	for (int32_t i = 1; i < (int32_t)noff.size(); ++i) {
		if (noff[(size_t)i] < noff[(size_t)i - 1]) {
			return false;
		}
	}
	for (size_t i = 0; i + 1 < npair.size(); i += 2) {
		if (npair[i] < 0 || npair[i] >= S) {
			return false;
		}
	}
	// ⑤ 方向链 + ⑥ 左邻 + ⑦ dlvl 初值：抽到 _load_links（update_links 复用）
	if (!_load_links(p_tables, 8)) {
		return false;
	}
	// ⑧ ent_lvl 语义镜像初值：先按「没写过」铺满，再用真值覆盖
	//    （切回再切回时不能从 0xFF 重开：会把没变的口判成变 → 多标脏 = 环电路多求值一次）
	ent_lvl.assign((size_t)n * 6, 0xFF);
	if (p_tables.size() >= 19) {
		const PackedByteArray lv0 = PackedByteArray(p_tables[18]);
		const int32_t lv0n = lv0.size();
		const uint8_t *l0 = lv0n > 0 ? lv0.ptr() : nullptr;
		for (int32_t i = 0; i < n * 6 && i < lv0n; ++i) {
			ent_lvl[(size_t)i] = l0[i];
		}
	}
	col.assign((size_t)n, -1);
	dout.assign((size_t)n, 0);
	edirty.assign((size_t)n, 0);
	gdirty.assign((size_t)G, 0);
	dirty_list.clear();
	_build_sites();
	ready = true;
	return true;
}

// 方向链 + 左邻装载。p_base = 这批表在 setup 参数里的起始下标（update_links 传 0）。
// 校验全部过才 swap，失败时旧表与 sent 都不动（调用方回退逐台，不会半新半旧）。
bool SWBeatGlue::_load_links(const Array &p_tables, int32_t p_base) {
	if (p_tables.size() < p_base + 10) {
		return false;
	}
	const int32_t n = n_ent;
	const int32_t S = (int32_t)subw.size();
	std::vector<int32_t> v_dsoff, v_dspair, v_dsbit, v_droff, v_drpair, v_drbit, v_drent, v_left;
	std::vector<int64_t> v_drid;
	_to_i32(p_tables[p_base + 0], v_dsoff);
	_to_i32(p_tables[p_base + 1], v_dspair);
	_to_i32(p_tables[p_base + 2], v_dsbit);
	_to_i32(p_tables[p_base + 3], v_droff);
	_to_i32(p_tables[p_base + 4], v_drpair);
	_to_i32(p_tables[p_base + 5], v_drbit);
	_to_i32(p_tables[p_base + 6], v_drent);
	_to_i64(p_tables[p_base + 7], v_drid);
	_to_i32(p_tables[p_base + 8], v_left);
	const int32_t L = (int32_t)v_dsbit.size();
	if ((int32_t)v_dsoff.size() != L + 1 || (int32_t)v_droff.size() != L + 1 ||
			(int32_t)v_drbit.size() != L || (int32_t)v_drent.size() != L || (int32_t)v_drid.size() != L ||
			v_dsoff[(size_t)L] != (int32_t)v_dspair.size() || v_droff[(size_t)L] != (int32_t)v_drpair.size()) {
		return false;
	}
	for (int32_t i = 0; i < L; ++i) {
		if (v_dsbit[(size_t)i] < 0 || v_drbit[(size_t)i] < 0 || v_drent[(size_t)i] < 0 ||
				v_drent[(size_t)i] >= n) {
			return false;
		}
		if (i > 0 && (v_dsoff[(size_t)i] < v_dsoff[(size_t)i - 1] || v_droff[(size_t)i] < v_droff[(size_t)i - 1])) {
			return false;
		}
	}
	for (size_t i = 0; i + 1 < v_dspair.size(); i += 2) {
		if (v_dspair[i] < 0 || v_dspair[i] >= S) {
			return false;
		}
	}
	for (size_t i = 0; i + 1 < v_drpair.size(); i += 2) {
		if (v_drpair[i] < 0 || v_drpair[i] >= S) {
			return false;
		}
	}
	if ((int32_t)v_left.size() != n) {
		return false;
	}
	for (int32_t e = 0; e < n; ++e) {
		if (v_left[(size_t)e] < -1 || v_left[(size_t)e] >= n) {
			return false;
		}
	}
	// —— 校验过，开始提交 ——
	dsoff.swap(v_dsoff);
	dspair.swap(v_dspair);
	dsbit.swap(v_dsbit);
	droff.swap(v_droff);
	drpair.swap(v_drpair);
	drbit.swap(v_drbit);
	drent.swap(v_drent);
	drid.swap(v_drid);
	left_ent.swap(v_left);
	n_link = L;
	// sent 必须重置：link 下标含义变了，旧 sent 属于别的 link（与 _ensure_dir_glue 重建同口径）
	sent_val.assign((size_t)L > 0 ? (size_t)L : 0, -1);
	sent_id.assign((size_t)L > 0 ? (size_t)L : 0, 0);
	dlvl.assign((size_t)L > 0 ? (size_t)L : 0, 0xFF);
	{
		const PackedByteArray lv1 = PackedByteArray(p_tables[p_base + 9]);
		const int32_t lv1n = lv1.size();
		const uint8_t *l1 = lv1n > 0 ? lv1.ptr() : nullptr;
		for (int32_t i = 0; i < L && i < lv1n; ++i) {
			dlvl[(size_t)i] = l1[i];
		}
	}
	return true;
}

bool SWBeatGlue::update_links(Array p_tables) {
	if (!ready) {
		return false;
	}
	return _load_links(p_tables, 0);
}

// 名字段展开：把「每台每名字遍历 pairs + 边界检查」在 setup 时压平成站点表。
// 站点口径与 _seg_read/_seg_write 完全一致（越界项这里就剔掉），于是 _beat_core
// 的位读写只剩一次 load/store + and/or；读仍保持「段内任一为 1 即 1」。
void SWBeatGlue::_build_sites() {
	const int32_t n = n_ent;
	site.clear();
	site.reserve((size_t)n * 2);
	site_off.assign((size_t)n * 6 + 1, 0);
	for (int32_t k = 0; k <= 4; ++k) {
		rd_group[k].clear();
		rd_ent[k].clear();
		rd_bit[k].clear();
	}
	name_tmp0.assign((size_t)n, 0);
	name_tmp1.assign((size_t)n, 0);
	name_tmp2.assign((size_t)n, 0);
	// ① 逐台逐名字展开成站点段
	for (int32_t e = 0; e < n; ++e) {
		const int32_t wi = ent_bit[(size_t)e] >> 6;
		const int64_t m = (int64_t)1 << (ent_bit[(size_t)e] & 63);
		for (int32_t k = 0; k < 6; ++k) {
			site_off[(size_t)e * 6 + (size_t)k] = (int32_t)site.size();
			const int32_t o1 = noff[(size_t)e * 6 + (size_t)k + 1];
			for (int32_t j = noff[(size_t)e * 6 + (size_t)k]; j + 1 < o1; j += 2) {
				const int32_t s = npair[(size_t)j];
				const int32_t o = npair[(size_t)j + 1] + wi;
				if (o < 0 || o >= subslots[(size_t)s] * subw[(size_t)s]) {
					continue;
				}
				site.push_back(NameSite{ s, o, m });
			}
		}
	}
	site_off[(size_t)n * 6] = (int32_t)site.size();
	site.shrink_to_fit();
	// ② 读按 (sub, off) 分组：每段每相位只取一次字，组内逐台移位累加
	struct RdKey {
		int32_t sub;
		int32_t off;
		int32_t ent;
		int32_t bit;
	};
	std::vector<RdKey> keys;
	for (int32_t k = 1; k <= 4; ++k) {
		keys.clear();
		for (int32_t e = 0; e < n; ++e) {
			const int32_t bit = ent_bit[(size_t)e] & 63;
			for (int32_t j = site_off[(size_t)e * 6 + (size_t)k]; j < site_off[(size_t)e * 6 + (size_t)k + 1]; ++j) {
				keys.push_back(RdKey{ site[(size_t)j].sub, site[(size_t)j].off, e, bit });
			}
		}
		std::sort(keys.begin(), keys.end(), [](const RdKey &a, const RdKey &b) {
			if (a.sub != b.sub) {
				return a.sub < b.sub;
			}
			return a.off < b.off;
		});
		int32_t i = 0;
		const int32_t kn = (int32_t)keys.size();
		while (i < kn) {
			int32_t j = i + 1;
			while (j < kn && keys[(size_t)j].sub == keys[(size_t)i].sub && keys[(size_t)j].off == keys[(size_t)i].off) {
				++j;
			}
			rd_group[k].push_back(NameGroup{ keys[(size_t)i].sub, keys[(size_t)i].off, (int32_t)rd_ent[k].size(), j - i });
			for (int32_t t = i; t < j; ++t) {
				rd_ent[k].push_back(keys[(size_t)t].ent);
				rd_bit[k].push_back(keys[(size_t)t].bit);
			}
			i = j;
		}
	}
	// ③ clk 写按 (sub, off) 合并掩码：全台同值，每字每相位只写一次
	struct ClkKey {
		int32_t sub;
		int32_t off;
		int64_t mask;
	};
	std::vector<ClkKey> ck;
	for (int32_t e = 0; e < n; ++e) {
		for (int32_t j = site_off[(size_t)e * 6]; j < site_off[(size_t)e * 6 + 1]; ++j) {
			ck.push_back(ClkKey{ site[(size_t)j].sub, site[(size_t)j].off, site[(size_t)j].mask });
		}
	}
	std::sort(ck.begin(), ck.end(), [](const ClkKey &a, const ClkKey &b) {
		if (a.sub != b.sub) {
			return a.sub < b.sub;
		}
		return a.off < b.off;
	});
	clk_group.clear();
	clk_mask.clear();
	int32_t i = 0;
	const int32_t cn = (int32_t)ck.size();
	while (i < cn) {
		int32_t j = i + 1;
		int64_t m = ck[(size_t)i].mask;
		while (j < cn && ck[(size_t)j].sub == ck[(size_t)i].sub && ck[(size_t)j].off == ck[(size_t)i].off) {
			m |= ck[(size_t)j].mask;
			++j;
		}
		clk_group.push_back(NameGroup{ ck[(size_t)i].sub, ck[(size_t)i].off, (int32_t)clk_mask.size(), 1 });
		clk_mask.push_back(m);
		i = j;
	}
}

int32_t SWBeatGlue::_site_read(int32_t p_e, int32_t p_k, const std::vector<int64_t *> &p64) const {
	const int32_t o0 = site_off[(size_t)p_e * 6 + (size_t)p_k];
	const int32_t o1 = site_off[(size_t)p_e * 6 + (size_t)p_k + 1];
	for (int32_t j = o0; j < o1; ++j) {
		const NameSite &s = site[(size_t)j];
		if ((p64[(size_t)s.sub * 6][s.off] & s.mask) != 0) {
			return 1;
		}
	}
	return 0;
}

void SWBeatGlue::_site_write(int32_t p_e, int32_t p_k, int32_t p_v, const std::vector<int64_t *> &p64) const {
	const int32_t o0 = site_off[(size_t)p_e * 6 + (size_t)p_k];
	const int32_t o1 = site_off[(size_t)p_e * 6 + (size_t)p_k + 1];
	for (int32_t j = o0; j < o1; ++j) {
		const NameSite &s = site[(size_t)j];
		int64_t *buf = p64[(size_t)s.sub * 6];
		if (p_v != 0) {
			buf[s.off] |= s.mask;
		} else {
			buf[s.off] &= ~s.mask;
		}
	}
}

void SWBeatGlue::_read_name(int32_t p_k, uint8_t *r_out, const std::vector<int64_t *> &p64) const {
	memset(r_out, 0, (size_t)n_ent);
	const std::vector<NameGroup> &gs = rd_group[p_k];
	const std::vector<int32_t> &ents = rd_ent[p_k];
	const std::vector<int32_t> &bits = rd_bit[p_k];
	for (const NameGroup &g : gs) {
		const int64_t w = p64[(size_t)g.sub * 6][g.off];
		for (int32_t j = g.first; j < g.first + g.count; ++j) {
			if (((w >> bits[(size_t)j]) & 1) != 0) {
				r_out[ents[(size_t)j]] = 1;
			}
		}
	}
}

int32_t SWBeatGlue::_seg_read(const std::vector<int32_t> &p_pr, int32_t p_o0, int32_t p_o1, int32_t p_bit,
		const std::vector<int64_t *> &p64) const {
	const int32_t wi = p_bit >> 6;
	const int32_t sh = p_bit & 63;
	for (int32_t k = p_o0; k + 1 < p_o1; k += 2) {
		const int32_t s = p_pr[(size_t)k];
		const int32_t o = p_pr[(size_t)k + 1] + wi;
		// 与 read_level 同口径：段内任一子电路为 1 即 1
		if (o < 0 || o >= subslots[(size_t)s] * subw[(size_t)s]) {
			continue;
		}
		const int64_t *buf = p64[(size_t)s * 6];
		if (((buf[o] >> sh) & 1) != 0) {
			return 1;
		}
	}
	return 0;
}

void SWBeatGlue::_seg_write(const std::vector<int32_t> &p_pr, int32_t p_o0, int32_t p_o1, int32_t p_bit,
		int32_t p_v, const std::vector<int64_t *> &p64) const {
	const int32_t wi = p_bit >> 6;
	const int32_t sh = p_bit & 63;
	const int64_t m = (int64_t)1 << sh;
	for (int32_t k = p_o0; k + 1 < p_o1; k += 2) {
		const int32_t s = p_pr[(size_t)k];
		const int32_t o = p_pr[(size_t)k + 1] + wi;
		// 与 write_level 同语义：段内每个 (sub,base) 都写；值不变时零开销
		if (o < 0 || o >= subslots[(size_t)s] * subw[(size_t)s]) {
			continue;
		}
		int64_t *buf = p64[(size_t)s * 6];
		if (p_v != 0) {
			buf[o] |= m;
		} else {
			buf[o] &= ~m;
		}
	}
}

Array SWBeatGlue::dump_lvl() {
	Array out;
	out.resize(2);
	PackedByteArray a;
	a.resize((int64_t)ent_lvl.size());
	if (!ent_lvl.empty()) {
		memcpy(a.ptrw(), ent_lvl.data(), ent_lvl.size());
	}
	out[0] = a;
	PackedByteArray b;
	b.resize((int64_t)dlvl.size());
	if (!dlvl.empty()) {
		memcpy(b.ptrw(), dlvl.data(), dlvl.size());
	}
	out[1] = b;
	return out;
}

Array SWBeatGlue::beat(Array p_args) {
	Array fail;
	fail.push_back(false);
	const int32_t S = (int32_t)subw.size();
	if (!ready || S <= 0 || n_ent <= 0 || p_args.size() < 4) {
		return fail;
	}
	Array planes = p_args[0];
	if (planes.size() < (int64_t)S * 9) {
		return fail;
	}
	const PackedByteArray steady_in = PackedByteArray(p_args[1]);
	if (steady_in.size() < S) {
		return fail;
	}
	const int32_t clk = (int32_t)(int64_t)p_args[2];
	const bool high = (bool)p_args[3];
	const int32_t G = (int32_t)glues.size();
	const uint8_t *st = steady_in.ptr();

	// ① 收平面（按值）+ 全量尺寸校验，校验过才 detach（与 SWIoBatchGlue 同口径）
	std::vector<PackedInt64Array> a64((size_t)S * 6);
	std::vector<PackedByteArray> a8((size_t)S * 3);
	for (int32_t i = 0; i < S; ++i) {
		const int64_t base = (int64_t)i * 9;
		for (int32_t j = 0; j < 6; ++j) {
			a64[(size_t)i * 6 + (size_t)j] = PackedInt64Array(planes[base + j]);
		}
		for (int32_t j = 0; j < 3; ++j) {
			a8[(size_t)i * 3 + (size_t)j] = PackedByteArray(planes[base + 6 + j]);
		}
	}
	for (int32_t i = 0; i < S; ++i) {
		const int64_t scw = (int64_t)subslots[(size_t)i] * subw[(size_t)i];
		if (a64[(size_t)i * 6].size() != scw) {
			return fail;
		}
		const int64_t rnw = (int64_t)subregs[(size_t)i] * subw[(size_t)i];
		for (int32_t j = 1; j <= 4; ++j) {
			if (a64[(size_t)i * 6 + (size_t)j].size() < rnw) {
				return fail;
			}
		}
		if (a64[(size_t)i * 6 + 5].size() < scw) {
			return fail;
		}
		for (int32_t j = 0; j < 3; ++j) {
			if (a8[(size_t)i * 3 + (size_t)j].size() < subw[(size_t)i]) {
				return fail;
			}
		}
	}
	std::vector<int64_t *> p64((size_t)S * 6, nullptr);
	std::vector<uint8_t *> p8((size_t)S * 3, nullptr);
	for (size_t i = 0; i < a64.size(); ++i) {
		p64[i] = a64[i].ptrw();
	}
	for (size_t i = 0; i < a8.size(); ++i) {
		p8[i] = a8[i].ptrw();
	}

	_beat_core(clk, high, p64, p8, st);

	// 组装返回：平面按原序接回（引用交换），再给颜色 / data_out / 脏台 / _lvl 差额
	Array out;
	out.resize(7);
	out[0] = true;
	Array pl;
	pl.resize((int64_t)S * 9);
	for (int32_t i = 0; i < S; ++i) {
		const int64_t base = (int64_t)i * 9;
		for (int32_t j = 0; j < 6; ++j) {
			pl[base + j] = a64[(size_t)i * 6 + (size_t)j];
		}
		for (int32_t j = 0; j < 3; ++j) {
			pl[base + 6 + j] = a8[(size_t)i * 3 + (size_t)j];
		}
	}
	out[1] = pl;
	PackedInt32Array cols;
	cols.resize(n_ent);
	memcpy(cols.ptrw(), col.data(), (size_t)n_ent * sizeof(int32_t));
	out[2] = cols;
	PackedByteArray douts;
	douts.resize(n_ent);
	memcpy(douts.ptrw(), dout.data(), (size_t)n_ent);
	out[3] = douts;
	PackedInt32Array dirty;
	const int32_t dn = (int32_t)dirty_list.size();
	dirty.resize(dn);
	if (dn > 0) {
		memcpy(dirty.ptrw(), dirty_list.data(), (size_t)dn * sizeof(int32_t));
	}
	out[4] = dirty;
	PackedInt32Array lv_e;
	const int32_t ln_e = (int32_t)lvl_log_ent.size();
	lv_e.resize(ln_e);
	if (ln_e > 0) {
		memcpy(lv_e.ptrw(), lvl_log_ent.data(), (size_t)ln_e * sizeof(int32_t));
	}
	out[5] = lv_e;
	PackedInt32Array lv_l;
	const int32_t ln_l = (int32_t)lvl_log_link.size();
	lv_l.resize(ln_l);
	if (ln_l > 0) {
		memcpy(lv_l.ptrw(), lvl_log_link.data(), (size_t)ln_l * sizeof(int32_t));
	}
	out[6] = lv_l;
	return out;
}

Array SWBeatGlue::snapshot_result() const {
	Array out;
	out.resize(5);
	PackedInt32Array cols;
	cols.resize(n_ent);
	if (n_ent > 0) {
		memcpy(cols.ptrw(), col.data(), (size_t)n_ent * sizeof(int32_t));
	}
	PackedByteArray douts;
	douts.resize(n_ent);
	if (n_ent > 0) {
		memcpy(douts.ptrw(), dout.data(), (size_t)n_ent);
	}
	PackedInt32Array dirty;
	dirty.resize((int64_t)dirty_list.size());
	if (!dirty_list.empty()) {
		memcpy(dirty.ptrw(), dirty_list.data(), dirty_list.size() * sizeof(int32_t));
	}
	PackedInt32Array lv_e;
	lv_e.resize((int64_t)lvl_log_ent.size());
	if (!lvl_log_ent.empty()) {
		memcpy(lv_e.ptrw(), lvl_log_ent.data(), lvl_log_ent.size() * sizeof(int32_t));
	}
	PackedInt32Array lv_l;
	lv_l.resize((int64_t)lvl_log_link.size());
	if (!lvl_log_link.empty()) {
		memcpy(lv_l.ptrw(), lvl_log_link.data(), lvl_log_link.size() * sizeof(int32_t));
	}
	out[0] = cols;
	out[1] = douts;
	out[2] = dirty;
	out[3] = lv_e;
	out[4] = lv_l;
	return out;
}

Array SWBeatGlue::get_sub_layout() const {
	const int32_t S = (int32_t)subw.size();
	PackedInt32Array a;
	a.resize((int64_t)S * 3);
	for (int32_t i = 0; i < S; ++i) {
		a[i * 3 + 0] = subw[(size_t)i];
		a[i * 3 + 1] = subslots[(size_t)i];
		a[i * 3 + 2] = subregs[(size_t)i];
	}
	return a;
}

// 一相位整拍本体：只碰成员 vector 与裸指针（子线程安全）。
void SWBeatGlue::_beat_core(int32_t p_clk, bool p_high, const std::vector<int64_t *> &p64,
		const std::vector<uint8_t *> &p8, const uint8_t *p_st, bool p_log) {
	const int32_t clk = p_clk;
	const bool high = p_high;
	const uint8_t *st = p_st;
	const int32_t G = (int32_t)glues.size();
	// 每相位清脏（与 _io_dirty 每次 flush 后清空同口径）
	std::fill(edirty.begin(), edirty.end(), (uint8_t)0);
	std::fill(gdirty.begin(), gdirty.end(), (uint8_t)0);
	dirty_list.clear();
	std::fill(col.begin(), col.end(), -1);
	if (p_log) {
		lvl_log_ent.clear();
		lvl_log_link.clear();
	}

	// 组整拍：p64/p8 切到本组第 0 个子电路；steady 同理（_tick_all 内按组内下标查）
	auto tick_g = [&](int32_t g) {
		const int32_t b0 = gsub[(size_t)g];
		glues[(size_t)g]->tick_naked(p64.data() + (size_t)b0 * 6, p8.data() + (size_t)b0 * 3,
				subw[(size_t)b0], st + b0, gsub[(size_t)g + 1] - b0);
	};
	auto ent_read = [&](int32_t e, int32_t k) -> int32_t {
		return _site_read(e, k, p64);
	};
	auto led_color_of = [&](int32_t e) -> int32_t {
		const int32_t b3 = ent_read(e, 2) | (ent_read(e, 3) << 1) | (ent_read(e, 4) << 2);
		return ((b3 & 1) << 2) | (b3 & 2) | ((b3 & 4) >> 2);
	};
	auto mark_dirty = [&](int32_t e) {
		if (edirty[(size_t)e] == 0) {
			edirty[(size_t)e] = 1;
			dirty_list.push_back(e);
		}
		gdirty[(size_t)ent_group[(size_t)e]] = 1;
	};
	auto set_ent_lvl = [&](int32_t e, int32_t k, int32_t v) {
		if ((int32_t)ent_lvl[(size_t)e * 6 + (size_t)k] == v) {
			return;
		}
		ent_lvl[(size_t)e * 6 + (size_t)k] = (uint8_t)v;
		if (p_log) {
			lvl_log_ent.push_back(e * 6 + k);
			lvl_log_ent.push_back(v);
		}
	};
	auto set_link_lvl = [&](int32_t i, int32_t v) {
		if ((int32_t)dlvl[(size_t)i] == v) {
			return;
		}
		dlvl[(size_t)i] = (uint8_t)v;
		if (p_log) {
			lvl_log_link.push_back(i);
			lvl_log_link.push_back(v);
		}
	};

	// ① 全台写 clk：按字合并掩码整段写（值不变时零开销）；_lvl 镜像同步照旧逐台记
	for (const NameGroup &g : clk_group) {
		int64_t *buf = p64[(size_t)g.sub * 6];
		if (clk != 0) {
			buf[g.off] |= clk_mask[(size_t)g.first];
		} else {
			buf[g.off] &= ~clk_mask[(size_t)g.first];
		}
	}
	for (int32_t e = 0; e < n_ent; ++e) {
		ent_lvl[(size_t)e * 6] = (uint8_t)clk;
		if (p_log) {
			lvl_log_ent.push_back(e * 6);
			lvl_log_ent.push_back(clk);
		}
	}
	// ② 逐组求值（级联 / 环收敛与 tick_group 同一份实现）
	for (int32_t g = 0; g < G; ++g) {
		tick_g(g);
	}
	// ③ 读输出：data_out 全部台（p3 左邻要用），颜色只 LED 台
	//    批量口径：每个 (sub, off) 字每相位只取一次，组内逐台移位
	if (high) {
		_read_name(1, name_tmp0.data(), p64);
		for (int32_t e = 0; e < n_ent; ++e) {
			dout[(size_t)e] = name_tmp0[(size_t)e];
		}
		_read_name(2, name_tmp0.data(), p64);
		_read_name(3, name_tmp1.data(), p64);
		_read_name(4, name_tmp2.data(), p64);
		for (int32_t e = 0; e < n_ent; ++e) {
			if (ent_led[(size_t)e] != 0) {
				const int32_t b3 = (int32_t)name_tmp0[(size_t)e] | ((int32_t)name_tmp1[(size_t)e] << 1) |
						((int32_t)name_tmp2[(size_t)e] << 2);
				col[(size_t)e] = ((b3 & 1) << 2) | (b3 & 2) | ((b3 & 4) >> 2);
			}
		}
	}
	// ④ 方向链推送：sent 比对 → 接收方 _lvl 语义 → 真变才标脏
	for (int32_t i = 0; i < n_link; ++i) {
		const int32_t v = _seg_read(dspair, dsoff[(size_t)i], dsoff[(size_t)i + 1], dsbit[(size_t)i], p64);
		if (sent_val[(size_t)i] == v && sent_id[(size_t)i] == drid[(size_t)i]) {
			continue;
		}
		sent_val[(size_t)i] = v;
		sent_id[(size_t)i] = drid[(size_t)i];
		const uint8_t has = dlvl[(size_t)i];
		const bool changed = (has == 0xFF) ? (v != 0) : (((has != 0) ? 1 : 0) != v);
		if (has != 0xFF && !changed) {
			continue;
		}
		set_link_lvl(i, v);
		_seg_write(drpair, droff[(size_t)i], droff[(size_t)i + 1], drbit[(size_t)i], v, p64);
		if (changed) {
			mark_dirty(drent[(size_t)i]);
		}
	}
	// ⑤ p3 推格（仅高相位）：本台 led_in ← 左邻本相位刚落的 data_out
	if (high) {
		for (int32_t e = 0; e < n_ent; ++e) {
			if (ent_led[(size_t)e] == 0) {
				continue;
			}
			const int32_t lf = left_ent[(size_t)e];
			const int32_t din = (lf >= 0) ? (int32_t)dout[(size_t)lf] : 0;
			const uint8_t has = ent_lvl[(size_t)e * 6 + 5];
			const bool changed = (has == 0xFF) ? (din != 0) : (((has != 0) ? 1 : 0) != din);
			if (!changed) {
				continue;
			}
			_site_write(e, 5, din, p64);
			set_ent_lvl(e, 5, din);
			mark_dirty(e);
		}
	}
	// ⑥ 脏组回算一次（每相位只一次，与 _flush_io_dirty 同口径）
	for (int32_t g = 0; g < G; ++g) {
		if (gdirty[(size_t)g] != 0) {
			tick_g(g);
		}
	}
	// ⑦ 脏台补色：与 _flush_io_dirty 里的 _refresh_led_color 同口径
	for (int32_t e = 0; e < n_ent; ++e) {
		if (edirty[(size_t)e] != 0 && ent_led[(size_t)e] != 0) {
			col[(size_t)e] = led_color_of(e);
		}
	}
}

bool SWBeatGlue::beat_raw(int32_t p_clk, bool p_high, const std::vector<int64_t *> &p64,
		const std::vector<uint8_t *> &p8, const uint8_t *p_st) {
	const int32_t S = (int32_t)subw.size();
	if (!ready || S <= 0 || n_ent <= 0 || p_st == nullptr) {
		return false;
	}
	if ((int32_t)p64.size() < S * 6 || (int32_t)p8.size() < S * 3) {
		return false;
	}
	_beat_core(p_clk, p_high, p64, p8, p_st, false);
	return true;
}