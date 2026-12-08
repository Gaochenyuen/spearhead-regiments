-- 感知世界：逐字移植 ai/src/v2/world.rs。
local catalog = require("content.catalog")
local core = require("rules.core")
local vision = require("rules.vision")
local weapons = require("rules.weapons")
local combat = require("rules.combat")
local U = require("ai.v2.util")
local belief = require("ai.v2.belief")
local maps = require("content.maps")

local world = {}

local function enemies_of(s: any, team: string): { any }
	return core.units_of(s, core.opponent(team))
end

local function ghosts_of(s: any, team: string): { any }
	local out = {}
	local g = (s.ghosts or {})[team] or {}
	for _, h in maps.sorted_hex_keys(g) do
		local rec = g[h]
		out[#out + 1] = { h, catalog.parse_kind(rec[1]), rec[2] }
	end
	return out
end

function world.build(s: any, team: string): any
	local vr = vision.vision(s, team)
	local vis_set = U.set(vr.enemy_units)
	local visible_enemies = {}
	for _, e in enemies_of(s, team) do
		if vis_set[e.pos] then
			visible_enemies[#visible_enemies + 1] = U.deep_copy(e)
		end
	end
	local w = {
		team = team,
		visible_enemy_hexes = vis_set,
		visible_enemies = visible_enemies,
		terrain = U.set(vr.terrain),
		ghosts = ghosts_of(s, team),
		belief = { p = {}, ground_p = {} },
	}
	w.belief = belief.build(s, w)
	return w
end

function world.refresh_enemies(w: any, s: any)
	local ve = {}
	for _, e in enemies_of(s, w.team) do
		if w.visible_enemy_hexes[e.pos] then
			ve[#ve + 1] = U.deep_copy(e)
		end
	end
	w.visible_enemies = ve
end

function world.info_gain(w: any, s: any, from: string, v: number): number
	if v <= 0 then
		return 0
	end
	local c0, r0 = U.offset(from)
	local count = 0
	for dc = -v, v do
		for dr = -v, v do
			local cc, rr = c0 + dc, r0 + dr
			if cc >= 0 and rr >= 0 and cc < s.map.cols and rr < s.map.rows then
				local h = U.from_offset(cc, rr)
				if U.dist(from, h) <= v and not w.terrain[h] then
					count += 1
				end
			end
		end
	end
	return count
end

function world.los_for(w: any, s: any, attacker: any, ah: string, target: any, th: string): boolean
	return vision.direct_los_ok(s, attacker, ah, target, th)
end

function world.exposure(w: any, s: any, mover: any, h: string): number
	local sum = 0.0
	local t = U.deep_copy(mover)
	t.pos = h
	local target_kind = U.kind(t)
	local t_armor = weapons.armor(t)
	local t_foot = catalog.is_foot(target_kind)
	local surv = weapons.survivability(t) / 100.0
	for _, e in w.visible_enemies do
		local ek = U.kind(e)
		if not U.can_attack(ek) then
			continue
		end
		local d = U.dist(e.pos, h)
		local er = U.eff_range(s, e)
		local reach = U.movement(e) + er
		if d > reach then
			continue
		end
		if not U.can_target_unit(e, target_kind) then
			continue
		end
		local atk = weapons.eff_attack(e)
		if atk < t_armor then
			continue
		end
		local can_now = d <= er
		if can_now and not world.los_for(w, s, e, e.pos, t, h) then
			continue
		end
		local weight = if can_now then 1.0 else 0.4
		local hr = combat.direct_hit_rate(s, e.pos, e, t, h, true, true)
		local p = math.max(0.0, math.min(hr / 100.0, 1.0))
		local dmg
		if not t_foot and atk > t_armor and surv > 0.0 then
			dmg = 1.0 + surv
		elseif weapons.is_heavy_mg_damage_mode(e) and t_foot then
			dmg = 1.0 + surv
		else
			dmg = 1.0
		end
		sum += weight * p * dmg
	end
	return sum
end

return world
