-- R4 测试钩子（eval op="eval" args={"module":"rules.test_r4", ...}）。
-- 契约：{state=快照 或 create={name,...}, ops=[{name,args}...]} →
--   {results=[{name,result,events}...], state=最终快照（to_snapshot 剥离）}。
-- 每条 op 前重置 ui_events（对应旧 ABI 每命令用请求 events 重置、响应携带新事件）。
-- Result 操作 wire 形状 {Ok=值}/{Err=文本}；() 操作 result=null。
-- 战役开局（new_custom_deploy_campaign）：scenario.rs 战役分支数据段 +
--   apply_campaign_setup；begin_turn 为 R3b TODO 桩（测试做字段级对比）。

local state = require("state")
local maps = require("content.maps")
local catalog = require("content.catalog")
local core = require("rules.core")
local deployment = require("rules.deployment")
local supply = require("rules.supply")

local M = {}

local function wrap(v: any, err: string?): any
	if err ~= nil then
		return { Err = err }
	end
	return { Ok = v }
end

local function parse_kinds(arr: any): { any }
	local out = {}
	for i, k in arr or {} do
		out[i] = catalog.parse_kind(k)
	end
	return out
end

-- op 分发表（与旧 rule_methods 同名；kind/cargo 为 UnitKind JSON）
local OPS: { [string]: (any, any) -> any } = {
	deploy_unit = function(s, a)
		return wrap(deployment.deploy_unit(s, a.team, catalog.parse_kind(a.kind), a.pos))
	end,
	deploy_unit_with_cargo = function(s, a)
		return wrap(deployment.deploy_unit_with_cargo(s, a.team, catalog.parse_kind(a.kind), a.pos, parse_kinds(a.cargo)))
	end,
	reinforce_unit = function(s, a)
		return wrap(deployment.reinforce_unit(s, a.team, catalog.parse_kind(a.kind), a.pos))
	end,
	reinforce_unit_with_cargo = function(s, a)
		return wrap(deployment.reinforce_unit_with_cargo(s, a.team, catalog.parse_kind(a.kind), a.pos, parse_kinds(a.cargo)))
	end,
	reinforce_unit_now = function(s, a)
		return wrap(deployment.reinforce_unit_now(s, a.team, catalog.parse_kind(a.kind), a.pos))
	end,
	reinforce_unit_now_with_cargo = function(s, a)
		return wrap(deployment.reinforce_unit_now_with_cargo(s, a.team, catalog.parse_kind(a.kind), a.pos, parse_kinds(a.cargo)))
	end,
	recruit_unit = function(s, a)
		return wrap(deployment.recruit_unit(s, a.team, catalog.parse_kind(a.kind), a.pos))
	end,
	recruit_unit_with_cargo = function(s, a)
		return wrap(deployment.recruit_unit_with_cargo(s, a.team, catalog.parse_kind(a.kind), a.pos, parse_kinds(a.cargo)))
	end,
	undeploy_unit = function(s, a)
		return wrap(deployment.undeploy_unit(s, a.team, a.pos))
	end,
	retreat_unit = function(s, a)
		return wrap(deployment.retreat_unit(s, a.team, a.pos))
	end,
	btg_deploy = function(s, a)
		return wrap(deployment.btg_deploy(s, a.team, catalog.parse_kind(a.kind), a.pos, a.mid_battle))
	end,
	btg_deploy_with_cargo = function(s, a)
		return wrap(deployment.btg_deploy_with_cargo(s, a.team, catalog.parse_kind(a.kind), a.pos, a.mid_battle, parse_kinds(a.cargo)))
	end,
	btg_deploy_full = function(s, a)
		local cargo = {}
		for i, pair in a.cargo or {} do
			cargo[i] = { catalog.parse_kind(pair[1]), pair[2] }
		end
		return wrap(deployment.btg_deploy_full(s, a.team, catalog.parse_kind(a.kind), a.pos, a.mid_battle, cargo, a.hp))
	end,
	buy_platoon = function(s, a)
		return wrap(deployment.buy_platoon(s, a.team, a.index, a.anchor))
	end,
	buy_platoon_with_loadout = function(s, a)
		return wrap(deployment.buy_platoon_with_loadout(s, a.team, a.index, a.anchor, a.loadout))
	end,
	test_place = function(s, a)
		return wrap(deployment.test_place(s, a.team, catalog.parse_kind(a.kind), a.pos, a.placement))
	end,
	test_place_unit = function(s, a)
		return wrap(deployment.test_place_unit(s, a.team, catalog.parse_kind(a.kind), a.pos))
	end,
	test_remove_unit = function(s, a)
		return wrap(deployment.test_remove_unit(s, a.team, a.pos))
	end,
	enter_test_mode = function(s, a)
		deployment.enter_test_mode(s)
		return nil
	end,
	set_equipment_scheme = function(s, a)
		deployment.set_equipment_scheme(s, a.player, a.ai)
		return nil
	end,
	finish_deploy = function(s, a)
		return wrap(deployment.finish_deploy(s))
	end,
	start_sustain_multiplayer = function(s, a)
		deployment.start_sustain_multiplayer(s, a.player_per_turn, a.ai_per_turn, a.player_points, a.ai_points)
		return nil
	end,
	enable_sustain = function(s, a)
		supply.enable_sustain(s, a.player_per_turn, a.ai_per_turn)
		return nil
	end,
}

-- 桥头堡之战 AI 配置（rules-protocol/src/ai.rs company_champion_400，逐字段）
local function champion_400(): any
	return {
		style = "Company",
		recon_units = 1, recon_forward = 3, focus_attacks = 3,
		arty_hit_center = 84, arty_hit_edge = 58, mortar_hit_center = 45,
		retreat_threats = 4, cover_search = 4, defend_radius = 6,
		assault_gap = 9, hq_spread = 3, village_hold = 2,
		platoon_points = 72, platoon_count = 5, arty_platoons = 1,
		recon_per = 1, armor_per = 3, recon_retreat = 2,
		platoon_retreat = 3, platoon_pattern = 4,
	}
end

-- CustomMap 内 UnitKind 规范化（state.luau canonicalize_custom 同构）
local function canonicalize_custom(m: any): any
	for _, u in m.units or {} do
		u.kind = catalog.kind_json(catalog.parse_kind(u.kind))
		local ps = {}
		for i, c in ipairs(u.passengers or {}) do
			ps[i] = catalog.kind_json(catalog.parse_kind(c))
		end
		u.passengers = ps
	end
	return m
end

local function build_state(args: any): any
	if args.state ~= nil then
		local s = args.state
		if s.ui_events == nil then
			s.ui_events = {}
		end
		-- serde skip_serializing_if：空 deployed_platoons 缺键
		if s.deployed_platoons == nil then
			s.deployed_platoons = {}
		end
		if s.custom ~= nil then
			s.custom = maps.normalize(s.custom)
		end
		-- serde(default)：注入快照缺 display_suppression 时补 0
		for _, layer in { "units", "air_units" } do
			for _, u in s[layer] or {} do
				if u.display_suppression == nil then
					u.display_suppression = 0
				end
				for _, p in u.passengers or {} do
					if p.display_suppression == nil then
						p.display_suppression = 0
					end
				end
			end
		end
		return s
	end
	local c = args.create
	if c.name == "new_deploy" then
		return state.new_deploy(c.seed)
	elseif c.name == "new_deploy_level" then
		return state.new_deploy_level(c.seed, c.level)
	elseif c.name == "new_seeded" then
		return state.new_seeded(c.seed)
	elseif c.name == "new_seeded_level" then
		return state.new_seeded_level(c.seed, c.level)
	elseif c.name == "new_sustain_multiplayer" then
		return state.new_sustain_multiplayer(c.seed, c.level)
	elseif c.name == "new_custom_deploy" then
		local custom = c.custom
		if type(custom) == "string" then
			custom = maps.load(custom)
		end
		return state.new_custom_deploy(c.seed, custom, c.difficulty)
	elseif c.name == "new_custom_deploy_campaign" then
		-- scenario.rs new_custom_deploy_with_difficulty 战役分支（begin_turn 前）
		local custom = c.custom
		if type(custom) == "string" then
			custom = maps.load(custom)
		end
		local m = maps.normalize(custom)
		local eco = maps.economy_for(m, c.difficulty or "Regular")
		local s = state.blank(c.seed, c.difficulty)
		s.map = maps.to_game_map(m)
		s.level = "Custom"
		s.custom = canonicalize_custom(m)
		s.recruit_points = { Player = eco.player_points, Ai = eco.ai_points }
		s.initial_points = { Player = eco.player_points, Ai = eco.ai_points }
		if string.find(m.name, "桥头堡", 1, true) then
			s.ai_configs = { Player = champion_400(), Ai = champion_400() }
		end
		deployment.apply_campaign_setup(s)
		s.deploying = false
		s.deploy_done = { Player = true, Ai = true }
		s.recruit_zone_turn = 1
		supply.enable_sustain(s, eco.player_income, eco.ai_income)
		-- TODO(R3b): rules.turn.begin_turn(s, "Player")（含 resolve_support/行动刷新/幽灵）
		return s
	end
	error("unknown create: " .. tostring(c.name))
end

function M.run(args: any): any
	-- 探针：string.pack f32 可用性（set_equipment_scheme 的 f32 语义需要）
	if args.action == "probe" then
		local ok = pcall(function()
			return string.unpack("f", string.pack("f", 2 / 3))
		end)
		return { string_pack = ok }
	end
	-- 只读查询（定向自检用）
	if args.action == "in_deploy_zone" then
		return deployment.in_deploy_zone(args.state, args.team, args.pos)
	end
	if args.action == "deploy_zone" then
		return deployment.deploy_zone(args.state, args.team)
	end
	if args.action == "deploy_cells" then
		return deployment.deploy_cells(args.state, args.team)
	end
	if args.action == "zone_occupied" then
		return deployment.zone_occupied(args.state, args.team, args.pos)
	end
	if args.action == "loaded_recruit_cost" then
		local v, err = deployment.loaded_recruit_cost_for(
			catalog.parse_kind(args.kind), args.faction or "Us", parse_kinds(args.cargo))
		return wrap(v, err)
	end
	if args.action == "retreat_refund" then
		return deployment.retreat_refund(args.u)
	end
	local s = build_state(args)
	local results = {}
	for i, op in args.ops or {} do
		s.ui_events = {}
		local fn = OPS[op.name]
		if fn == nil then
			error("unknown op: " .. tostring(op.name))
		end
		results[i] = { name = op.name, result = fn(s, op.args or {}), events = s.ui_events }
	end
	return { results = results, state = state.to_snapshot(s) }
end

return M
