-- ai_support 移植（game/ai/support.luau）：旧 ai/src/ai_support.rs 逐字。
-- 提取自 game/ai/v2/support_ref.luau 的逐字回退（已核对旧源），另补
-- dispersion_destination（legacy 散开落点用）。规则 API 只读复用。
-- 暴露：air_defense_suppressed / adjacent_allies / aa_may_maneuver /
--       aa_may_attack / dispersion_destination / call_support。
local catalog = require("content.catalog")
local core = require("rules.core")
local vision = require("rules.vision")
local weapons = require("rules.weapons")
local turn = require("rules.turn")
local rsupport = require("rules.support")
local U = require("ai.v2.util")

local M = {}

-- 4 个助手 ------------------------------------------------------------------

local function air_defense_suppressed(s: any, team: string): boolean
	for _, u in core.units_of(s, team) do
		if weapons.is_aa_weapon(u)
			and ((u.suppression_stacks or 0) > 0 or u.suppressed or (u.display_suppression or 0) > 0) then
			return true
		end
	end
	return false
end

local function adjacent_allies(s: any, team: string, h: string, exclude: string): number
	local n = 0
	for _, u in core.units_of(s, team) do
		if u.team == team and u.label ~= exclude and not catalog.is_air(U.kind(u)) and U.dist(u.pos, h) == 1 then
			n += 1
		end
	end
	return n
end

local function aa_may_maneuver(s: any, team: string, u: any): boolean
	if not weapons.is_aa_weapon(u) then
		return true
	end
	local night = core.is_night(s)
	local known_air, threatened = false, false
	for _, e in core.units_of(s, core.opponent(team)) do
		if vision.is_unit_visible(s, team, e.pos) then
			if catalog.is_air(U.kind(e)) then
				known_air = true
			end
			if U.dist(u.pos, e.pos) <= weapons.eff_range_at(e, night) and U.can_damage(e, u) then
				threatened = true
			end
		end
	end
	return known_air or threatened or turn.defense_triggered(s, team) or turn.sustain_assault_ready(s, team)
end

local function aa_may_attack(s: any, team: string, u: any, target: any): boolean
	if not weapons.is_aa_weapon(u) then
		return true
	end
	return catalog.is_air(U.kind(target)) or aa_may_maneuver(s, team, u)
end

-- 元组字典序比较 -----------------------------------------------------------

local function key_ge(a: { any }, b: { any }): boolean
	for i = 1, math.max(#a, #b) do
		local x, y = a[i], b[i]
		if x == nil then
			return false
		end
		if y == nil then
			return true
		end
		if x ~= y then
			return x > y
		end
	end
	return true
end

local function key_lt(a: { any }, b: { any }): boolean
	for i = 1, math.max(#a, #b) do
		local x, y = a[i], b[i]
		if x == nil then
			return true
		end
		if y == nil then
			return false
		end
		if x ~= y then
			return x < y
		end
	end
	return false
end

-- 散开落点（旧 dispersion_destination，legacy 用） --------------------------

local function dispersion_destination(s: any, u: any, anchor: string, max_step: number): string?
	if catalog.is_air(U.kind(u)) or U.movement(u) <= 0 then
		return nil
	end
	local here = adjacent_allies(s, u.team, u.pos, u.label)
	if here == 0 then
		return nil
	end
	local anchor_dist = U.dist(u.pos, anchor)
	local reachable = U.reachable(s, u)
	local best, best_key = nil, nil
	for _, h in reachable do
		if U.dist(u.pos, h) <= math.max(max_step, 1) and U.dist(h, anchor) <= anchor_dist then
			local allies = adjacent_allies(s, u.team, h, u.label)
			if allies < here then
				local q, r = U.parse(h)
				local key = { allies, U.dist(u.pos, h), U.dist(h, anchor), q, r }
				if best_key == nil or key_lt(key, best_key) then
					best_key = key
					best = h
				end
			end
		end
	end
	return best
end

-- call_support 前置链 -------------------------------------------------------

local function target_value(u: any): number
	if catalog.is_foot(U.kind(u)) then
		return math.max(u.hp, 1)
	end
	return math.max(core.recruit_cost(u), 1)
end

local function penetration(atk: number, armor: number): number
	if atk > armor then
		return 1.0
	elseif atk == armor then
		return 0.5
	end
	return 0.0
end

local function expected_value(s: any, team: string, kind: string, center: string): number
	local kd = rsupport.kind_data(kind)
	local atk = kd.attack
	if kind == "Artillery" then
		local value = 0.0
		for _, h in rsupport.support_blast(s, kind, center) do
			local u = s.units[h]
			if u ~= nil then
				local rate = rsupport.artillery_hit_rate(s, u, h, U.dist(center, h)) / 100.0
				local pen = penetration(atk, weapons.armor(u))
				local damage = if pen > 0.0 then pen elseif weapons.armor(u) < 2 then 0.2 else 0.0
				local sign = if u.team == team then -1.0 else 1.0
				value += sign * rate * math.max(damage, 0.0) * target_value(u)
			end
		end
		return value
	elseif kind == "ArtillerySmoke" then
		return 0.0
	else
		local guns = #rsupport.aa_shooters_covering(s, center, team, team, kind)
		local rate = rsupport.air_raid_hit_rate(kind, guns) / 100.0
		local damage = 0.0
		for _, t in rsupport.strike_targets(s, kind, center, team) do
			local u = t.u
			local v = rate * penetration(atk, weapons.armor(u)) * target_value(u)
			if catalog.is_foot(U.kind(u)) then
				v += 0.5
			end
			damage += v
		end
		local damaged, lost = rsupport.aa_risk(s, center, team, kind)
		local extra = (damaged * (rsupport.SUPPORT_SURCHARGE_DAMAGED - 1.0)
			+ lost * (rsupport.SUPPORT_SURCHARGE_LOST - 1.0)) * kd.cost
		return damage - extra
	end
end

local function is_guided_bomb_target(k: any): boolean
	local b = U.behavior_k(k)
	return b == "Tank" or b == "HeavyTank" or b == "CavalryIfv"
end

local function air_strike_target_condition(s: any, team: string, kind: string, center: string): boolean
	if kind == "GunRun" then
		local n = 0
		for _, h in rsupport.support_blast(s, "GunRun", center) do
			local u = s.units[h]
			if u ~= nil and u.team ~= team and vision.is_unit_visible(s, team, u.pos)
				and catalog.is_vehicle(U.kind(u)) and not is_guided_bomb_target(U.kind(u)) then
				n += 1
			end
		end
		return n >= 3
	elseif kind == "GuidedBomb" then
		for _, h in rsupport.support_blast(s, "GuidedBomb", center) do
			local u = s.units[h]
			if u ~= nil and u.team ~= team and vision.is_unit_visible(s, team, u.pos)
				and is_guided_bomb_target(U.kind(u)) then
				return true
			end
		end
		return false
	end
	return false
end

local function plan_support(s: any, team: string): any
	if not s.support_for_ai or s.deploying or s.winner ~= nil then
		return nil
	end
	local points = rsupport.support_points(s, team)
	local centers = {}
	local seen = {}
	for _, h in require("content.maps").sorted_hex_keys(s.units) do
		local u = s.units[h]
		if u.team ~= team and not seen[u.pos] then
			if vision.is_unit_visible(s, team, u.pos) then
				centers[#centers + 1] = u.pos
				seen[u.pos] = true
			end
		end
	end
	ops.rng.shuffle(s.rng, centers)
	local best_guided, best_gun = nil, nil
	for _, kind in { "GunRun", "GuidedBomb" } do
		local cost = rsupport.support_cost(s, team, kind)
		if cost <= points then
			for _, center in centers do
				if air_strike_target_condition(s, team, kind, center) then
					local value = expected_value(s, team, kind, center)
					if value >= 10.0 then
						local slot = if kind == "GuidedBomb" then best_guided else best_gun
						local better = slot == nil
							or value / cost > slot.value / rsupport.support_cost(s, team, slot.kind)
						if better then
							local plan = { kind = kind, center = center, value = value }
							if kind == "GuidedBomb" then
								best_guided = plan
							else
								best_gun = plan
							end
						end
					end
				end
			end
		end
	end
	if best_guided ~= nil then
		return best_guided
	end
	if best_gun ~= nil then
		return best_gun
	end
	local cost = rsupport.support_cost(s, team, "Artillery")
	if cost > points then
		return nil
	end
	local best = nil
	for _, center in centers do
		local value = expected_value(s, team, "Artillery", center)
		if value >= 10.0 and (best == nil or value > best.value) then
			best = { kind = "Artillery", center = center, value = value }
		end
	end
	return best
end

local function aa_suppression_plan(s: any, team: string, primary: any): any
	if not rsupport.kind_data(primary.kind).air then
		return nil
	end
	local aa_positions = {}
	for _, sh in rsupport.aa_weapons_covering(s, primary.center, team, team, primary.kind) do
		local u = s.units[sh.pos]
		if u ~= nil and weapons.armor(u) < 2 and (u.suppression_stacks or 0) <= 0 then
			aa_positions[#aa_positions + 1] = sh.pos
		end
	end
	if #aa_positions == 0 then
		return nil
	end
	local candidates, cset = {}, {}
	local function add(h)
		if not cset[h] then
			cset[h] = true
			candidates[#candidates + 1] = h
		end
	end
	for _, p in aa_positions do
		add(p)
		for _, n in U.neighbors(p) do
			add(n)
		end
	end
	add(primary.center)
	local options = {}
	for _, center in candidates do
		if U.contains(s, center) then
			local blast = rsupport.support_blast(s, "Artillery", center)
			local bset = U.set(blast)
			local covered = 0
			for _, h in aa_positions do
				if bset[h] then
					covered += 1
				end
			end
			if covered > 0 then
				local friendly = 0
				for _, h in blast do
					local u = s.units[h]
					if u ~= nil and u.team == team then
						friendly += 1
					end
				end
				options[#options + 1] = { covered = covered, friendly = friendly, dist = U.dist(center, primary.center), center = center }
			end
		end
	end
	-- max_by_key 末位胜出
	local function pick(filter_zero: boolean): any
		local best, best_key = nil, nil
		for _, o in options do
			if (not filter_zero) or o.friendly == 0 then
				local key
				if filter_zero then
					key = { o.covered, -o.dist, U.parse(o.center) }
				else
					key = { o.covered, 1000000 - o.friendly, -o.dist, U.parse(o.center) }
				end
				if best_key == nil or key_ge(key, best_key) then
					best_key = key
					best = o
				end
			end
		end
		return best
	end
	local best = pick(true) or pick(false)
	if best == nil then
		return nil
	end
	return { kind = "Artillery", center = best.center, value = best.covered * 10.0 - best.friendly * 15.0 }
end

local function plan_support_package(s: any, team: string): { any }
	local primary = plan_support(s, team)
	if primary == nil then
		return {}
	end
	if not rsupport.kind_data(primary.kind).air then
		return { primary }
	end
	local artillery = aa_suppression_plan(s, team, primary)
	if artillery == nil then
		return { primary }
	end
	local points = rsupport.support_points(s, team)
	local air_cost = rsupport.support_cost(s, team, primary.kind)
	local artillery_cost = rsupport.support_cost(s, team, "Artillery")
	if points < air_cost + artillery_cost then
		if air_cost + artillery_cost > rsupport.support_point_cap(s, team) then
			return { primary }
		end
		return {}
	end
	return { artillery, primary }
end

local function call_support(s: any, team: string): { string }
	if s.test_support_free then
		return {}
	end
	local log_before = #s.event_log
	for _, plan in plan_support_package(s, team) do
		local _, err = rsupport.call_support(s, team, plan.kind, plan.center)
		if err ~= nil then
			break
		end
	end
	local out = {}
	for i = log_before + 1, #s.event_log do
		out[#out + 1] = s.event_log[i]
	end
	return out
end

-- 公开接口 ------------------------------------------------------------------

M.air_defense_suppressed = air_defense_suppressed
M.adjacent_allies = adjacent_allies
M.aa_may_maneuver = aa_may_maneuver
M.aa_may_attack = aa_may_attack
M.dispersion_destination = dispersion_destination
M.call_support = call_support

return M