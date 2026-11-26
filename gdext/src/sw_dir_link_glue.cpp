#include "sw_dir_link_glue.h"

#include <godot_cpp/core/class_db.hpp>
#include <godot_cpp/variant/utility_functions.hpp>

using namespace godot;

void SWDirLinkGlue::_bind_methods() {
	ClassDB::bind_method(D_METHOD("setup", "links"), &SWDirLinkGlue::setup);
	ClassDB::bind_method(D_METHOD("scan", "sender_words"), &SWDirLinkGlue::scan);
	ClassDB::bind_method(D_METHOD("reset_sent", "li"), &SWDirLinkGlue::reset_sent);
	ClassDB::bind_method(D_METHOD("is_ready"), &SWDirLinkGlue::is_ready);
	ClassDB::bind_method(D_METHOD("size"), &SWDirLinkGlue::size);
}

bool SWDirLinkGlue::setup(Array p_links) {
	ready = false;
	if (p_links.size() < 3) {
		return false;
	}
	PackedInt32Array a_swi = p_links[0];
	PackedInt32Array a_sbit = p_links[1];
	PackedInt64Array a_rid = p_links[2];
	const int n = a_swi.size();
	if (n <= 0 || a_sbit.size() != n || a_rid.size() != n) {
		return false;
	}
	swi.resize(n);
	sbit.resize(n);
	rid.resize(n);
	sent_val.resize(n);
	sent_id.resize(n);
	const int32_t *p_swi = a_swi.ptr();
	const int32_t *p_sbit = a_sbit.ptr();
	const int64_t *p_rid = a_rid.ptr();
	for (int i = 0; i < n; i++) {
		swi[i] = p_swi[i];
		sbit[i] = p_sbit[i];
		rid[i] = p_rid[i];
		sent_val[i] = -1; // 强制首推
		sent_id[i] = 0;
	}
	ready = true;
	return true;
}

PackedInt32Array SWDirLinkGlue::scan(PackedInt64Array p_sender_words) {
	PackedInt32Array out;
	if (!ready) {
		return out;
	}
	const int n = (int)swi.size();
	const int64_t *words = p_sender_words.ptr();
	const int wn = p_sender_words.size();
	out_buf.clear();
	for (int i = 0; i < n; i++) {
		const int wi = swi[i];
		if (wi < 0 || wi >= wn) {
			continue; // 字下标越界（重建中）：本相位跳过，安全
		}
		const int v = (int)((words[wi] >> sbit[i]) & 1);
		if (sent_val[i] == v && sent_id[i] == rid[i]) {
			continue; // 值与接收方都没变 → 不写
		}
		sent_val[i] = v;
		sent_id[i] = rid[i];
		out_buf.push_back(i);
		out_buf.push_back(v);
	}
	const int m = (int)out_buf.size();
	if (m > 0) {
		out.resize(m);
		int32_t *dst = out.ptrw();
		for (int i = 0; i < m; i++) {
			dst[i] = out_buf[i];
		}
	}
	return out;
}

void SWDirLinkGlue::reset_sent(int p_li) {
	if (p_li < 0 || p_li >= (int)swi.size()) {
		return;
	}
	sent_val[p_li] = -1;
	sent_id[p_li] = 0;
}