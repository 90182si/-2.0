#include "sw_verilator_sim.h"

#include <godot_cpp/core/class_db.hpp>
#include <godot_cpp/core/error_macros.hpp>

#include <cstring>

#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#else
#include <dlfcn.h>
#endif

using namespace godot;

// 与 tools/verilator/sim.h 保持一致。这里刻意不 #include 那个头：
// 它放在 tools/ 下，不在 GDExtension 的 include 路径里，而本壳只需要
// 版本号与结构体布局（全是 int32 + 指针），手抄一份反而更稳。
namespace {
constexpr int32_t SIM_ABI_VERSION = 1;

// swsim_header 的内存布局：4 个 int32
struct SimHeader {
	int32_t abi_version;
	int32_t in_count;
	int32_t out_count;
	int32_t reserved;
};

// 函数指针类型。用模板包一层把 void* 转成具体签名，避免到处写 cast。
template <typename T>
inline T as_fn(void *p) {
	return reinterpret_cast<T>(p);
}

void *lib_open(const String &path, String &err) {
#ifdef _WIN32
	void *h = reinterpret_cast<void *>(LoadLibraryW(reinterpret_cast<LPCWSTR>(path.utf16().get_data())));
	if (!h) {
		err = "LoadLibrary 失败（GetLastError=" + String::num_int64((int64_t)GetLastError()) + "）：" + path;
	}
	return h;
#else
	void *h = dlopen(path.utf8().get_data(), RTLD_NOW);
	if (!h) {
		err = String("dlopen 失败：") + dl_error_string();
	}
	return h;
#endif
}

void *lib_sym(void *h, const char *name) {
#ifdef _WIN32
	return reinterpret_cast<void *>(GetProcAddress(reinterpret_cast<HMODULE>(h), name));
#else
	return dlsym(h, name);
#endif
}
} // namespace

void SWVerilatorSim::_bind_methods() {
	ClassDB::bind_method(D_METHOD("attach", "path"), &SWVerilatorSim::attach);
	ClassDB::bind_method(D_METHOD("detach"), &SWVerilatorSim::detach);
	ClassDB::bind_method(D_METHOD("is_ready"), &SWVerilatorSim::is_ready);
	ClassDB::bind_method(D_METHOD("get_in_count"), &SWVerilatorSim::get_in_count);
	ClassDB::bind_method(D_METHOD("get_out_count"), &SWVerilatorSim::get_out_count);
	ClassDB::bind_method(D_METHOD("get_path"), &SWVerilatorSim::get_path);
	ClassDB::bind_method(D_METHOD("get_last_error"), &SWVerilatorSim::get_last_error);
	ClassDB::bind_method(D_METHOD("port_index", "name", "is_output"), &SWVerilatorSim::port_index);
	ClassDB::bind_method(D_METHOD("reset"), &SWVerilatorSim::reset);
	ClassDB::bind_method(D_METHOD("set_in", "idx", "val"), &SWVerilatorSim::set_in);
	ClassDB::bind_method(D_METHOD("set_in_quiet", "idx", "val"), &SWVerilatorSim::set_in_quiet);
	ClassDB::bind_method(D_METHOD("tick"), &SWVerilatorSim::tick);
	ClassDB::bind_method(D_METHOD("get_out", "idx"), &SWVerilatorSim::get_out);
	ClassDB::bind_method(D_METHOD("step", "in_vals"), &SWVerilatorSim::step);
	ClassDB::bind_method(D_METHOD("read_outputs"), &SWVerilatorSim::read_outputs);
}

SWVerilatorSim::~SWVerilatorSim() {
	_detach();
}

void SWVerilatorSim::_detach() {
	if (sim && fn_destroy) {
		as_fn<void (*)(void *)>(fn_destroy)(sim);
		sim = nullptr;
	}
	if (module) {
#ifdef _WIN32
		FreeLibrary(reinterpret_cast<HMODULE>(module));
#else
		dlclose(module);
#endif
		module = nullptr;
	}
	fn_create = nullptr;
	fn_destroy = nullptr;
	fn_header = nullptr;
	fn_port_index = nullptr;
	fn_reset = nullptr;
	fn_set_in = nullptr;
	fn_get_out = nullptr;
	fn_tick = nullptr;
	in_count = 0;
	out_count = 0;
	in_vals.clear();
	out_vals.clear();
}

bool SWVerilatorSim::attach(const String &p_path) {
	_detach();
	path = p_path;
	last_error = "";

	module = lib_open(p_path, last_error);
	if (!module) {
		return false;
	}

	// 逐个取符号，而不是走 swsim_get_api 的结构体透传：
	//   1. 结构体布局跨 ABI 版本容易被编译器 padding 改变，逐个取符号更稳；
	//   2. 缺哪个符号能直接报出名字，排错成本低得多。
	fn_create = lib_sym(module, "swsim_create");
	fn_destroy = lib_sym(module, "swsim_destroy");
	fn_header = lib_sym(module, "swsim_header");
	fn_port_index = lib_sym(module, "swsim_port_index");
	fn_reset = lib_sym(module, "swsim_reset");
	fn_set_in = lib_sym(module, "swsim_set_in");
	fn_get_out = lib_sym(module, "swsim_get_out");
	fn_tick = lib_sym(module, "swsim_tick");
	if (!fn_create || !fn_destroy || !fn_header || !fn_port_index || !fn_reset ||
			!fn_set_in || !fn_get_out || !fn_tick) {
		last_error = "模型 DLL 缺少一个或多个 swsim_* 符号";
		_detach();
		return false;
	}

	sim = as_fn<void *(*)()>(fn_create)();
	if (!sim) {
		last_error = "swsim_create 返回空";
		_detach();
		return false;
	}

	SimHeader hdr{};
	as_fn<void (*)(void *, SimHeader *)>(fn_header)(sim, &hdr);
	if (hdr.abi_version != SIM_ABI_VERSION) {
		last_error = "模型自报 abi_version=" + String::num_int64(hdr.abi_version) + "，期望 " + String::num_int64(SIM_ABI_VERSION);
		_detach();
		return false;
	}
	in_count = hdr.in_count;
	out_count = hdr.out_count;
	in_vals.assign((size_t)MAX(0, in_count), 0);
	out_vals.assign((size_t)MAX(0, out_count), 0);
	reset();
	return true;
}

void SWVerilatorSim::detach() {
	_detach();
}

int32_t SWVerilatorSim::port_index(const String &p_name, bool p_is_output) const {
	if (!sim || !fn_port_index) {
		return -1;
	}
	// 传 UTF-8 给 C 侧；名字都是 sanitize 过的 ASCII，不会有异常编码
	CharString cs = p_name.utf8();
	return as_fn<int32_t (*)(void *, const char *, int32_t)>(fn_port_index)(sim, cs.get_data(), p_is_output ? 1 : 0);
}

void SWVerilatorSim::reset() {
	if (!sim || !fn_reset) {
		return;
	}
	as_fn<void (*)(void *)>(fn_reset)(sim);
	in_vals.assign((size_t)MAX(0, in_count), 0);
}

void SWVerilatorSim::set_in(int32_t p_idx, int32_t p_val) {
	if (!sim || !fn_set_in || p_idx < 0 || p_idx >= in_count) {
		return;
	}
	in_vals[(size_t)p_idx] = p_val ? 1 : 0;
	as_fn<void (*)(void *, int32_t, int32_t)>(fn_set_in)(sim, p_idx, p_val ? 1 : 0);
}

void SWVerilatorSim::set_in_quiet(int32_t p_idx, int32_t p_val) {
	if (!sim || !fn_set_in || p_idx < 0 || p_idx >= in_count) {
		return;
	}
	in_vals[(size_t)p_idx] = p_val ? 1 : 0;
	as_fn<void (*)(void *, int32_t, int32_t)>(fn_set_in)(sim, p_idx, p_val ? 1 : 0);
}

void SWVerilatorSim::tick() {
	if (!sim || !fn_tick) {
		return;
	}
	as_fn<void (*)(void *)>(fn_tick)(sim);
	if (fn_get_out) {
		for (int32_t i = 0; i < out_count; ++i) {
			out_vals[(size_t)i] = as_fn<int32_t (*)(void *, int32_t)>(fn_get_out)(sim, i) ? 1 : 0;
		}
	}
}

int32_t SWVerilatorSim::get_out(int32_t p_idx) {
	if (!sim || !fn_get_out || p_idx < 0 || p_idx >= out_count) {
		return 0;
	}
	// 直问模型，不读 out_vals 缓存：
	// 组合输出会随 set_in 立刻变化，缓存只在 tick 里刷新，读缓存会读到旧值。
	const int32_t v = as_fn<int32_t (*)(void *, int32_t)>(fn_get_out)(sim, p_idx);
	out_vals[(size_t)p_idx] = v ? 1 : 0;
	return v ? 1 : 0;
}

PackedInt32Array SWVerilatorSim::step(const PackedInt32Array &p_in_vals) {
	PackedInt32Array out;
	if (!sim) {
		return out;
	}
	const int32_t n = in_count;
	const int32_t m = MAX(0, (int32_t)p_in_vals.size());
	for (int32_t i = 0; i < n; ++i) {
		const int32_t v = i < m ? (p_in_vals[i] ? 1 : 0) : 0;
		in_vals[(size_t)i] = v;
		as_fn<void (*)(void *, int32_t, int32_t)>(fn_set_in)(sim, i, v);
	}
	as_fn<void (*)(void *)>(fn_tick)(sim);
	out.resize(out_count);
	for (int32_t i = 0; i < out_count; ++i) {
		const int32_t v = as_fn<int32_t (*)(void *, int32_t)>(fn_get_out)(sim, i) ? 1 : 0;
		out_vals[(size_t)i] = v;
		out.set(i, v);
	}
	return out;
}

PackedInt32Array SWVerilatorSim::read_outputs() const {
	PackedInt32Array out;
	out.resize(out_count);
	for (int32_t i = 0; i < out_count; ++i) {
		out.set(i, out_vals[(size_t)i]);
	}
	return out;
}