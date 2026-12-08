-- 地图加载：maps/*.json（CustomMap）→ 规范化 → GameMap JSON 形态。
-- 语义逐条对应旧版 content/src/mapdef.rs + rules/src/game/scenario.rs 的建图段。

local maps = {}

-- 偏移坐标对排序（(col,row) 字典序，与旧版 sort_unstable 一致）
local function pair_lt(a, b)
	if a[1] ~= b[1] then return a[1] < b[1] end
	return a[2] < b[2]
end

local function sort_dedup(list)
	table.sort(list, pair_lt)
	local out = {}
	local prev = nil
	for _, p in list do
		if prev == nil or p[1] ~= prev[1] or p[2] ~= prev[2] then
			table.insert(out, p)
			prev = p
		end
	end
	return out
end

local function pair_set(list)
	local s = {}
	for _, p in list do s[p[1] .. "," .. p[2]] = true end
	return s
end

local function retain_not(list, set)
	local out = {}
	for _, p in list do
		if not set[p[1] .. "," .. p[2]] then table.insert(out, p) end
	end
	return out
end

-- CustomMap serde 默认值补齐
local function with_defaults(raw)
	local m = raw
	m.time_of_day = if m.time_of_day ~= nil then string.lower(m.time_of_day) else "day"
	if m.building_types == nil then m.building_types = {} end
	if m.water == nil then m.water = {} end
	if m.roads == nil then m.roads = {} end
	if m.elevations == nil then m.elevations = {} end
	if m.campaign == nil then m.campaign = false end
	if m.player_cells == nil then m.player_cells = {} end
	if m.ai_cells == nil then m.ai_cells = {} end
	if m.units == nil then m.units = {} end
	if m.keypoints == nil then m.keypoints = {} end
	if m.player_income == nil then m.player_income = 10 end
	if m.ai_income == nil then m.ai_income = 10 end
	if m.difficulty == nil then m.difficulty = {} end
	if m.player_victory == nil then m.player_victory = { mode = "capture_all_immediate" } end
	for _, u in m.units do
		if u.passengers == nil then u.passengers = {} end
	end
	for _, kp in m.keypoints do
		if kp.center == nil then kp.center = false end
	end
	return m
end

-- 水域 > 楼房 > 森林 > 道路 优先级消重叠 + 去重（mapdef.rs normalize）
function maps.normalize(m)
	m = with_defaults(m)
	m.water = sort_dedup(m.water)
	m.buildings = sort_dedup(m.buildings)
	m.forests = sort_dedup(m.forests)
	m.roads = sort_dedup(m.roads)
	local water = pair_set(m.water)
	m.buildings = retain_not(m.buildings, water)
	m.forests = retain_not(m.forests, water)
	m.roads = retain_not(m.roads, water)
	local buildings = pair_set(m.buildings)
	-- building_types 只保留楼房格（键为轴向 "q,r"）
	for key in pairs(m.building_types) do
		local q, r = key:match("^(-?%d+),(-?%d+)$")
		q, r = tonumber(q), tonumber(r)
		local col = q + math.floor(r / 2) -- offset_from_axial: col = q + (r - (r&1))/2
		if r % 2 ~= 0 then col = q + (r - 1) / 2 end
		if not buildings[col .. "," .. r] then m.building_types[key] = nil end
	end
	m.forests = retain_not(m.forests, buildings)
	m.roads = retain_not(m.roads, buildings)
	local forests = pair_set(m.forests)
	m.roads = retain_not(m.roads, forests)
	return m
end

-- 经济参数（legacy 回落 + 难度表）
function maps.legacy_economy(m)
	return {
		player_points = m.player_points, ai_points = m.ai_points,
		player_income = m.player_income, ai_income = m.ai_income,
		support_income = 2,
	}
end

function maps.economy_for(m, difficulty)
	return m.difficulty[difficulty] or maps.legacy_economy(m)
end

-- 加载一张地图（名字或路径），返回规范化 CustomMap
function maps.load(name_or_path: string)
	local path = name_or_path
	if not path:match("%.json$") then
		path = "maps/" .. name_or_path .. ".json"
	end
	local m = with_defaults(host.json_decode(host.read_file(path)))
	return maps.normalize(m)
end

function maps.list(): { string }
	local out = {}
	for _, f in host.list_dir("maps") do
		if f:match("%.json$") then table.insert(out, (f:gsub("%.json$", ""))) end
	end
	table.sort(out)
	return out
end

-- 偏移 → 轴向 "q,r"
local function axial_key(col, row)
	local q = col - math.floor(row / 2)
	if row % 2 ~= 0 then q = col - (row - 1) / 2 end
	return q .. "," .. row
end

-- "q,r" 键排序（Hex Ord = (q,r) 数值字典序）
local function hex_key_lt(a, b)
	local qa, ra = a:match("^(-?%d+),(-?%d+)$")
	local qb, rb = b:match("^(-?%d+),(-?%d+)$")
	qa, ra, qb, rb = tonumber(qa), tonumber(ra), tonumber(qb), tonumber(rb)
	if qa ~= qb then return qa < qb end
	return ra < rb
end

local function sorted_keys(t)
	local keys = {}
	for k in pairs(t) do table.insert(keys, k) end
	table.sort(keys, hex_key_lt)
	return keys
end

-- CustomMap → GameMap JSON 形态（scenario.rs 建图段逐条对应）
function maps.to_game_map(m)
	local gm = {
		cols = m.cols, rows = m.rows, time_of_day = m.time_of_day,
		obstacles = {}, forests = {}, buildings = {}, water = {}, roads = {},
		building_types = {}, elevations = {},
	}
	-- add_* 顺序与旧版一致：obstacles → forests → building_types → buildings → water → roads → elevations
	local function add_pairs(list, target)
		local set = {}
		for _, p in list do
			local key = axial_key(p[1], p[2])
			if not set[key] then
				set[key] = true
				table.insert(target, key)
			end
		end
		table.sort(target, hex_key_lt)
	end
	add_pairs(m.obstacles, gm.obstacles)
	add_pairs(m.forests, gm.forests)
	for k, v in pairs(m.building_types) do gm.building_types[k] = v end
	add_pairs(m.buildings, gm.buildings)
	add_pairs(m.water, gm.water)
	add_pairs(m.roads, gm.roads)
	-- 海拔：夹紧 -2..5；重复坐标最后一条为准（add_elevation）
	for _, e in m.elevations do
		local v = math.max(-2, math.min(5, e[3]))
		if v ~= 0 then
			gm.elevations[axial_key(e[1], e[2])] = v
		else
			gm.elevations[axial_key(e[1], e[2])] = nil
		end
	end
	return gm
end

maps.sorted_hex_keys = sorted_keys
maps.hex_key_lt = hex_key_lt
maps.axial_key = axial_key

-- 差分 dump
function maps.dump(): any
	local out = {}
	for _, name in maps.list() do
		local ok, m = pcall(maps.load, name)
		if ok then
			out[name] = { custom = m, game_map = maps.to_game_map(m) }
		end
	end
	return out
end

return maps