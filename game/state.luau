-- 游戏状态模型：与旧版 GameSnapshot JSON 完全同构。
-- 字段默认值逐条对应 rules/src/game/scenario.rs 构造段。
local maps = require("content.maps")
local catalog = require("content.catalog")
local platoons = require("content.platoons")

local state = {}

function state.hex_key(q, r)
	return q .. "," .. r
end

function state.parse_hex(key)
	local q, r = key:match("^(-?%d+),(-?%d+)$")
	return { q = tonumber(q), r = tonumber(r) }
end

-- BTreeMap<Hex,_> 遍历序（(q,r) 数值字典序）——RNG 调用序列一致性关键
function state.sorted_hex_keys(t)
	return maps.sorted_hex_keys(t)
end

function state.team_index(team)
	if team == "Player" then return 0 end
	return 1
end

function state.team_name(idx)
	if idx == 0 then return "Player" end
	return "Ai"
end

local function empty_map()
	return {
		cols = 0, rows = 0, time_of_day = "day",
		obstacles = {}, forests = {}, buildings = {}, water = {}, roads = {},
		building_types = {}, elevations = {},
	}
end

-- 全字段空白快照（serde 默认值）
function state.blank(seed, difficulty)
	return {
		map = empty_map(),
		level = "Custom",
		custom = nil,
		units = {},
		air_units = {},
		turn = 0,
		phase = "Player",
		rng = ops.rng.new(seed),
		seed = seed,
		winner = nil,
		last_kill_turn = 0,
		event_log = {},
		battle_events = {},
		battle_seq = 0,
		ghosts = {},
		deploying = false,
		platoon_recruitment = false,
		platoons = platoons.default(),
		deployed_platoons = {},
		recruit_points = {},
		deploy_done = {},
		smoke = {},
		revealed_by_contact = {},
		killed_hexes = {},
		fog_fire_marks = {},
		sustain = false,
		sustain_per_turn = {},
		sustain_deploying = false,
		next_label_seq = {},
		notices = {},
		initial_points = {},
		killed_value = {},
		hq_seen = {},
		keypoints = {},
		deploy_regions = {},
		ai_recruit_plan = {},
		ai_configs = {},
		equipment = {},
		ai_difficulty = difficulty or "Regular",
		vis_cache = {},
		company = {},
		aa_count_last = {},
		test_mode = false,
		test_support_free = false,
		test_placing = false,
		test_place_team = "Player",
		recruit_zone_turn = 0,
		support_points = {},
		support_pending = {},
		support_for_ai = false,
		support_surcharge = {},
		-- ui_events 为 serde(skip) 运行时字段：快照导出时剥离
		ui_events = {},
	}
end

-- 快照导出：剥离 serde(skip) 字段（ui_events、单位 display_suppression）
function state.to_snapshot(s)
	local out = {}
	for k, v in pairs(s) do
		if k ~= "ui_events" then out[k] = v end
	end
	local function strip_unit(u)
		local c = {}
		for k, v in pairs(u) do
			if k ~= "display_suppression" then c[k] = v end
		end
		if c.passengers then
			local ps = {}
			for i, p in ipairs(c.passengers) do ps[i] = strip_unit(p) end
			c.passengers = ps
		end
		return c
	end
	for _, layer in { "units", "air_units" } do
		local t = {}
		for h, u in pairs(out[layer]) do t[h] = strip_unit(u) end
		out[layer] = t
	end
	return out
end

-- CustomMap 里的 UnitKind 规范化（旧版 serde 会把步兵班写成 {id:{m,n}}）
local function canonicalize_custom(m)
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

-- 部署模式转换（scenario.rs into_deploy）
function state.into_deploy(s)
	s.units = {}
	s.air_units = {}
	s.support_points = {}
	s.support_surcharge = {}
	s.deploying = true
	s.deploy_done = { Player = false, Ai = false }
	return s
end

-- ---------------------------------------------------------------------------
-- 内置关卡构造（rules/src/game/scenario.rs；建图/开局数据在 rules.scenario）
-- ---------------------------------------------------------------------------

function state.new_seeded_level(seed, level)
	return require("rules.scenario").new_seeded_level(seed, level)
end

function state.new_seeded(seed)
	return state.new_seeded_level(seed, "OpenField")
end

function state.new_deploy(seed)
	return state.into_deploy(state.new_seeded(seed))
end

function state.new_deploy_level(seed, level)
	return state.into_deploy(state.new_seeded_level(seed, level))
end

function state.new_sustain_multiplayer(seed, level)
	return require("rules.scenario").new_sustain_multiplayer(seed, level)
end

-- 桥头堡之战 AI 配置（rules-protocol/src/ai.rs company_champion_400，逐字段）
local function company_champion_400()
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

-- 自定义地图开局（new_custom_deploy_with_difficulty 全分支）
function state.new_custom_deploy(seed, custom, difficulty)
	local m = maps.normalize(custom)
	local eco = maps.economy_for(m, difficulty or "Regular")
	local s = state.blank(seed, difficulty)
	s.map = maps.to_game_map(m)
	s.level = "Custom"
	s.custom = canonicalize_custom(m)
	s.recruit_points = { Player = eco.player_points, Ai = eco.ai_points }
	s.initial_points = { Player = eco.player_points, Ai = eco.ai_points }
	if string.find(m.name, "桥头堡", 1, true) then
		s.ai_configs = { Player = company_champion_400(), Ai = company_champion_400() }
	end
	if m.campaign then
		-- 战役模式：预置棋子与据点直接开战；第 1 回合为首个招募回合
		local deployment = require("rules.deployment")
		deployment.apply_campaign_setup(s)
		s.deploying = false
		s.deploy_done = { Player = true, Ai = true }
		s.recruit_zone_turn = 1
		require("rules.supply").enable_sustain(s, eco.player_income, eco.ai_income)
		require("rules.turn").begin_turn(s, "Player")
		return s
	end
	return state.into_deploy(s)
end

return state