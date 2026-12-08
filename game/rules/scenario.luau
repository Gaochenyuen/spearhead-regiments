-- 内置场景初始化：逐字移植 rules/src/game/scenario.rs
--   build_open_field / build_village_defense / opening_roster /
--   new_seeded_level / new_sustain_multiplayer / builtin_economy
-- 建图循环不做地貌消重叠（旧 GameMap::add_* 为纯 BTreeSet 插入）。

local maps = require("content.maps")
local core = require("rules.core")
local state = require("state")

local scenario = {}

-- rules-protocol/src/support.rs
scenario.SUPPORT_START_POINTS = 3

local function empty_game_map(cols: number, rows: number): any
	return {
		cols = cols, rows = rows, time_of_day = "day",
		obstacles = {}, forests = {}, buildings = {}, water = {}, roads = {},
		building_types = {}, elevations = {},
	}
end

-- 偏移坐标对 → 轴向键集合（去重 + BTreeSet 排序）
local function add_pairs(list: { any }, target: { string })
	local set = {}
	for _, p in list do
		local key = maps.axial_key(p[1], p[2])
		if not set[key] then
			set[key] = true
			table.insert(target, key)
		end
	end
	table.sort(target, maps.hex_key_lt)
end

function scenario.build_open_field(): any
	local gm = empty_game_map(27, 13)
	add_pairs({
		{ 4, 2 }, { 5, 2 }, { 4, 3 }, { 8, 5 }, { 9, 5 }, { 6, 1 }, { 7, 2 },
		{ 6, 7 }, { 7, 7 }, { 11, 3 }, { 12, 3 }, { 2, 6 }, { 10, 1 }, { 9, 7 },
		{ 10, 7 }, { 14, 1 }, { 14, 3 }, { 15, 6 }, { 16, 4 }, { 12, 7 },
		{ 19, 3 }, { 20, 2 }, { 22, 5 }, { 23, 8 }, { 21, 10 }, { 24, 11 },
		{ 19, 12 }, { 20, 9 }, { 23, 1 }, { 18, 10 },
	}, gm.obstacles)
	add_pairs({
		{ 3, 1 }, { 3, 2 }, { 3, 3 }, { 8, 1 }, { 9, 1 }, { 10, 4 }, { 10, 5 },
		{ 10, 6 }, { 7, 4 }, { 5, 6 }, { 6, 6 }, { 11, 1 }, { 12, 1 }, { 12, 5 },
		{ 13, 5 }, { 15, 4 }, { 16, 2 }, { 11, 6 }, { 13, 7 }, { 19, 1 },
		{ 20, 4 }, { 21, 6 }, { 18, 8 }, { 22, 9 }, { 23, 10 }, { 24, 8 },
		{ 21, 2 }, { 19, 11 }, { 17, 10 }, { 22, 12 }, { 16, 8 },
	}, gm.forests)
	add_pairs({
		{ 6, 3 }, { 7, 3 }, { 9, 2 }, { 10, 2 }, { 5, 5 }, { 6, 5 }, { 12, 4 },
		{ 14, 4 }, { 16, 6 }, { 19, 4 }, { 20, 6 }, { 22, 7 }, { 21, 12 },
		{ 23, 3 },
	}, gm.buildings)
	return gm
end

-- 村庄防守战：玩家从西边开阔地（cols 0-5）进攻东边靠山村庄
function scenario.build_village_defense(): any
	local gm = empty_game_map(27, 13)
	-- 北面岩石山（村庄靠山）
	add_pairs({
		{ 14, 0 }, { 15, 0 }, { 16, 0 }, { 17, 0 }, { 18, 0 }, { 19, 0 },
		{ 20, 0 }, { 21, 0 }, { 22, 0 }, { 23, 0 }, { 24, 0 }, { 25, 0 },
		{ 26, 0 }, { 16, 1 }, { 17, 1 }, { 18, 1 }, { 19, 1 }, { 20, 1 },
		{ 21, 1 }, { 22, 1 }, { 23, 1 }, { 24, 1 }, { 25, 1 }, { 26, 1 },
		{ 18, 2 }, { 20, 2 }, { 22, 2 }, { 24, 2 }, { 26, 2 },
	}, gm.obstacles)
	-- 村庄房屋：cols 19-26 rows 3-9，留出纵向道路（col 21、24）与横向道路（row 5、7、9）
	local buildings = {}
	for _, col in { 19, 20, 22, 23, 25, 26 } do
		for _, row in { 3, 4, 6, 8 } do
			table.insert(buildings, { col, row })
		end
	end
	add_pairs(buildings, gm.buildings)
	-- 西面森林（cols 6-18 rows 8-12），留出两条林中小道 row 9、row 11
	local forests = {}
	for col = 6, 18 do
		for row = 8, 12 do
			if row == 9 or row == 11 then
				continue -- 林中小道
			end
			table.insert(forests, { col, row })
		end
	end
	-- 村庄南面森林（cols 19-26 rows 10-12），row 11 为第二条小道（绕村南侧）
	for col = 19, 26 do
		for _, row in { 10, 12 } do
			table.insert(forests, { col, row })
		end
	end
	add_pairs(forests, gm.forests)
	return gm
end

-- 内置关卡经济（snapshot.rs builtin_economy；四档难度暂定相同）
function scenario.builtin_economy(level: string): any
	if level == "VillageDefense" then
		return { player_points = 150, ai_points = 300 }
	end
	-- OpenField / Custom
	return { player_points = 100, ai_points = 100 }
end

-- game/data/opening.json（旧 opening_roster：from_variant_name 优先，其次 from_token）
local roster_cache = nil
local function opening_roster(): { any }
	if roster_cache ~= nil then
		return roster_cache
	end
	local entries = host.json_decode(host.read_file("game/data/opening.json"))
	local out = {}
	for _, e in entries do
		local kind = core.from_variant_name(e.kind) or core.from_token(e.kind)
		if kind ~= nil then
			table.insert(out, { kind = kind, team = e.team, cell = e.cell, label = e.label })
		end
	end
	roster_cache = out
	return out
end

function scenario.new_seeded_level(seed: any, level: string): any
	local gm
	if level == "OpenField" then
		gm = scenario.build_open_field()
	elseif level == "VillageDefense" then
		gm = scenario.build_village_defense()
	elseif level == "Custom" then
		gm = empty_game_map(27, 13)
	else
		error("unknown level: " .. tostring(level))
	end
	local s = state.blank(seed, "Regular")
	s.map = gm
	s.level = level
	local eco = scenario.builtin_economy(level)
	s.recruit_points = { Player = eco.player_points, Ai = eco.ai_points }
	s.initial_points = { Player = eco.player_points, Ai = eco.ai_points }
	s.deploy_done = { Player = true, Ai = true }
	for _, u in opening_roster() do
		core.spawn(s, u.kind, u.team, maps.axial_key(u.cell[1], u.cell[2]), u.label)
	end
	-- 这类对局直接从玩家阶段开始，没有 begin_turn 替它发起始支援点数
	s.support_points = { Player = scenario.SUPPORT_START_POINTS }
	return s
end

-- 多人持续部署开局：同地图同点数，但不预置任何棋子
function scenario.new_sustain_multiplayer(seed: any, level: string): any
	local g = scenario.new_seeded_level(seed, level)
	g.units = {}
	g.air_units = {}
	g.recruit_zone_turn = 1
	return g
end

return scenario
