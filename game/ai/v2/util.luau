-- v2 共享助手：hex/兵种谓词/ops 封装/稳定排序/盘面克隆。
-- 规则 API 全部来自已移植的 rules/*（只读复用）。
local catalog = require("content.catalog")
local core = require("rules.core")
local geometry = require("rules.geometry")
local weapons = require("rules.weapons")
local combat = require("rules.combat")

local U = {}

-- hex -----------------------------------------------------------------------

function U.parse(h: string): (number, number)
	local q, r = h:match("^(-?%d+),(-?%d+)$")
	return tonumber(q), tonumber(r)
end

function U.key(q: number, r: number): string
	return q .. "," .. r
end

function U.label(h: string): string
	local q, r = U.parse(h)
	return ops.hex.label(q, r)
end

function U.dist(a: string, b: string): number
	local q1, r1 = U.parse(a)
	local q2, r2 = U.parse(b)
	return ops.hex.distance(q1, r1, q2, r2)
end

function U.neighbors(h: string): { string }
	local q, r = U.parse(h)
	return ops.hex.neighbors(q, r)
end

function U.offset(h: string): (number, number)
	local q, r = U.parse(h)
	return ops.hex.to_offset(q, r)
end

function U.from_offset(c: number, r: number): string
	local q, rr = ops.hex.from_offset(c, r)
	return U.key(q, rr)
end

function U.contains(s: any, h: string): boolean
	local c, r = U.offset(h)
	return c >= 0 and c < s.map.cols and r >= 0 and r < s.map.rows
end

function U.set(arr: { string }?): { [string]: boolean }
	local t = {}
	for _, k in arr or {} do
		t[k] = true
	end
	return t
end

-- 兵种谓词 ------------------------------------------------------------------

function U.kind(u: any): any
	return core.kind_of(u)
end

function U.behavior(u: any): string
	return catalog.behavior_base(core.kind_of(u))
end

function U.behavior_k(k: any): string
	return catalog.behavior_base(k)
end

function U.value(k: any): number
	return catalog.stats(k, "Us").value
end

function U.movement(u: any): number
	return catalog.movement_for(core.kind_of(u), u.faction or "Us")
end

function U.armor(u: any): number
	return weapons.armor(u)
end

function U.eff_attack(u: any): number
	return weapons.eff_attack(u)
end

function U.eff_range(s: any, u: any): number
	return combat.eff_range(s, u)
end

function U.can_attack(k: any): boolean
	return catalog.attack_for(k, "Us") > 0
end

function U.can_damage(u: any, target: any): boolean
	return weapons.eff_attack(u) >= weapons.armor(target)
end

function U.can_target_unit(u: any, target_kind: any): boolean
	return weapons.can_target_unit(u, target_kind)
end

function U.survivability(u: any): number
	return weapons.survivability(u)
end

function U.max_hp(u: any): number
	return catalog.max_hp(core.kind_of(u), u.faction or "Us")
end

function U.is_aa(k: any): boolean
	return catalog.rules(k).interception ~= nil
end

function U.is_area_attacker(k: any): boolean
	return catalog.rules(k).primary.area_hit ~= nil
end

function U.artillery_suppresses(k: any, target_kind: any): boolean
	local r = catalog.rules(k)
	if r.suppress_foot_only then
		return catalog.is_foot(target_kind)
	end
	return not U.is_area_attacker(k) or catalog.armor_for(target_kind, "Us") < 2
end

-- ops 封装 ------------------------------------------------------------------

function U.caps(u: any): any
	local k = core.kind_of(u)
	return {
		air = catalog.is_air(k),
		vehicle = catalog.is_vehicle(k),
		foot = catalog.is_foot(k),
		side = if u.team == "Player" then 0 else 1,
	}
end

function U.reachable(s: any, u: any): { string }
	local r = ops.path.reachable({
		grid = geometry.grid_of(s),
		from = u.pos,
		budget = U.movement(u),
		caps = U.caps(u),
		occupancy = geometry.occupancy_of(s),
	})
	return r.hexes
end

-- 每格危险度（旧 map.rs danger_at）：敌方机动+射程覆盖且能破甲的计数。
function U.danger_map(s: any, mover: any): { [string]: number }
	local night = core.is_night(s)
	local armor = weapons.armor(mover)
	local foes = {}
	for _, u in core.board_units(s) do
		if u.team ~= mover.team then
			local er = weapons.eff_range_at(u, night)
			if weapons.eff_attack(u) >= armor then
				table.insert(foes, { pos = u.pos, range = er })
			end
		end
	end
	local threat = {}
	for row = 0, s.map.rows - 1 do
		for col = 0, s.map.cols - 1 do
			local h = U.from_offset(col, row)
			local d = 0.0
			for _, f in foes do
				if U.dist(f.pos, h) <= f.range then
					d += 1.0
				end
			end
			if d > 0.0 then
				threat[h] = d
			end
		end
	end
	return threat
end

function U.plan_move(s: any, u: any, start: string, target: string, avoid: boolean): { string }
	return ops.path.plan_move({
		grid = geometry.grid_of(s),
		from = start,
		target = target,
		budget = U.movement(u),
		caps = U.caps(u),
		avoid_threats = avoid,
		threat = if avoid then U.danger_map(s, u) else {},
		occupancy = geometry.occupancy_of(s),
	})
end

-- 稳定排序（Rust sort_by 稳定）：序号装饰，比较器返回 true 表示 a 先于 b。
function U.stable_sort(arr: { any }, less: (any, any) -> boolean)
	local dec = {}
	for i, v in arr do
		dec[i] = { v = v, i = i }
	end
	table.sort(dec, function(a, b)
		if less(a.v, b.v) then
			return true
		end
		if less(b.v, a.v) then
			return false
		end
		return a.i < b.i
	end)
	for i, d in dec do
		arr[i] = d.v
	end
end

-- 整排费用/标签（platoon.rs；strategic/operational 用） -----------------------

function U.discounted(total: number): number
	return (total * 7 + 9) // 10
end

function U.platoon_cost(p: any, faction: string): number
	local total = 0
	for _, g in p.groups do
		local c = require("rules.deployment").recruit_cost_for(catalog.parse_kind(g.kind), faction)
		for _, ck in g.cargo or {} do
			c += require("rules.deployment").recruit_cost_for(catalog.parse_kind(ck), faction)
		end
		total += c * g.count
	end
	return U.discounted(total)
end

function U.platoon_label(p: any, faction: string): string
	if p.variant ~= nil then
		return p.name .. "（" .. core.name_for(catalog.parse_kind(p.variant), faction) .. "）"
	end
	return p.name
end

-- 盘面克隆/瞬态清理（束搜索用） ----------------------------------------------

local function deep_copy(t: any): any
	if type(t) ~= "table" then
		return t
	end
	local out = {}
	for k, v in t do
		out[k] = deep_copy(v)
	end
	return out
end

U.deep_copy = deep_copy

function U.clone_state(s: any): any
	return deep_copy(s)
end

function U.strip_transient(s: any)
	s.event_log = {}
	s.ui_events = {}
	s.battle_events = {}
	s.notices = {}
	s.killed_hexes = {}
end

return U
