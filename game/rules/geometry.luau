-- state → ops 输入转换（RULES_PORT.md §4：算子输入统一在此构造）。
-- 语义对应旧版 decisions.rs vision/unit_sight/observer_distances 的输入准备段。

local catalog = require("content.catalog")
local maps = require("content.maps")
local core = require("rules.core")

local geometry = {}

local function side_of(team: string): number
	if team == "Player" then
		return 0
	end
	return 1
end

-- map 集合 → Grid（行优先 cells；flags 位：OBSTACLE=1 FOREST=2 BUILDING=4 WATER=8 ROAD=16）
function geometry.grid_of(s: any): any
	local m = s.map
	-- serde skip_serializing_if：空 elevations/building_types 等键可能缺失
	local elevations = m.elevations or {}
	local lookup = {}
	for _, name in { "obstacles", "forests", "buildings", "water", "roads" } do
		local t = {}
		for _, key in m[name] or {} do
			t[key] = true
		end
		lookup[name] = t
	end
	local cells = {}
	local i = 0
	for row = 0, m.rows - 1 do
		for col = 0, m.cols - 1 do
			local key = maps.axial_key(col, row)
			local flags = 0
			if lookup.obstacles[key] then flags += 1 end
			if lookup.forests[key] then flags += 2 end
			if lookup.buildings[key] then flags += 4 end
			if lookup.water[key] then flags += 8 end
			if lookup.roads[key] then flags += 16 end
			i += 1
			cells[i] = { flags = flags, elevation = elevations[key] or 0 }
		end
	end
	return { cols = m.cols, rows = m.rows, cells = cells }
end

-- units/air_units → {ground:{hex:side}, air:{hex:side}}
function geometry.occupancy_of(s: any): any
	local ground, air = {}, {}
	for h, u in s.units do
		ground[h] = side_of(u.team)
	end
	for h, u in s.air_units do
		air[h] = side_of(u.team)
	end
	return { ground = ground, air = air }
end

function geometry.smoke_of(s: any): any
	return s.smoke
end

-- 单个观察者（sight 已按昼夜折算；旧 vision_of + unit_elevation 输入）
function geometry.observer_of(s: any, u: any): any
	return {
		pos = u.pos,
		side = side_of(u.team),
		sight = core.vision_of(s, u),
		air = catalog.is_air(core.kind_of(u)),
		rooftop = u.rooftop or false,
	}
end

-- 本方全部观察者：先地面后空中，各层 BTreeMap Hex 序（旧 vision 的遍历序）
function geometry.observers_of(s: any, team: string): { any }
	local out = {}
	for _, e in core.board_entries(s) do
		if e.u.team == team then
			table.insert(out, geometry.observer_of(s, e.u))
		end
	end
	return out
end

-- 视野目标：地面优先其次空中合并（旧 unit_at）。
-- concealment/cover_concealment 一律美制 stats/rules（旧 kind.concealment()/kind.rules()）。
function geometry.targets_of(s: any): any
	local t = {}
	for _, e in core.board_entries(s) do
		if t[e.h] == nil then
			local u = e.u
			local k = core.kind_of(u)
			t[e.h] = {
				side = side_of(u.team),
				rooftop = u.rooftop or false,
				concealment = catalog.stats(k, "Us").concealment,
				cover_concealment = catalog.rules(k).cover_concealment,
			}
		end
	end
	return t
end

-- 接触发现格集合（BTreeSet<Hex> JSON = 数组）
function geometry.contact_of(s: any, team: string): any
	return s.revealed_by_contact[team] or {}
end

return geometry
