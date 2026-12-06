#include <gdextension_interface.h>
#include <godot_cpp/core/class_db.hpp>
#include <godot_cpp/core/defs.hpp>
#include <godot_cpp/godot.hpp>

#include "sw_anim_batch.h"
#include "sw_beat_act.h"
#include "sw_beat_detect.h"
#include "sw_bit_batch_eval.h"
#include "sw_bit_batch_glue.h"
#include "sw_beat_glue.h"
#include "sw_beat_runner.h"
#include "sw_dir_link_glue.h"
#include "sw_io_batch_glue.h"
#include "sw_expr_eval.h"
#include "sw_gate_eval.h"
#include "sw_robot_beat.h"
#include "sw_circuit_jit.h"
#include "sw_circuit_runner.h"
#include "sw_verilator_sim.h"

using namespace godot;

void initialize_sw_expr_eval_module(ModuleInitializationLevel p_level) {
	if (p_level != MODULE_INITIALIZATION_LEVEL_SCENE) {
		return;
	}
	GDREGISTER_CLASS(SWExprEval);
	//万级机器人动画层：插值 + 实例缓冲改写
	GDREGISTER_CLASS(SWAnimBatch);
	//布尔网表求值：机器人每拍跑两次 tick 的热路径
	GDREGISTER_CLASS(SWGateEval);
	//位平面批量求值：同一份网表 N 台共享，_eval 三重循环下沉（~15×）
	GDREGISTER_CLASS(SWBitBatchEval);
	//组级高相位胶水：flush/fill/两次转置/多子电路整拍收进一次跨语言调用
	GDREGISTER_CLASS(SWBitBatchGlue);
	//数据链物品组级胶水：多子电路整拍 + 级联/环收敛 + 输出提取收进一次跨语言调用
	GDREGISTER_CLASS(SWIoBatchGlue);
	//方向链 SoA 原生扫描：读发送方输出位 + sent 比对 + 收集变更收进 C++ 持久 SoA
	GDREGISTER_CLASS(SWDirLinkGlue);
	//整拍 + 实体镜像：一相位的 clk/求值/方向链/p3/脏组回算收成一次调用
	GDREGISTER_CLASS(SWBeatGlue);
	//数据链后台 runner：整拍搬到子线程一直跑，主线程帧刷新只 poll 快照
	GDREGISTER_CLASS(SWBeatRunner);
	//低相位动作执行整批下沉：掩码解码 / 占格搬移 / 推箱一次跑完
	GDREGISTER_CLASS(SWBeatAct);
	//逐台检测码批量化：占格表查询 / 方位换算 / 码组装一次跑完
	GDREGISTER_CLASS(SWBeatDetect);
	//整拍下沉：高 clk 下逐台单拍 33us 的「字符串查表 + 跨语言」胶水全收进 C++
	GDREGISTER_CLASS(SWRobotBeat);
	//子线程 JIT 电路仿真（S0）：x64 机器码编译布尔网表
	GDREGISTER_CLASS(SWCircuitJit);
	GDREGISTER_CLASS(SWCircuitRunner);
	GDREGISTER_CLASS(SWVerilatorSim);
}

void uninitialize_sw_expr_eval_module(ModuleInitializationLevel p_level) {
	if (p_level != MODULE_INITIALIZATION_LEVEL_SCENE) {
		return;
	}
}

extern "C" {
GDExtensionBool GDE_EXPORT sw_expr_eval_library_init(
		GDExtensionInterfaceGetProcAddress p_get_proc_address,
		const GDExtensionClassLibraryPtr p_library,
		GDExtensionInitialization *r_initialization) {
	GDExtensionBinding::InitObject init_obj(p_get_proc_address, p_library, r_initialization);
	init_obj.register_initializer(initialize_sw_expr_eval_module);
	init_obj.register_terminator(uninitialize_sw_expr_eval_module);
	init_obj.set_minimum_library_initialization_level(MODULE_INITIALIZATION_LEVEL_SCENE);
	return init_obj.init();
}
}
