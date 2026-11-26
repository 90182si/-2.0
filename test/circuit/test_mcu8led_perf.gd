extends GutTest

# 测试场景：1 个 MCU 带 8 个 LED（mcu1124 + 8×led1124_210），跑 2400 个周期，
# 统计装载 / 上升沿 / 下降沿 / 各阶段耗时，导出表格。
#
# 跑法（只跑这个文件）：
#   powershell -NoProfile -ExecutionPolicy Bypass -File tools\gut_run\run_tests.ps1 -Test mcu8led_perf -Timeout 600
# 或者直接：
#   & 'G:\Godot_v4.7.2-stable_win64\Godot_v4.7.2-stable_win64_console.exe' --headless --path . `
#       -s addons/gut/gut_cmdln.gd -gprefix=test_mcu8led_perf -gexit
#
# 产物：
#   test/data/perf_out/mcu8led_perf.md   （表格）
#   test/data/perf_out/mcu8led_perf.csv  （原始微秒，可自己重算）

const PERF_SCENE := preload("res://test/circuit/mcu8led_perf_scene.gd")
# 与 mcu8led_perf_scene.gd 里的常量一致（preload 出来的脚本常量在断言里当 String 解析，这里各存一份）
const NPERIODS: int = 2400
const REPEAT: int = 5


func test_mcu_8led_2400_periods_profile() -> void:
	var sc = PERF_SCENE.new()
	var s: Dictionary = sc.run_all()

	# 场景没搭起来（缺 .swcir / 绑定失败）：直接失败，不能假通过
	assert_eq(str(s.get("error", "")), "", "场景搭建失败: " + str(s.get("error", "")))
	assert_true(s["failures"].is_empty(), "场景运行中有失败项: " + str(s["failures"]))

	var res: Array = s.get("results", [])
	assert_eq(res.size(), REPEAT, "轮次数不对")
	# 每轮必须是严格 2400 个周期（tick_high 每周期只调一次 → perf_beats 应当正好是周期数）
	assert_eq(int(res[0]["n"]), NPERIODS, "每轮周期数不对")
	assert_true(bool(s.get("parity", false)), "tick_once 与 tick_high+tick_low 的电路状态不一致")

	# 电路真的在走：判据是「MCU 推给 LED 的 led_in 数据线在翻」。
	# 不用 led_changes：led1124_210 存档里三个 led_out_* 接口落在同一个 28 格网络里，
	# 网络内只有非门 + 1bit寄存器、没有任何输入接口，与 led_in 完全不通，颜色恒为 0。
	# 这是存档本身的接法（详见 mcu8led_perf.md 的 §5），不是本场景的问题。
	var flips: int = 0
	for r in res:
		flips += int(r.get("in_changes", 0))
	assert_gt(flips, 0, "2400 个周期里 MCU 没往 LED 推过任何数据线变化，链子没通")

	var paths: Dictionary = sc.write_outputs(s)
	assert_true(FileAccess.file_exists(str(paths["md"])), "表格没写出来: " + str(paths["md"]))
	gut.p(str(s.get("error", "")))
	gut.p(sc.to_markdown(s))
	pass_test("耗时明细见 test/data/perf_out/mcu8led_perf.md")
	sc = null