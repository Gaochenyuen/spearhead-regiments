--!strict
-- LBO 游戏入口：命令分发（与旧版 rule_methods 操作同名）。
-- 约定：main.luau 返回 game 表；宿主沙箱下全局表只读。
local state = require("state")
local maps = require("content.maps")
local save = require("save")
local flow = require("flow")
local ui_state = flow.new_ui()
local inter = flow.new_inter()
local revision = 1
local function bump()
	revision += 1
end
local catalog = require("content.catalog")

local QUICK_SAVE = "saves/quick.json"
local current: any = nil

local function write_save(path)
	if current == nil then return nil, "无对局" end
	host.write_file(path, host.json_encode(save.encode(state.to_snapshot(current))))
	return true
end

local function read_save(path)
	local ok, text = pcall(host.read_file, path)
	if not ok then return nil, text end
	local s, err = save.decode(host.json_decode(text))
	if s == nil then return nil, err end
	current = s
	ui_state = flow.new_ui()
	inter = flow.new_inter()
	bump()
	return current
end

local game = {}

local function parse_kind(v: any): any
	return catalog.parse_kind(v)
end

local function parse_kinds(arr: any): { any }
	local out = {}
	for i, k in arr or {} do
		out[i] = catalog.parse_kind(k)
	end
	return out
end

local function create_custom(args: any): any
	local custom = args.custom
	if type(custom) == "string" then
		custom = maps.load(custom)
	end
	current = state.new_custom_deploy(args.seed, custom, args.difficulty)
	return state.to_snapshot(current)
end

-- create 操作：结果即新状态快照（旧 GameState 透明序列化）
local function create_builtin(op: string, args: any): any
	if op == "new_seeded" then
		current = state.new_seeded(args.seed)
	elseif op == "new_seeded_level" then
		current = state.new_seeded_level(args.seed, args.level)
	elseif op == "new_deploy" then
		current = state.new_deploy(args.seed)
	elseif op == "new_deploy_level" then
		current = state.new_deploy_level(args.seed, args.level)
	elseif op == "new_sustain_multiplayer" then
		current = state.new_sustain_multiplayer(args.seed, args.level)
	end
	return state.to_snapshot(current)
end

local CREATE_OPS: { [string]: boolean } = {
	new_seeded = true,
	new_seeded_level = true,
	new_deploy = true,
	new_deploy_level = true,
	new_sustain_multiplayer = true,
}

-- 更新操作集合：旧 ABI 每条命令开始时用请求 events（harness 恒 []）重置 ui_events，
-- 命令产生的事件随响应 events 返回。新版对应语义：更新命令开始清空 ui_events，
-- 测试经 "ui_events" 查询读取（对应旧响应 events 字段）。
local UPDATE_OPS: { [string]: boolean } = {
	refresh_ghosts = true,
	prune_fog_fire_marks = true,
	move_unit = true,
	board = true,
	heli_board = true,
	heli_unload = true,
	heli_unload_label = true,
	disembark = true,
	toggle_rooftop = true,
	resupply_from = true,
	auto_resupply = true,
	resupply_at_hq = true,
	enable_sustain = true,
	-- R4 部署
	deploy_unit = true,
	deploy_unit_with_cargo = true,
	recruit_unit = true,
	recruit_unit_with_cargo = true,
	reinforce_unit = true,
	reinforce_unit_with_cargo = true,
	reinforce_unit_now = true,
	reinforce_unit_now_with_cargo = true,
	undeploy_unit = true,
	retreat_unit = true,
	btg_deploy = true,
	btg_deploy_with_cargo = true,
	btg_deploy_full = true,
	buy_platoon = true,
	buy_platoon_with_loadout = true,
	test_place = true,
	test_place_unit = true,
	test_remove_unit = true,
	enter_test_mode = true,
	set_equipment_scheme = true,
	finish_deploy = true,
	start_sustain_multiplayer = true,
	-- R3b 回合/支援
	begin_turn = true,
	apply_difficulty_start = true,
	set_difficulty_live = true,
	call_support = true,
	-- R3a 战斗
	attack = true,
	attack_air = true,
	toggle_missile_mode = true,
	toggle_missile_mode_for = true,
	toggle_aa_mode = true,
	deploy = true,
	smoke_shot = true,
	armor_deflects = true,
	simultaneous_attack = true,
	-- AI-A：legacy/v2 回合与部署
	ai_take_turn = true,
	ai_deploy = true,
}

-- AI 版本选择：args.ai > game.json "ai" > 缺省 legacy（LBO_AI 由宿主进程环境
-- 决定，Luau 沙箱不读环境；如需 env 切换请在 game.json 写 "ai"）。
local function ai_module_name(args: any): string
	if args and args.ai then return args.ai end
	local ok, text = pcall(host.read_file, "game.json")
	if ok then
		local dok, doc = pcall(host.json_decode, text)
		if dok and type(doc) == "table" and doc.ai then return doc.ai end
	end
	return "legacy"
end

-- Result<T,String> 的 wire 形状：{"Ok":值} / {"Err":文本}
local function wrap_result(v: any, err: string?): any
	if err ~= nil then
		return { Err = err }
	end
	return { Ok = v }
end

function game.command(op: string, args: any): any
	if op == "ops_smoke" then
		return require("ops_smoke").run()
	end
	if op == "eval" then
		return require(args.module).run(args)
	end
	if op == "new_custom_deploy" or op == "new_custom_deploy_with_difficulty" then
		local r = create_custom(args)
		ui_state = flow.new_ui()
		inter = flow.new_inter()
		bump()
		return r
	end
	if CREATE_OPS[op] then
		return create_builtin(op, args)
	end
	if op == "ai_take_turn" or op == "ai_deploy" then
		if current == nil then return { err = "无对局" } end
		local ai
		if host.ai_choice == "legacy" then
			ai = require("ai.legacy")
		else
			ai = require("ai.v2.init")
		end
		local f = if op == "ai_take_turn" then ai.take_turn else ai.deploy
		local logs = f(current, args.team)
		return logs
	end
	if op == "save_to_file" then
		local ok, err = write_save(args.path)
		if not ok then return { err = err } end
		return true
	end
	if op == "load_from_file" then
		local s, err = read_save(args.path)
		if s == nil then return { err = err } end
		return state.to_snapshot(current)
	end
	if op == "map_debug" then
		return maps.dump()
	end
	if op == "content_debug" then
		return require("content.catalog").dump()
	end
	-- 测试钩子：直接注入快照（差分测试构造中间局面用；旧版无此操作）
	if op == "debug_set_state" then
		current = args.state
		-- ui_events 为运行时字段（快照剥离）；注入后补空表
		if current.ui_events == nil then
			current.ui_events = {}
		end
		-- 注入的 custom 补 serde 默认值（与旧版反序列化语义一致）
		if current.custom ~= nil then
			current.custom = require("content.maps").normalize(current.custom)
		end
		return state.to_snapshot(current)
	end
	if current == nil then
		return { err = "没有当前对局" }
	end
	if UPDATE_OPS[op] then
		current.ui_events = {}
	end
	local v = require("rules.vision")
	local turn = require("rules.turn")
	local support = require("rules.support")
	local combat = require("rules.combat")
	local dep = require("rules.deployment")
	-- ------------------------------------------------------------------
	-- AI-A：ai_take_turn / ai_deploy（legacy 已就绪；v2 见 ai.v2.init）
	-- ------------------------------------------------------------------
	if op == "ai_take_turn" or op == "ai_deploy" then
		local name = ai_module_name(args)
		local ai = if name == "v2" then require("ai.v2.init") else require("ai.legacy")
		if op == "ai_take_turn" then
			return ai.take_turn(current, args.team)
		end
		return ai.ai_deploy(current, args.team)
	end
	-- ------------------------------------------------------------------
	-- 查询（纯函数，不改状态）
	-- ------------------------------------------------------------------
	if op == "vision" then
		return v.vision(current, args.team)
	end
	if op == "unit_sight" then
		return v.unit_sight(current, args.observer)
	end
	if op == "los_ok_between" then
		return v.los_ok_between(current, args.from, args.to)
	end
	if op == "unit_elevation" then
		return v.unit_elevation(current, args.u)
	end
	if op == "unit_elevation_at" then
		return v.unit_elevation_at(current, args.u, args.h)
	end
	if op == "direct_los_ok" then
		return v.direct_los_ok(current, args.attacker, args.attacker_h, args.target, args.target_h)
	end
	if op == "is_unit_visible" then
		return v.is_unit_visible(current, args.team, args.h)
	end
	if op == "supply_range_of" then
		return require("rules.supply").supply_range_of(current, args.supplier_h)
	end
	if op == "game_over" then
		return turn.game_over(current)
	end
	if op == "is_draw" then
		return turn.is_draw(current)
	end
	if op == "can_retreat" then
		return turn.can_retreat(current, args.team, args.pos)
	end
	if op == "defense_triggered" then
		return turn.defense_triggered(current, args.team)
	end
	if op == "sustain_assault_ready" then
		return turn.sustain_assault_ready(current, args.team)
	end
	if op == "purchase_cost" then
		return wrap_result(turn.purchase_cost(current, args.team, parse_kind(args.kind), parse_kinds(args.cargo)))
	end
	if op == "formation_anchors" then
		return turn.formation_anchors(current, args.team, args.index)
	end
	if op == "test_placement_anchors" then
		return turn.test_placement_anchors(current, args.team, parse_kind(args.kind), args.placement)
	end
	if op == "support_blast" then
		return support.support_blast(current, args.kind, args.center)
	end
	if op == "validate_support" then
		return wrap_result(nil, support.validate_support(current, args.team, args.kind, args.target))
	end
	if op == "suppression_rate" then
		return combat.suppression_rate(current, args.target, args.target_h, args.base)
	end
	if op == "direct_hit_rate" then
		local rate, note = combat.direct_hit_rate(current, args.attacker_h, args.attacker,
			args.target, args.target_h, args.use_flares, args.maneuver_evasion)
		return { rate, note }
	end
	if op == "aa_weapons_covering" then
		return support.aa_weapons_covering(current, args.center, args.caller, args.viewer, args.kind)
	end
	if op == "aa_shooters_covering" then
		return support.aa_shooters_covering(current, args.center, args.caller, args.viewer, args.kind)
	end
	if op == "validate_simul_order" then
		if combat.validate_simul_order ~= nil then
			return wrap_result(combat.validate_simul_order(current, args.order))
		end
		return { err = "尚未实现: " .. op }
	end
	-- 测试钩子：读取本条更新命令产生的 ui_events（对应旧 ABI 响应 events 字段）
	if op == "ui_events" then
		return current.ui_events or {}
	end
	-- ------------------------------------------------------------------
	-- 更新
	-- ------------------------------------------------------------------
	if op == "refresh_ghosts" then
		v.refresh_ghosts(current, args.team)
		return nil
	end
	if op == "prune_fog_fire_marks" then
		v.prune_fog_fire_marks(current)
		return nil
	end
	local mv = require("rules.movement")
	if op == "move_unit" then
		return wrap_result(mv.move_unit(current, args.from, args.path, args.air))
	end
	if op == "board" then
		return wrap_result(mv.board(current, args.vehicle_h, args.cargo_h))
	end
	if op == "heli_board" then
		return wrap_result(mv.heli_board(current, args.heli_h))
	end
	if op == "heli_unload" then
		return wrap_result(mv.heli_unload(current, args.heli_h))
	end
	if op == "heli_unload_label" then
		return wrap_result(mv.heli_unload_label(current, args.heli_h, args.label))
	end
	if op == "disembark" then
		return wrap_result(mv.disembark(current, args.vehicle_h, args.label, args.dest))
	end
	if op == "toggle_rooftop" then
		return wrap_result(mv.toggle_rooftop(current, args.h))
	end
	local sup = require("rules.supply")
	if op == "resupply_from" then
		return wrap_result(sup.resupply_from(current, args.supplier_h, args.target_h))
	end
	if op == "resupply_at_hq" then
		return wrap_result(sup.resupply_at_hq(current, args.team, args.unit_h))
	end
	if op == "auto_resupply" then
		return sup.auto_resupply(current, args.team)
	end
	if op == "enable_sustain" then
		sup.enable_sustain(current, args.player_per_turn, args.ai_per_turn)
		return nil
	end
	-- R4 部署
	if op == "deploy_unit" then
		return wrap_result(dep.deploy_unit(current, args.team, parse_kind(args.kind), args.pos))
	end
	if op == "deploy_unit_with_cargo" then
		return wrap_result(dep.deploy_unit_with_cargo(current, args.team, parse_kind(args.kind), args.pos, parse_kinds(args.cargo)))
	end
	if op == "recruit_unit" then
		return wrap_result(dep.recruit_unit(current, args.team, parse_kind(args.kind), args.pos))
	end
	if op == "recruit_unit_with_cargo" then
		return wrap_result(dep.recruit_unit_with_cargo(current, args.team, parse_kind(args.kind), args.pos, parse_kinds(args.cargo)))
	end
	if op == "reinforce_unit" then
		return wrap_result(dep.reinforce_unit(current, args.team, parse_kind(args.kind), args.pos))
	end
	if op == "reinforce_unit_with_cargo" then
		return wrap_result(dep.reinforce_unit_with_cargo(current, args.team, parse_kind(args.kind), args.pos, parse_kinds(args.cargo)))
	end
	if op == "reinforce_unit_now" then
		return wrap_result(dep.reinforce_unit_now(current, args.team, parse_kind(args.kind), args.pos))
	end
	if op == "reinforce_unit_now_with_cargo" then
		return wrap_result(dep.reinforce_unit_now_with_cargo(current, args.team, parse_kind(args.kind), args.pos, parse_kinds(args.cargo)))
	end
	if op == "undeploy_unit" then
		return wrap_result(dep.undeploy_unit(current, args.team, args.pos))
	end
	if op == "retreat_unit" then
		return wrap_result(dep.retreat_unit(current, args.team, args.pos))
	end
	if op == "btg_deploy" then
		return wrap_result(dep.btg_deploy(current, args.team, parse_kind(args.kind), args.pos, args.mid_battle))
	end
	if op == "btg_deploy_with_cargo" then
		return wrap_result(dep.btg_deploy_with_cargo(current, args.team, parse_kind(args.kind), args.pos, args.mid_battle, parse_kinds(args.cargo)))
	end
	if op == "btg_deploy_full" then
		local cargo = {}
		for i, pair in args.cargo or {} do
			cargo[i] = { parse_kind(pair[1]), pair[2] }
		end
		return wrap_result(dep.btg_deploy_full(current, args.team, parse_kind(args.kind), args.pos, args.mid_battle, cargo, args.hp))
	end
	if op == "buy_platoon" then
		return wrap_result(dep.buy_platoon(current, args.team, args.index, args.anchor))
	end
	if op == "buy_platoon_with_loadout" then
		return wrap_result(dep.buy_platoon_with_loadout(current, args.team, args.index, args.anchor, args.loadout))
	end
	if op == "test_place" then
		return wrap_result(dep.test_place(current, args.team, parse_kind(args.kind), args.pos, args.placement))
	end
	if op == "test_place_unit" then
		return wrap_result(dep.test_place_unit(current, args.team, parse_kind(args.kind), args.pos))
	end
	if op == "test_remove_unit" then
		return wrap_result(dep.test_remove_unit(current, args.team, args.pos))
	end
	if op == "enter_test_mode" then
		dep.enter_test_mode(current)
		return nil
	end
	if op == "set_equipment_scheme" then
		dep.set_equipment_scheme(current, args.player, args.ai)
		return nil
	end
	if op == "finish_deploy" then
		return wrap_result(dep.finish_deploy(current))
	end
	if op == "start_sustain_multiplayer" then
		dep.start_sustain_multiplayer(current, args.player_per_turn, args.ai_per_turn, args.player_points, args.ai_points)
		return nil
	end
	-- R3b 回合/支援
	if op == "begin_turn" then
		turn.begin_turn(current, args.team)
		return nil
	end
	if op == "apply_difficulty_start" then
		turn.apply_difficulty_start(current, args.difficulty)
		return nil
	end
	if op == "set_difficulty_live" then
		turn.set_difficulty_live(current, args.difficulty)
		return nil
	end
	if op == "call_support" then
		return wrap_result(support.call_support(current, args.team, args.kind, args.target))
	end
	-- R3a 战斗
	if op == "attack" then
		return wrap_result(combat.attack(current, args.attacker_h, args.target_h))
	end
	if op == "attack_air" then
		return wrap_result(combat.attack_air(current, args.attacker_h, args.target_h))
	end
	if op == "toggle_missile_mode" then
		return wrap_result(combat.toggle_missile_mode(current, args.h))
	end
	if op == "toggle_missile_mode_for" then
		return wrap_result(combat.toggle_missile_mode_for(current, args.h, args.air))
	end
	if op == "toggle_aa_mode" then
		return wrap_result(combat.toggle_aa_mode(current, args.h))
	end
	if op == "deploy" then
		return wrap_result(combat.deploy(current, args.attacker_h))
	end
	if op == "smoke_shot" then
		return wrap_result(combat.smoke_shot(current, args.attacker_h, args.center))
	end
	if op == "armor_deflects" then
		return combat.armor_deflects(current, args.atk, args.arm)
	end
	if op == "simultaneous_attack" then
		if combat.simultaneous_attack ~= nil then
			return wrap_result(combat.simultaneous_attack(current, args.orders))
		end
		return { err = "尚未实现: " .. op }
	end
	return { err = "尚未实现: " .. op }
end


local function bump()
	revision += 1
end

function game.init(cfg: any): any
	local op = (cfg or {}).op or host.start_op or "new_seeded"
	local seed = (cfg or {}).seed or host.start_seed or 42
	if op == "new_seeded" then
		current = state.new_seeded(seed)
	elseif op == "new_deploy" then
		current = state.new_deploy(seed)
	else
		current = state.new_seeded(seed)
	end
	ui_state = flow.new_ui()
	inter = flow.new_inter()
	bump()
	return { screen = "battle" }
end

function game.get_view(): any
	if current == nil then return require("demo").view() end
	return flow.get_view(current, ui_state, inter, revision)
end

function game.get_ui(): any
	if current == nil then return require("demo").ui() end
	return flow.get_ui(current, ui_state, inter)
end

function game.tick(dt: number): any
	if current == nil then return {} end
	local changed = flow.tick(current, ui_state, inter, dt)
	if changed then bump() end
	return {}
end

function game.on_input(events: any, dt: number): any
	if current == nil then
		for _, ev in events do
			if ev.type == "ui_action" and ev.id == "exit" then return { exit = true } end
			if ev.type == "key" and ev.code == "Escape" then return { exit = true } end
		end
		return {}
	end
	local changed = false
	for _, ev in events do
		if ev.type == "click" then
			flow.click(current, ui_state, inter, ev.hex)
			changed = true
		elseif ev.type == "hover" then
			inter.hover = ev.hex
		elseif ev.type == "marker_click" then
			local team = if ev.side == 0 then "Player" else "Ai"
			for h, u in pairs(current.units) do
				if u.team == team and u.label == ev.label then
					flow.select(current, ui_state, inter, h, false)
					changed = true
				end
			end
			for h, u in pairs(current.air_units) do
				if u.team == team and u.label == ev.label then
					flow.select(current, ui_state, inter, h, true)
					changed = true
				end
			end
		elseif ev.type == "key" then
			if ev.code == "Escape" and current.winner ~= nil then
				return { exit = true }
			end
			flow.key(current, ui_state, inter, ev.code)
			changed = true
		elseif ev.type == "ui_action" then
			if ev.id == "exit" then return { exit = true } end
			local cmd = (ev.payload or {}).command or ev.kind
			if cmd == "Save" then
				local ok, err = write_save(QUICK_SAVE)
				table.insert(ui_state.toasts, { text = if ok then "已存档 " .. QUICK_SAVE else "存档失败：" .. tostring(err), kind = if ok then "info" else "error" })
			elseif cmd == "LoadQuick" then
				local s, err = read_save(QUICK_SAVE)
				table.insert(ui_state.toasts, { text = if s ~= nil then "已读档 " .. QUICK_SAVE else "读档失败：" .. tostring(err), kind = if s ~= nil then "info" else "error" })
			elseif cmd == "EndTurn" or cmd == "FinishDeploy" then
				flow.key(current, ui_state, inter, "Return")
			elseif cmd == "ToggleLog" then
				ui_state.log_open = not ui_state.log_open
			elseif cmd == "SelectUnit" then
				local p = ev.payload or {}
				for h, u in pairs(current.units) do
					if u.label == p.label and u.team == p.team then
						flow.select(current, ui_state, inter, h, false)
					end
				end
			elseif cmd == "SetMode" then
				inter.mode = (ev.payload or {}).mode or "normal"
			else
				table.insert(ui_state.toasts, { text = "未接线动作: " .. tostring(ev.id), kind = "error" })
			end
			changed = true
		end
	end
	if changed then bump() end
	return {}
end

function game.snapshot(): any
	if current == nil then return {} end
	return state.to_snapshot(current)
end

return game
