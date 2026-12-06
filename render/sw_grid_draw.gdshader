shader_type canvas_item;
uniform sampler2D srcImg;
// 实例自带的图集 rect 是「全分辨率像素」坐标；换 LOD 图集时等比放大 rect 坐标。
// 只改这个 uniform 不会动实例缓冲，建筑不会重绘。
uniform float atlas_scale = 1.0;
// 图集 rect 纹理：2×N RGBAF，texel[styleId, row] = (x, y, w, h)，row0=off/低帧、row1=on/高帧。
uniform sampler2D styleTex;
// 信号电平纹理：TEX_COLS×TEX_ROWS R8，texel[netId] = 0/1。custom_data.y 即 net_id。
uniform sampler2D signalBits;
// 调色板纹理：2×P RGBA8，texel(level, palette_id) = low/high 绝对色。custom_data.z 即 palette_id。
uniform sampler2D paletteTex;
// LED 颜色纹理：4096 列 RGBA8 网格，texel[颜色槽] = 当前 LED 颜色。
// 仅帧建筑且 flags bit1 置位（LED）时采样，custom_data.z 即颜色槽号。
uniform sampler2D ledColorTex;
uniform int ledCols = 4096;     // 必须与 SWLedColorTexture.COLS 逐字一致
uniform int signalCols = 4096;   // 必须与 SWSignalTexture.TEX_COLS 逐字一致
// LOD 冻结开关：1.0 时连线统一 HIGH 色（等价旧 LOD 冻结语义，由 SwAtlas 按 is_lod_active 设置）。
// 仅作用于非帧分支（连线/端子信号色）；帧建筑（LED/寄存器/非门/按钮）不冻结，任何 LOD 下显示最新电平。
uniform float signalFrozen = 0.0;
// LOD 淡入淡出：fade_mix>0 时把 srcImg（旧档）与 fadeImg（新档）按 mix 混合。
// 两档各自用自己的 atlas 缩放（fade_scale），rect 仍是全分辨率像素坐标。
uniform sampler2D fadeImg;
uniform float fade_scale = 1.0;
uniform float fade_mix : hint_range(0.0, 1.0) = 0.0;
// 图集里格子之间的空隙（全分辨率像素）：等于「格子间距 - 格子边长」的那圈透明边。
// 采样贴住 rect 边界时夹到空隙里的一半，既不留缝也不采到隔壁格。
// 不随 LOD 档缩放（LOD 图的空隙按同一比例已缩到 1/sc）。
uniform float atlas_gutter_px = 1.0;
// 设备像素吸附：全分辨率图集 1 像素在屏幕上占多少设备像素（相机 zoom × 图集缩放）。
// >0 时把图集 rect 边界吸附到设备像素上，格子边界不压在亚像素上被削掉半像素。
// 0 = 不吸附（拿不到视口时）。
uniform float atlas_snap_px = 0.0;
varying vec4 custom_data;

// 按给定图集/缩放把实例 rect 换算成采样 uv（含防缝夹取），LOD 交叉淡化两档共用。
// 旧做法是把采样框按 0.5*sc 像素往里缩：缩得越多格子画得越小，LOD 档边缘像被削掉一圈。
// 现在采样贴住 rect 边界，只在贴边 uv 落到图集空隙上时夹回空隙内侧半个 texel。
vec2 atlas_uv(sampler2D tex, float sc, vec4 rect, vec2 uv) {
	float beginX = rect.x / sc;
	float beginY = rect.y / sc;
	float width = rect.z / sc;
	float height = rect.w / sc;
	// 吸附到设备像素：边界先乘「图集像素/设备像素」取整再还原，避免格边落在半个设备像素上
	if (atlas_snap_px > 0.0) {
		float unit = atlas_snap_px / sc;
		beginX = floor(beginX * unit + 0.5) / unit;
		beginY = floor(beginY * unit + 0.5) / unit;
	}
	vec2 texSize = vec2(textureSize(tex, 0));
	// 贴边采样最多前进半个 texel，保证落在 rect 内而不是隔壁格
	float inset = 0.5 / max(max(width, height), 1.0);
	vec2 u = clamp(uv, vec2(inset), vec2(1.0 - inset));
	vec2 o;
	o.x = mix(beginX, beginX + width, u.x) / texSize.x;
	o.y = mix(beginY, beginY + height, u.y) / texSize.y;
	// 夹进本格内部的图集空隙（全分辨率像素换算到本档）：只防采到邻格，
	// 不按 uv 推，所以格子照样画满整个 rect，不会被削小一圈
	float gutter = max(min(atlas_gutter_px, min(width, height) * 0.4), 0.0) / sc;
	vec2 lo = vec2(beginX, beginY) / texSize + vec2(gutter) / texSize;
	vec2 hi = vec2(beginX + width, beginY + height) / texSize - vec2(gutter) / texSize;
	o = clamp(o, min(lo, hi), max(lo, hi));
	return o;
}

void vertex() {
	custom_data = INSTANCE_CUSTOM;
}

void fragment() {
	vec4 color = COLOR;
	// custom_data = [style_id, net_id, palette_id, flags]
	// 判负必须用原始 float 符号（int(-1.0+0.5)==0 会绕过哨兵判定，曾踩坑）
	float stylef = custom_data.x;
	float netf = custom_data.y;
	// flags 位 0：帧部件（LED/寄存器/非门/按钮的亮灭主体）。
	// 帧选择电平来自信号纹理帧槽（custom_data.y），颜色不乘调色板（图集帧自带绝对色）
	bool is_frame = mod(custom_data.w, 2.0) > 0.5;
	// flags 位 1：LED（8 色由颜色纹理绝对驱动，custom_data.z = 颜色槽号）
	bool is_led = mod(custom_data.w, 4.0) >= 1.5;
	if (stylef < 0.0) {
		// 未登记的 style 哨兵（惰性注册下正常路径不会出现）
		COLOR = vec4(1.0, 0.0, 1.0, 0.5);
	} else {
		int sid = int(stylef + 0.5);
		vec4 rect;
		if (is_frame) {
			// 帧选择：帧槽电平 → 选 on(1)/off(0) 行。
			// 帧切换零上传（只写 64KB 信号纹理），LOD 冻结不适用于帧建筑：
			// 寄存器/LED/非门/按钮必须任何 LOD 下都显示最新电平（与「冻结期间信号纹理照常更新」一致）。
			int fid = int(netf + 0.5);
			float lv = texelFetch(signalBits, ivec2(fid % signalCols, fid / signalCols), 0).r;
			int row = int(lv + 0.5);
			rect = texelFetch(styleTex, ivec2(sid, row), 0);
			if (is_led) {
				// LED 8 色：颜色由颜色纹理绝对驱动（改色只写一个 texel）；
				// 实例 COLOR 只承载选中/环路底色，乘上来即可
				int cslot = int(custom_data.z + 0.5);
				vec4 lc = texelFetch(ledColorTex, ivec2(cslot % ledCols, cslot / ledCols), 0);
				color = lc * COLOR;
			}
		} else {
			rect = texelFetch(styleTex, ivec2(sid, 0), 0);
			if (is_led) {
				// 非帧 LED（机器人场景灯珠，图集帧恒 off）：颜色同样由颜色纹理绝对驱动。
				// custom_data.z = 颜色槽号；实例 COLOR 只承载选中/环路底色。
				int cslot = int(custom_data.z + 0.5);
				vec4 lc = texelFetch(ledColorTex, ivec2(cslot % ledCols, cslot / ledCols), 0);
				color = lc * COLOR;
			} else if (netf >= 0.0) {
				// 信号色：net_id >= 0 时最终显示色 = 图集像素 × palette[level] × 实例 COLOR
				// 三层里只有 palette 是绝对色（GetWireColor），实例 COLOR 烘焙为 tint（白/选中/环路），不得再乘绝对色。
				int nid = int(netf + 0.5);
				float lv = signalFrozen > 0.5 ? 1.0 : texelFetch(signalBits, ivec2(nid % signalCols, nid / signalCols), 0).r;
				int level = int(lv + 0.5);
				int pal = int(custom_data.z + 0.5);
				vec4 sig = texelFetch(paletteTex, ivec2(level, pal), 0);
				color = sig * COLOR;
			}
		}
		vec4 srcColor = texture(srcImg, atlas_uv(srcImg, atlas_scale, rect, UV));
		// LOD1↔LOD2 过渡：旧档→新档交叉淡化（SwAtlas 在 FADE 期间驱动 fade_mix）
		if (fade_mix > 0.0) {
			vec4 fadeColor = texture(fadeImg, atlas_uv(fadeImg, fade_scale, rect, UV));
			srcColor = mix(srcColor, fadeColor, fade_mix);
		}
		srcColor.rgb = srcColor.rgb*color.rgb;
		srcColor.a = srcColor.a*color.a;
		COLOR = srcColor;
	}
}
