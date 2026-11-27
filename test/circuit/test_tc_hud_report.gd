extends GutTest

# Phase C UI 验收：时序面板的 TC 时序分析读数（指南 §8）。
# 直接驱动 SWRobotHudLayer._refresh_tc_report（不搭整场景）：
# 用假 entity/bundle 喂一个真实 TC 内核，断言标签文本/可见性/状态色。

const HUD := preload("res://view/hud/sw_robot_hud_layer.gd")
const TCSim := preload("res://domain/circuit/sim/tc/sw_tc_sim.gd")
const CounterTest := preload("res://test/circuit/test_tc_counter.gd")


class FakeBundle:
	extends RefCounted
	var tc = null
	var use_tc: bool = true


class FakeEntity:
	extends RefCounted
	var bundle = null
	func has_bundle() -> bool:
		return bundle != null


func _mk_hud():
	var hud = HUD.new()
	autofree(hud)
	var lbl := Label.new()
	autofree(lbl)
	hud.set("_timing_tc_report", lbl)
	return hud


func _mk_entity(sim):
	var b := FakeBundle.new()
	b.tc = sim
	var e := FakeEntity.new()
	e.bundle = b
	return e


func _sync_counter_sim():
	var ct = CounterTest.new()
	autofree(ct)
	var sim = TCSim.new()
	sim.setup(ct._nl_sync_counter8(), [1])
	sim.add_clock(1, 10, 0)
	sim.settle()
	return sim


func _nl_ring3() -> SWNetlist:
	var b = CounterTest.Builder.new()
	b.net(1)
	b.net(2)
	b.net(3)
	b.not_gate(1, 2)
	b.not_gate(2, 3)
	b.not_gate(3, 1)
	return b.finalize()


func test_report_shows_critical_path_green() -> void:
	var hud = _mk_hud()
	var sim = _sync_counter_sim()
	var e = _mk_entity(sim)
	hud.call("_refresh_tc_report", e)
	var lbl: Label = hud.get("_timing_tc_report")
	assert_true(lbl.visible, "TC 激活时读数应可见")
	assert_true(lbl.text.contains("TC时序[绿]"), "同步计数器应为绿: " + lbl.text)
	assert_true(lbl.text.contains("关键路径"), "应显示关键路径: " + lbl.text)
	assert_true(lbl.text.contains("延迟10 tick"), "关键路径延迟 10: " + lbl.text)
	assert_true(lbl.text.contains("周期20 余量10"), "周期 20 余量 10: " + lbl.text)


func test_report_hidden_when_tc_off() -> void:
	var hud = _mk_hud()
	var e = _mk_entity(null)   # bundle.tc == null
	hud.call("_refresh_tc_report", e)
	var lbl: Label = hud.get("_timing_tc_report")
	assert_false(lbl.visible, "TC 关闭时读数应隐藏")
	assert_eq(String(hud.get("_timing_tc_report_key")), "", "缓存键应清空")


func test_report_hidden_without_bundle() -> void:
	var hud = _mk_hud()
	var e := FakeEntity.new()   # bundle == null
	hud.call("_refresh_tc_report", e)
	var lbl: Label = hud.get("_timing_tc_report")
	assert_false(lbl.visible)


func test_report_ring_frequency() -> void:
	var hud = _mk_hud()
	var sim = TCSim.new()
	sim.setup(_nl_ring3())
	var e = _mk_entity(sim)
	hud.call("_refresh_tc_report", e)
	var lbl: Label = hud.get("_timing_tc_report")
	assert_true(lbl.visible)
	assert_true(lbl.text.contains("环振"), "应显示环振: " + lbl.text)
	assert_true(lbl.text.contains("3级环"), "3 级环: " + lbl.text)
	assert_true(lbl.text.contains("33.3MHz"), "f=1000/(2·3·5)=33.3MHz: " + lbl.text)


func test_report_no_register_path() -> void:
	var hud = _mk_hud()
	var b = CounterTest.Builder.new()
	b.net(1)
	b.net(2)
	b.not_gate(1, 2)
	var sim = TCSim.new()
	sim.setup(b.finalize())
	var e = _mk_entity(sim)
	hud.call("_refresh_tc_report", e)
	var lbl: Label = hud.get("_timing_tc_report")
	assert_true(lbl.visible)
	assert_true(lbl.text.contains("无寄存器路径"), "纯组合电路: " + lbl.text)


func test_report_cache_key_set() -> void:
	var hud = _mk_hud()
	var sim = _sync_counter_sim()
	var e = _mk_entity(sim)
	hud.call("_refresh_tc_report", e)
	var key: String = hud.get("_timing_tc_report_key")
	assert_false(key.is_empty(), "首次刷新应写入缓存键")
	# 再刷一次：键不变（拓扑静态，不重算）
	hud.call("_refresh_tc_report", e)
	assert_eq(String(hud.get("_timing_tc_report_key")), key, "同一 bundle+tc 缓存键不变")


func test_report_red_violation() -> void:
	# 拉长组合链制造建立违例：Q0→9 级 NOT→D1，周期 6（hp=3）→ 超 3 tick 红。
	var hud = _mk_hud()
	var b2 = CounterTest.Builder.new()
	b2.net(1)
	b2.net(2)
	b2.net(3)
	for i in 9:
		b2.net(10 + i)
	b2.reg(1, 1, 2)          # dff0: clk=1, d=1(浮空0), q=2
	var prev: int = 2
	for i in 9:
		b2.not_gate(prev, 10 + i)
		prev = 10 + i
	b2.reg(1, prev, 3)       # dff1: clk=1, d=末级, q=3
	var sim = TCSim.new()
	sim.setup(b2.finalize())
	sim.add_clock(1, 3, 0)   # 周期 6
	var e = _mk_entity(sim)
	hud.call("_refresh_tc_report", e)
	var lbl: Label = hud.get("_timing_tc_report")
	assert_true(lbl.visible)
	assert_true(lbl.text.contains("TC时序[红]"), "9 级链周期 6 应红: " + lbl.text)
	assert_true(lbl.text.contains("超3 tick"), "超出量 3: " + lbl.text)
	assert_true(lbl.text.contains("建立违例"), "应标建立违例: " + lbl.text)