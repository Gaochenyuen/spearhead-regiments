-- 视图生成：游戏状态 → WorldView（引擎协议）。
-- 语义对应旧渲染器读取的视觉字段；可见性按观察方视野解析。
local catalog = require("content.catalog")
local core = require("rules.core")
local vision = require("rules.vision")
local maps = require("content.maps")

local view = {}

-- 旧 units.rs 的空中悬浮高度（按 behavior base 兵种）
local HOVER = { AttackHeli = 7.7, TransportHeli = 8.4, HeavyTransportHeli = 9.2, Drone = 9.8 }

local SIDES = {
	{ color = { 90, 162, 220 }, dark = { 58, 132, 206 }, name = "蓝方" },
	{ color = { 212, 103, 85 }, dark = { 206, 78, 62 }, name = "红方" },
}

local function side(team)
	if team == "Player" then return 0 end
	return 1
end

local function faction_index(f)
	if f == "Ru" then return 1 end
	return 0
end

local function sorted_set_array(t)
	-- BTreeSet<Hex> → 排序数组
	local keys = maps.sorted_hex_keys(t)
	return keys
end

local function unit_view(s, u, viewer, vis)
	local k = catalog.parse_kind(u.kind)
	local base = catalog.behavior_base(k)
	local faction = u.faction or "Us"
	local visible = u.team == viewer
		or s.test_mode
		or (vis ~= nil and vis.enemy_units_set[u.pos] == true)
	local squad_weapon = nil
	local l = catalog.squad_loadout(k)
	if l ~= nil then
		squad_weapon = if l.n == "Gpmg" then "gpmg" else "under"
	end
	local passengers = {}
	for i, p in ipairs(u.passengers or {}) do
		passengers[i] = unit_view(s, p, viewer, vis)
	end
	return {
		model = base,
		variant = catalog.variant_name(k),
		side = side(u.team),
		faction = faction_index(faction),
		pos = u.pos,
		label = u.label,
		hp = u.hp,
		max_hp = catalog.max_hp(k, faction),
		actions_left = u.actions_left,
		foot = catalog.is_foot(k),
		air = catalog.is_air(k),
		deployed = u.deployed,
		rooftop = u.rooftop,
		suppressed = u.suppressed,
		display_suppression = u.display_suppression or 0,
		missile_mode = u.missile_mode,
		aa_mode = u.aa_mode,
		visible = visible,
		passengers = passengers,
		hover = HOVER[base],
		squad_weapon = squad_weapon,
	}
end

-- interaction：flow 模块的交互状态（缺省空）
function view.of(s, viewer, interaction, revision, scene_revision)
	viewer = viewer or "Player"
	local v = vision.vision(s, viewer)
	local vis = { enemy_units_set = {} }
	for _, h in ipairs(v.enemy_units) do vis.enemy_units_set[h] = true end
	local units = {}
	for h, u in pairs(s.units) do units[h] = unit_view(s, u, viewer, vis) end
	local air_units = {}
	for h, u in pairs(s.air_units) do air_units[h] = unit_view(s, u, viewer, vis) end
	local keypoints = {}
	for _, h in maps.sorted_hex_keys(s.keypoints) do
		local kp = s.keypoints[h]
		table.insert(keypoints, {
			hex = h, kind = if kp.center then "hq" else "keypoint",
			owner = if kp.controller ~= nil then side(kp.controller) else nil,
			label = kp.label or "",
		})
	end
	local ghosts = {}
	for h, g in pairs(s.ghosts[viewer] or {}) do
		local model, turn = g[1], g[2]
		table.insert(ghosts, { hex = h, model = catalog.behavior_base(catalog.parse_kind(model)), side = 1 - side(viewer), turn = turn })
	end
	local marks = {}
	for h, t in pairs(s.fog_fire_marks[viewer] or {}) do marks[h] = t end
	local m = s.map
	return {
		revision = revision or 1,
		scene_revision = scene_revision or 1,
		map = {
			cols = m.cols, rows = m.rows, night = m.time_of_day == "night",
			obstacles = m.obstacles or {}, forests = m.forests or {},
			buildings = m.buildings or {}, building_types = m.building_types or {},
			water = m.water or {}, roads = m.roads or {}, elevations = m.elevations or {},
		},
		sides = SIDES,
		units = units,
		air_units = air_units,
		smoke = s.smoke or {},
		keypoints = keypoints,
		fog = { terrain = v.terrain, enemy_units = v.enemy_units, dist = v.dist, reveal_all = s.test_mode },
		ghosts = ghosts,
		fog_fire_marks = marks,
		interaction = interaction or { viewer_side = side(viewer) },
		effects = {},
		test_mode = s.test_mode,
	}
end

return view