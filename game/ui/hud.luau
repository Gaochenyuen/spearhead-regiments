--!strict
-- 战斗 HUD 组合（阶段 2c）：把游戏状态 + ui_state 组合成引擎 UiTree。
-- 复刻旧 ui/src/interface/ui/hud.rs 布局，视觉参数用引擎 UiTheme/模板逐值。
-- 引擎只负责实例化与动作回传；本模块纯函数，不改状态。
--
-- ui_state 契约（由后续 flow 模块填充；default_ui_state() 给空缺省）：
--   selected      {team,label,air}|nil  选中单位
--   cargo_inspect label|nil             正在查看的载员
--   mode          string                normal|artillery|load|unload|…
--   smoke_pending/simul_mode/supply_mode/ranger_mode/unit_sight  bool
--   support_mode  string|nil            支援瞄准键
--   in_hq_supply/can_retreat            bool  可用性标志（rules 计算）
--   recruiting/deploying                bool  招募按钮可用 / 部署阶段
--   log_open      bool
--   logs          {{turn,text,kind}}    kind: good|warn|bad|combat|system|info
--   toasts        {{text,kind}}
--   fps/mode_text string|nil            顶栏附加文本
--   stats         table|nil             覆盖单位属性 {movement,vision,range,attack,armor,hit,weapon}
--   map_label     string|nil            覆盖地图名
--
-- 动作词汇（UiActionSpec.kind / payload.command）沿用旧 ui.json + GameCommand：
--   TogglePause/Save/LoadQuick/ToggleLog/ToggleHelp（顶栏）
--   Game{command=EndTurn|FinishDeploy|ToggleRecruit|ToggleSupportPanel|
--        SelectUnit|InspectCargo|UnloadCargo|CycleCarrierCargo|ClearCargoInspect|
--        SetMode|ToggleSmoke|Deploy|ToggleSupplyMode|HqResupply|ToggleMissile|
--        ToggleAa|BoardCargo|FocusSelected|Retreat}

local core = require("rules.core")
local catalog = require("content.catalog")

local M = {}

-- 主题（引擎 UiTheme 逐值，sRGBA 0..255）。
local T = {
	bg = { 7, 10, 14, 255 },
	panel = { 12, 18, 24, 235 },
	panel_light = { 24, 34, 44, 240 },
	border = { 70, 92, 108, 160 },
	accent = { 86, 184, 232, 255 },
	red = { 226, 96, 79, 255 },
	gold = { 216, 178, 92, 255 },
	green = { 104, 196, 128, 255 },
	text = { 217, 226, 234, 255 },
	muted = { 139, 152, 165, 255 },
	warn = { 240, 168, 72, 255 },
}

local function alpha(c: { number }, a: number): { number }
	return { c[1], c[2], c[3], a * 255 }
end

local function hp_color(ratio: number): { number }
	if ratio >= 0.66 then
		return T.green
	elseif ratio >= 0.34 then
		return T.gold
	end
	return T.red
end

-- 节点构造辅助 -------------------------------------------------------------

local function style(t: { [string]: any }?): { [string]: any }
	return t or {}
end

local function node(kind: string, st: { [string]: any }?, children: { any }?): { [string]: any }
	local s = style(st)
	local id = s.id
	s.id = nil
	return { kind = kind, id = id, style = s, children = children or {} }
end

local function text(content: string, size: number, color: { number }, id: string?): { [string]: any }
	return {
		kind = "text",
		id = id,
		text = { content = content, font_size = size, color = color },
	}
end

local function row(gap: number, children: { any }, justify: string?): { [string]: any }
	return node("node", {
		flex_direction = "row",
		align_items = "center",
		column_gap = gap,
		justify_content = justify,
	}, children)
end

local function col(gap: number, children: { any }): { [string]: any }
	return node("node", { flex_direction = "column", row_gap = gap }, children)
end

local function label(content: string, size: number, color: { number }, id: string?): { [string]: any }
	return { kind = "text", id = id, template = "label", text = { content = content, font_size = size, color = color } }
end

local function chip(content: string, color: { number }, id: string?): { [string]: any }
	return { kind = "node", id = id, template = "chip", text = { content = content, color = color } }
end

local function action(id: string, kind: string, payload: { [string]: any }?): { [string]: any }
	return { id = id, kind = kind, payload = payload or {} }
end

local function game_action(id: string, command: string, extra: { [string]: any }?): { [string]: any }
	local payload = { command = command }
	if extra then for k, v in pairs(extra) do payload[k] = v end end
	return action(id, "Game", payload)
end

-- 面板容器（旧 panel 视觉：bg panel / border α0.55 / 圆角 5 / block）。
local function panel(id: string, st: { [string]: any }, children: { any }): { [string]: any }
	local base = {
		position_type = "absolute",
		flex_direction = "column",
		border = { width = 1, color = alpha(T.border, 0.55) },
		background = T.panel,
		radius = 5,
		block = true,
	}
	for k, v in pairs(st) do base[k] = v end
	return { kind = "node", id = id, style = base, children = children }
end

-- 单位能力（旧 UnitKind 判定，用 catalog 数据）。
local function capabilities(u: any): { [string]: any }
	local k = core.kind_of(u)
	local faction = u.faction or "Us"
	local r = catalog.rules(k, faction)
	local st = catalog.stats(k, faction)
	local can_deploy = r.primary.needs_setup == true
	for _, w in ipairs(r.secondary or {}) do if w.needs_setup then can_deploy = true end end
	if r.tertiary and r.tertiary.needs_setup then can_deploy = true end
	return {
		attack = catalog.attack_for(k, faction) > 0,
		area = r.primary.area_hit ~= nil,
		deploy = can_deploy,
		supply = catalog.def(k.id).behavior == "Supply",
		capacity = (st.capacity or 0) > 0,
		missile = catalog.max_missile_ammo(k, faction) > 0,
		aa = catalog.max_aa_ammo(k, faction) > 0,
		id = k.id,
		loadout = catalog.squad_loadout(k),
	}
end

local function mode_name(u: any): string
	local k = core.kind_of(u)
	local l = catalog.squad_loadout(k)
	if l then
		if u.aa_mode then return catalog.profile("n", l.n).name end
		if u.missile_mode then return catalog.profile("m", l.m).name end
	end
	local r = catalog.rules(k, u.faction or "Us")
	if u.aa_mode and r.tertiary then return r.tertiary.name end
	if u.missile_mode and r.secondary then return r.secondary.name end
	return r.primary.name
end

-- 顶栏 ---------------------------------------------------------------------

local function difficulty_name(d: string): string
	if d == "Recruit" then return "新兵" end
	if d == "Regular" then return "常规" end
	if d == "Veteran" then return "老兵" end
	if d == "Elite" then return "精英" end
	return d
end

local function level_name(s: any): string
	if s.custom and s.custom.name then return s.custom.name end
	if s.level == "OpenField" then return "开阔地遭遇战" end
	if s.level == "VillageDefense" then return "村庄防守战" end
	return "自定义地图"
end

local function topbar(s: any, us: any): { [string]: any }
	local own = core.units_of(s, "Player")
	local available = 0
	for _, u in ipairs(own) do if u.actions_left > 0 then available += 1 end end
	local phase_text, phase_color
	if s.deploying then
		phase_text = string.format("部署阶段 · %d 点", (s.recruit_points or {}).Player or 0)
		phase_color = { 255, 196, 92, 255 }
	elseif s.phase == "Ai" then
		phase_text = "AI 行动中"
		phase_color = T.red
	else
		phase_text = string.format("蓝方阶段 · 剩余行动 %d", available)
		phase_color = T.accent
	end
	local night = s.map.time_of_day == "night"
	local map_label = us.map_label or level_name(s)
	local support = (s.support_points or {}).Player
	local support_text = if support then string.format("支援 · %d 点", support) else "支援 · 开战后发放"

	local left_children = {
		text("矛头部队", 19, T.text, "hud_title"),
		chip(string.format("第 %d 回合", math.max(1, s.turn)), if s.phase == "Player" then T.accent else T.red, "chip_turn"),
		chip(phase_text, phase_color, "chip_phase"),
		chip(map_label .. (if night then " · 夜晚" else " · 白天"), if night then { 150, 170, 230, 255 } else T.gold, "chip_map"),
		chip(support_text, T.warn, "chip_support"),
		label(string.format("AI 难度 %s", difficulty_name(s.ai_difficulty or "Regular")), 12, T.muted, "text_ai"),
	}
	if us.fps then table.insert(left_children, label(us.fps, 11, T.muted, "text_fps")) end
	if us.mode_text and us.mode_text ~= "" then
		table.insert(left_children, label(us.mode_text, 11.5, { 255, 196, 92, 255 }, "text_mode"))
	end

	local toolbar = {
		{ label = "菜单", kind = "TogglePause", id = "top_menu" },
		{ label = "存", kind = "Save", id = "top_save" },
		{ label = "读", kind = "LoadQuick", id = "top_load" },
		{ label = "日志", kind = "ToggleLog", id = "top_log" },
		{ label = "帮助", kind = "ToggleHelp", id = "top_help" },
	}
	local right_children = {}
	for _, b in ipairs(toolbar) do
		table.insert(right_children, {
			kind = "button", id = b.id, template = "toolbar_button_ghost",
			text = { content = b.label }, action = action(b.id, b.kind),
		})
	end
	if s.deploying then
		table.insert(right_children, {
			kind = "button", id = "top_start", template = "toolbar_button_primary",
			text = { content = "开战" }, action = game_action("top_start", "FinishDeploy"),
		})
	else
		table.insert(right_children, {
			kind = "button", id = "top_end_turn", template = "toolbar_button_primary",
			text = { content = "结束回合" }, action = game_action("top_end_turn", "EndTurn"),
		})
	end

	return {
		kind = "node", id = "topbar",
		style = {
			position_type = "absolute", top = 0, left = 0,
			width = "100%", height = 56,
			flex_direction = "row", justify_content = "space_between", align_items = "center",
			padding = { left = 16, right = 16 },
			border = { width = 0, color = alpha(T.border, 0.45) },
			background = { 5, 9, 11, 230 },
			block = true,
		},
		children = {
			row(8, left_children),
			row(6, right_children),
		},
	}
end

-- 左侧选中单位面板 ---------------------------------------------------------

local function stat_row(key: string, value: string): { [string]: any }
	return {
		kind = "node", template = "stat_row",
		text = { content = key },
		children = { text(value, 11.5, T.text) },
	}
end

local function unit_panel(s: any, us: any): { [string]: any }
	local children = {}
	local sel = us.selected
	local carrier = nil
	if sel then
		for _, u in ipairs(core.units_of(s, sel.team)) do
			if u.label == sel.label then carrier = u break end
		end
		if not carrier then
			for _, u in ipairs(core.board_units(s)) do
				if u.team == sel.team and u.label == sel.label then carrier = u break end
			end
		end
	end
	if not carrier then
		table.insert(children, label("未选择单位", 13, T.muted))
		table.insert(children, node("node", { margin = { top = 6 } }, {
			label("点击己方单位兵牌查看详情并行动。Tab 轮换可用单位。", 12, T.muted),
		}))
		return panel("unit_panel", { left = 16, top = 72, width = 330, max_height = "82%", padding = 12, overflow = { x = "visible", y = "scroll" } }, children)
	end

	local inspected = nil
	if us.cargo_inspect then
		for _, p in ipairs(carrier.passengers or {}) do
			if p.label == us.cargo_inspect then inspected = p break end
		end
	end
	local u = inspected or carrier
	local is_cargo = inspected ~= nil
	local team_color = if u.team == "Player" then T.accent else T.red
	local name = if is_cargo then core.name_with_label(u) else core.display_name(u)

	table.insert(children, row(0, {
		text(name, 16, team_color),
		label(if u.team == "Player" then "蓝方" else "红方", 11, T.muted),
	}, "space_between"))
	if is_cargo then
		table.insert(children, node("node", { margin = { top = 3 } }, {
			label(string.format("搭载于 %s", core.name_with_label(carrier)), 10.5, T.gold),
		}))
	end

	-- 血条 + 行动。
	local max = math.max(1, catalog.max_hp(core.kind_of(u), u.faction or "Us"))
	local ratio = math.clamp(u.hp / max, 0, 1)
	local action_max = catalog.action_count(core.kind_of(u))
	table.insert(children, node("node", { flex_direction = "column", row_gap = 3, margin = { bottom = 7 } }, {
		row(0, {
			label(string.format("结构 %d/%d", u.hp, max), 11, hp_color(ratio)),
			label(string.format("行动 %d/%d", u.actions_left, action_max), 11, if u.actions_left > 0 then T.gold else T.muted),
		}, "space_between"),
		node("node", { width = "100%", height = 6, background = { 0, 0, 0, 153 }, radius = 2 }, {
			node("node", { width = string.format("%d%%", ratio * 100), height = "100%", background = hp_color(ratio), radius = 2 }),
		}),
	}))

	-- 属性。
	local k = core.kind_of(u)
	local faction = u.faction or "Us"
	local st = us.stats or {
		movement = catalog.movement_for(k, faction),
		vision = core.vision_of(s, u),
		range = catalog.range_for(k, faction),
		attack = catalog.attack_for(k, faction),
		armor = catalog.armor_for(k, faction),
		hit = catalog.hit_rate_for(k, faction),
		weapon = mode_name(u),
	}
	table.insert(children, stat_row("移动", tostring(st.movement)))
	table.insert(children, stat_row("视野", tostring(st.vision)))
	table.insert(children, stat_row("射程", tostring(st.range)))
	table.insert(children, stat_row("攻击", string.format("%s/护甲 %s", tostring(st.attack), tostring(st.armor))))
	table.insert(children, stat_row("命中", string.format("%s%%", tostring(st.hit))))
	table.insert(children, stat_row("武器", tostring(st.weapon)))

	-- 弹药/状态。
	local status = {}
	local cap = capabilities(u)
	if cap.attack then table.insert(status, string.format("主武器弹药 %d/%d", u.ammo, core.max_ammo(u))) end
	if cap.missile then table.insert(status, string.format("副武器 %d/%d", u.missile_ammo, core.max_missile_ammo(u))) end
	if cap.aa then
		table.insert(status, string.format("%s %d/%d", if u.aa_mode then mode_name(u) else "第三武器", u.aa_ammo, core.max_aa_ammo(u)))
	end
	if cap.deploy then table.insert(status, if u.deployed then "已架设" else "未架设") end
	if #(carrier.passengers or {}) > 0 then table.insert(status, string.format("搭载 %d", #carrier.passengers)) end
	if us.smoke_pending then table.insert(status, "烟幕待发") end
	if us.mode == "unload" then table.insert(status, "卸下模式") end
	if us.simul_mode then table.insert(status, "同时攻击命令") end
	if us.supply_mode then table.insert(status, "补给模式") end
	if us.ranger_mode then table.insert(status, "测距/LOS 模式") end
	if u.suppressed then table.insert(status, string.format("被压制 ×%d", u.suppression_stacks or 0)) end
	if #status > 0 then
		table.insert(children, node("node", { margin = { top = 5, bottom = 5 } }, {
			label(table.concat(status, "  ·  "), 10, T.gold),
		}))
	end

	-- 搭载列表。
	if carrier.team == "Player" and #(carrier.passengers or {}) > 0 then
		table.insert(children, { kind = "node", template = "divider" })
		table.insert(children, label(string.format("搭载单位（%d）", #carrier.passengers), 11, T.accent))
		table.insert(children, label("点击查看详情；按 H 循环选择载员，按 J 卸下当前载员。", 10, T.muted))
		for _, p in ipairs(carrier.passengers) do
			local selected = us.cargo_inspect == p.label
			local pmax = math.max(1, catalog.max_hp(core.kind_of(p), p.faction or "Us"))
			table.insert(children, {
				kind = "button", id = "cargo_" .. p.label,
				style = {
					width = "100%", padding = { left = 6, right = 6, top = 3, bottom = 3 },
					margin = { top = 2 }, border = { width = 1, color = if selected then alpha(T.accent, 0.8) else alpha(T.border, 0.4) },
					flex_direction = "row", justify_content = "space_between",
					background = if selected then T.panel_light else { 10, 18, 23, 166 }, radius = 2,
				},
				action = game_action("cargo_" .. p.label, "InspectCargo", { label = p.label }),
				children = {
					text(core.name_with_label(p), 11, if selected then T.text else T.muted),
					text(string.format("%d/%d HP", p.hp, pmax), 10, hp_color(p.hp / pmax)),
				},
			})
		end
	end

	-- 操作按钮。
	local buttons = {}
	local function small(id: string, lbl: string, command: string, variant: string?, extra: { [string]: any }?)
		table.insert(buttons, {
			kind = "button", id = id, template = variant or "toolbar_button",
			text = { content = lbl }, action = game_action(id, command, extra),
		})
	end
	if is_cargo then
		small("cargo_unload", if us.mode == "unload" then "退出卸下 (J)" else "卸下此单位 (J)", "UnloadCargo")
		small("cargo_cycle", "下一个载员 (H)", "CycleCarrierCargo")
		small("cargo_back", "← 返回载具详情", "ClearCargoInspect", "toolbar_button_ghost")
		table.insert(buttons, label("载员详情只读：H 切换目标、J 卸下当前载员，不能执行其他操作。", 10, T.muted))
	elseif u.team == "Player" then
		if cap.area then
			small("act_artillery", if us.mode == "artillery" then "退出炮击 (T)" else "炮击 (T)", "SetMode", nil, { mode = if us.mode == "artillery" then "normal" else "artillery" })
			small("act_smoke", if us.smoke_pending then "取消烟幕 (N)" else "烟幕 (N)", "ToggleSmoke")
		end
		if cap.deploy then small("act_deploy", "架设 (B)", "Deploy") end
		if cap.supply then
			small("act_supply", if us.supply_mode then "退出补给 (S)" else "补给模式 (S)", "ToggleSupplyMode")
		end
		if us.in_hq_supply then small("act_hq", "大本营补给 (S)", "HqResupply") end
		if cap.missile then
			local ml = if cap.id == "Howitzer" then "子母弹 (M)" elseif cap.loadout then catalog.profile("m", cap.loadout.m).name .. " (M)" else "副武器 (M)"
			small("act_missile", ml, "ToggleMissile")
		end
		if cap.aa then
			local nl = if cap.loadout then catalog.profile("n", cap.loadout.n).name .. " (N)"
				elseif cap.id == "SpecialForces" then "狙击步枪 (N)"
				elseif cap.id == "WeaponsSquad" then "榴弹发射器 (N)"
				else "防空弹 (N)"
			small("act_aa", nl, "ToggleAa")
		end
		if cap.capacity then small("act_board", "装载 (L)", "BoardCargo") end
		small("act_focus", "聚焦", "FocusSelected", "toolbar_button_ghost")
		if us.can_retreat then small("act_retreat", "撤退整备", "Retreat", "toolbar_button_danger") end
	end
	table.insert(children, node("node", {
		flex_direction = "row", flex_wrap = "wrap", column_gap = 5, row_gap = 5, margin = { top = 6 },
	}, buttons))

	return panel("unit_panel", { left = 16, top = 72, width = 330, max_height = "82%", padding = 12, overflow = { x = "visible", y = "scroll" } }, children)
end

-- 右侧小地图 + 单位列表 ----------------------------------------------------

local function minimap_panel(s: any, us: any): { [string]: any }
	local caption = if s.test_mode then "全知视角" else "实时 · 迷雾"
	return panel("minimap_panel", { right = 16, top = 72, width = 300, padding = 8, row_gap = 5 }, {
		row(0, {
			label("战场态势", 12, T.accent),
			label(caption, 10, T.muted, "minimap_caption"),
		}, "space_between"),
		{ kind = "minimap", id = "minimap", style = { width = 282, height = 148 } },
	})
end

local function unit_list(s: any, us: any): { [string]: any }
	local own = core.units_of(s, "Player")
	table.sort(own, function(a, b)
		local az, bz = a.actions_left == 0, b.actions_left == 0
		if az ~= bz then return not az end
		return a.label < b.label
	end)
	local available = 0
	for _, u in ipairs(own) do if u.actions_left > 0 then available += 1 end end
	local children = {
		row(0, {
			label(string.format("我方单位 %d", #own), 12, T.accent),
			label(string.format("可用 %d", available), 11, T.muted),
		}, "space_between"),
	}
	for _, u in ipairs(own) do
		local selected = us.selected and us.selected.team == u.team and us.selected.label == u.label
		local max = math.max(1, catalog.max_hp(core.kind_of(u), u.faction or "Us"))
		table.insert(children, {
			kind = "button", id = "unit_row_" .. u.label,
			style = {
				width = "100%", padding = { left = 5, right = 5, top = 2, bottom = 2 },
				margin = { bottom = 2 }, flex_direction = "row", justify_content = "space_between",
				background = if selected then T.panel_light else { 10, 18, 23, 166 }, radius = 2,
			},
			action = game_action("unit_row_" .. u.label, "SelectUnit", { team = u.team, label = u.label, air = catalog.is_air(core.kind_of(u)) }),
			children = {
				text(core.display_name(u), 11, if u.actions_left > 0 then T.text else T.muted),
				text(string.format("%d/%d  %d/%d", u.hp, max, u.actions_left, catalog.action_count(core.kind_of(u))), 10, hp_color(u.hp / max)),
			},
		})
	end
	-- 视野内敌军。
	local enemies = {}
	local seen = us.visible_enemies or {}
	for _, u in ipairs(core.units_of(s, "Ai")) do
		if s.test_mode or seen[u.pos] then table.insert(enemies, u) end
	end
	if #enemies > 0 then
		table.insert(children, node("node", { margin = { top = 5, bottom = 5 } }, {
			label(string.format("视野内敌军 %d", #enemies), 12, T.red),
		}))
		for _, u in ipairs(enemies) do
			local max = math.max(1, catalog.max_hp(core.kind_of(u), u.faction or "Us"))
			table.insert(children, {
				kind = "button", id = "enemy_row_" .. u.label,
				style = {
					width = "100%", padding = { left = 5, right = 5, top = 2, bottom = 2 },
					margin = { bottom = 2 }, border = { width = 1, color = alpha(T.red, 0.35) },
					flex_direction = "row", justify_content = "space_between",
					background = { 19, 9, 8, 184 }, radius = 2,
				},
				action = game_action("enemy_row_" .. u.label, "SelectUnit", { team = u.team, label = u.label, air = catalog.is_air(core.kind_of(u)) }),
				children = {
					text(core.display_name(u), 10, T.red),
					text(string.format("%d/%d", u.hp, max), 10, T.muted),
				},
			})
		end
	end
	return panel("unit_list", { right = 16, top = 292, width = 300, height = 410, padding = 8, overflow = { x = "visible", y = "scroll" } }, children)
end

-- 日志 / toasts / 底部 -----------------------------------------------------

local function log_kind_color(kind: string): { number }
	if kind == "good" then return T.green elseif kind == "warn" then return T.gold
	elseif kind == "bad" then return T.red elseif kind == "combat" then return T.text
	elseif kind == "system" then return T.accent else return T.muted end
end

local function log_panel(us: any): { [string]: any }
	local body = {}
	local logs = us.logs or {}
	local n = if us.log_open then 24 else 6
	local start = math.max(1, #logs - n + 1)
	for i = start, #logs do
		local e = logs[i]
		table.insert(body, text(string.format("[T%d] %s", math.max(1, e.turn or 1), e.text), 10.5, log_kind_color(e.kind or "info")))
	end
	return panel("log_panel", {
		left = 16, bottom = 108, width = 560, height = 180, padding = 8,
		display = if us.log_open then "flex" else "none",
		overflow = { x = "visible", y = "scroll" },
	}, {
		node("node", { flex_direction = "row", justify_content = "space_between", margin = { bottom = 4 } }, {
			label("战斗日志", 12, T.accent),
			label("F2 关闭", 10, T.muted),
		}),
		node("node", { id = "log_body", flex_direction = "column", row_gap = 2 }, body),
	})
end

local function toast_root(us: any): { [string]: any }
	local children = {}
	for _, t in ipairs(us.toasts or {}) do
		local color = log_kind_color(t.kind or "info")
		table.insert(children, node("node", {
			padding = { left = 14, right = 14, top = 6, bottom = 6 },
			border = { width = 1, color = alpha(color, 0.55) },
			margin = { bottom = 3 }, background = { 5, 10, 13, 230 }, radius = 3,
		}, { label(t.text, 12, color) }))
	end
	return { kind = "node", id = "toast_root", style = {
		position_type = "absolute", top = 64, left = "31%", width = "38%",
		flex_direction = "column", align_items = "center", row_gap = 4,
	}, children = children }
end

local function action_bar(s: any, us: any): { [string]: any }
	local children = {}
	local recruiting = us.recruiting or s.test_mode or s.deploying or (s.sustain and (s.recruit_zone_turn or 0) > 0)
	if recruiting then
		local lbl = if s.test_mode then "放置" else "招募"
		local hint = if s.test_mode then "D · 免费放置双方单位" else "D · 编成 / 补充部队"
		table.insert(children, {
			kind = "button", id = "bottom_recruit", template = "battle_button",
			text = { content = lbl }, style = { border = { width = 1, color = T.accent } },
			action = game_action("bottom_recruit", "ToggleRecruit"),
			children = { text(hint, 10.5, T.accent) },
		})
	end
	if not s.deploying then
		table.insert(children, {
			kind = "button", id = "bottom_support", template = "battle_button",
			text = { content = "支援" }, style = { border = { width = 1, color = T.warn } },
			action = game_action("bottom_support", "ToggleSupportPanel"),
			children = { text("G · 炮兵 / 空中支援", 10.5, T.warn) },
		})
	end
	return { kind = "node", id = "action_bar", style = {
		position_type = "absolute", left = 16, bottom = 16,
		flex_direction = "row", column_gap = 8, global_z_index = 30,
	}, children = children }
end

local function bottom_hint(): { [string]: any }
	return { kind = "node", id = "bottom_hint", style = {
		position_type = "absolute", bottom = 16, left = "31%", width = "38%", justify_content = "center",
	}, children = {
		node("node", {
			padding = { left = 12, right = 12, top = 6, bottom = 6 },
			border = { width = 1, color = alpha(T.border, 0.3) },
			background = { 5, 9, 11, 199 }, radius = 3,
		}, {
			label("左键 选择/移动/攻击   拖动 平移   中键 旋转   滚轮 缩放   M/N 武器   T 炮击\nI 视野视图   S 补给   B 架设   C 登顶/入屋   R 测距/LOS   H/J 载员   L 装载\nEnter 结束回合   U 同时攻击   K 确认   G 战术支援   Esc 取消/退出面板   F1 帮助", 11, T.muted),
		}),
	} }
end

-- 入口 ---------------------------------------------------------------------

function M.default_ui_state(): { [string]: any }
	return {
		selected = nil,
		cargo_inspect = nil,
		mode = "normal",
		smoke_pending = false,
		simul_mode = false,
		supply_mode = false,
		ranger_mode = false,
		unit_sight = false,
		support_mode = nil,
		in_hq_supply = false,
		can_retreat = false,
		recruiting = false,
		deploying = false,
		log_open = false,
		logs = {},
		toasts = {},
		visible_enemies = {},
		fps = nil,
		mode_text = nil,
		stats = nil,
		map_label = nil,
	}
end

function M.build(state: any, ui_state: { [string]: any }?): { [string]: any }
	local us = ui_state or M.default_ui_state()
	return {
		root = {
			kind = "node", id = "hud_root",
			style = { position_type = "absolute", width = "100%", height = "100%" },
			children = {
				topbar(state, us),
				unit_panel(state, us),
				minimap_panel(state, us),
				unit_list(state, us),
				log_panel(us),
				action_bar(state, us),
				toast_root(us),
				bottom_hint(),
			},
		},
	}
end

return M