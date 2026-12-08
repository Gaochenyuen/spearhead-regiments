-- 战役层：逐字移植 ai/src/v2/operational.rs。
local catalog = require("content.catalog")
local core = require("rules.core")
local supply = require("rules.supply")
local turn = require("rules.turn")
local keypoints = require("rules.keypoints")
local weapons = require("rules.weapons")
local U = require("ai.v2.util")
local eval = require("ai.v2.eval")
local threat = require("ai.v2.threat")
local maps = require("content.maps")

local operational = {}

local ROLE_PRIORITY = { Recon = 6, FireSupport = 5, AntiArmor = 4, AntiAir = 3, Assault = 2, Reserve = 1 }
local ROLE_NAME = { Recon = "侦察", FireSupport = "火力", AntiArmor = "反装甲", AntiAir = "防空", Assault = "突击", Reserve = "预备" }

function operational.role_priority(role: string): number
	return ROLE_PRIORITY[role] or 2
end
function operational.role_name(role: string): string
	return ROLE_NAME[role] or "突击"
end

local DEFAULT_CFG = {
	style = "Defender", recon_units = 1, recon_forward = 6, focus_attacks = 3,
	arty_hit_center = 77, arty_hit_edge = 43, mortar_hit_center = 70,
	retreat_threats = 2, cover_search = 2, defend_radius = 11, assault_gap = 15,
	hq_spread = 1, village_hold = 1, platoon_points = 68, platoon_count = 2,
	arty_platoons = 2, recon_per = 1, armor_per = 2, recon_retreat = 2,
	platoon_retreat = 2, platoon_pattern = 0,
}
operational.DEFAULT_CFG = DEFAULT_CFG

function operational.cfg_of(s: any, team: string): any
	return (s.ai_configs or {})[team] or DEFAULT_CFG
end

-- Mission -------------------------------------------------------------------

function operational.mission_of(s: any, team: string): string
	if team == "Ai" then
		local c = s.custom
		return if (c ~= nil and c.campaign) then "Defend" else "Attack"
	end
	local rule = keypoints.player_victory_rule(s)
	if rule.mode == "hold_all_at_turn" then
		return "Hold"
	elseif rule.mode == "hold_any_at_end" then
		return "Defend"
	end
	return "Attack"
end

function operational.mission_name(m: string): string
	if m == "Hold" then
		return "坚守"
	elseif m == "Defend" then
		return "固守"
	end
	return "进攻"
end

-- Operation 访问器 ----------------------------------------------------------

function operational.role_of(op: any, label: string): string
	return op.roles[label] or "Assault"
end

function operational.objective_for(op: any, label: string): string?
	return op.unit_objectives[label] or op.objective
end

local function team_centroid(s: any, team: string): string?
	local us = core.units_of(s, team)
	if #us == 0 then
		return nil
	end
	local sc, sr = 0, 0
	for _, u in us do
		local c, r = U.offset(u.pos)
		sc += c
		sr += r
	end
	return U.from_offset(sc // #us, sr // #us)
end

local function kp_min_dist(s: any, from: string, pred: (any) -> boolean): string?
	local best, best_d = nil, math.huge
	for _, h in maps.sorted_hex_keys(s.keypoints or {}) do
		if pred(s.keypoints[h]) then
			local d = U.dist(from, h)
			if d < best_d then
				best_d = d
				best = h
			end
		end
	end
	return best
end

function operational.objective(s: any, world: any, team: string, from: string): string?
	if turn.defense_triggered(s, team) then
		return supply.hq_pos(s, team)
	end
	local opp = core.opponent(team)
	if turn.sustain_assault_ready(s, team) then
		local h = kp_min_dist(s, from, function(kp)
			return kp.controller == opp
		end)
		if h ~= nil then
			return h
		end
	end
	if s.sustain then
		local h = kp_min_dist(s, from, function(kp)
			return kp.owner == team and kp.controller ~= team
		end)
		if h ~= nil then
			return h
		end
		h = kp_min_dist(s, from, function(kp)
			return kp.controller == opp
		end)
		if h ~= nil then
			return h
		end
	end
	local best, best_d = nil, math.huge
	for _, e in world.visible_enemies do
		local d = U.dist(from, e.pos)
		if d < best_d then
			best_d = d
			best = e.pos
		end
	end
	if best ~= nil then
		return best
	end
	local g = (s.ghosts or {})[team]
	if g ~= nil then
		local bh, bd = nil, math.huge
		for _, h in maps.sorted_hex_keys(g) do
			local d = U.dist(from, h)
			if d < bd then
				bd = d
				bh = h
			end
		end
		if bh ~= nil then
			return bh
		end
	end
	for _, h in maps.sorted_hex_keys(s.keypoints or {}) do
		local kp = s.keypoints[h]
		if kp.owner == opp and kp.center then
			return h
		end
	end
	local seen = (s.hq_seen or {})[team]
	if seen ~= nil then
		return seen
	end
	return U.from_offset(s.map.cols // 2, s.map.rows // 2)
end

local function pick_focus(s: any, world: any, team: string): string?
	local best_score, best_h = nil, nil
	local us = core.units_of(s, team)
	for _, e in world.visible_enemies do
		local ek = U.kind(e)
		local earmor = weapons.armor(e)
		local helpers = 0
		for _, u in us do
			if U.can_target_unit(u, ek) and weapons.eff_attack(u) >= earmor then
				helpers += 1
			end
		end
		if helpers == 0 then
			continue
		end
		local tv = eval.kind_value(ek)
		local score = tv * (1.0 + 0.3 * helpers) / math.max(e.hp, 1)
		if best_score == nil or score > best_score then
			best_score = score
			best_h = e.pos
		end
	end
	return best_h
end

local RECON_BEHAVIOR = { Drone = true, Scout = true, SpecialForces = true, AttackHeli = true }

local function assign_roles(s: any, team: string, cfg: any): { [string]: string }
	local recon_max = math.max(1, math.min(cfg.recon_units, 3))
	local roles = {}
	local cands = {}
	for _, u in core.units_of(s, team) do
		if RECON_BEHAVIOR[U.behavior(u)] then
			cands[#cands + 1] = { v = core.vision_of(s, u), label = u.label }
		end
	end
	U.stable_sort(cands, function(a, b)
		return a.v > b.v
	end)
	for i, c in cands do
		if i <= recon_max then
			roles[c.label] = "Recon"
		end
	end
	for _, u in core.units_of(s, team) do
		if roles[u.label] ~= nil then
			continue
		end
		local b = U.behavior(u)
		local role
		if b == "Howitzer" or b == "Mortar" or b == "MortarSquad" then
			role = "FireSupport"
		elseif b == "AaInfantry" or b == "AaMgv" or b == "AaLauncher" then
			role = "AntiAir"
		elseif b == "Atgm" or b == "Javelin" or b == "Tank" or b == "HeavyTank"
			or b == "CavalryIfv" or b == "Ifv" or b == "Scout" then
			role = "AntiArmor"
		elseif b == "Truck" or b == "TransportHeli" or b == "HeavyTransportHeli" then
			role = "Reserve"
		else
			role = "Assault"
		end
		roles[u.label] = role
	end
	return roles
end

-- 据点分类 ------------------------------------------------------------------

local function keypoint_lists(s: any, team: string, from: string, front: string?): ({ string }, { string })
	local targets, held = {}, {}
	for _, h in maps.sorted_hex_keys(s.keypoints or {}) do
		local kp = s.keypoints[h]
		if not kp.center then
			if kp.controller ~= team then
				targets[#targets + 1] = h
			else
				held[#held + 1] = h
			end
		end
	end
	U.stable_sort(targets, function(a, b)
		return U.dist(from, a) < U.dist(from, b)
	end)
	U.stable_sort(held, function(a, b)
		local da = if front ~= nil then U.dist(front, a) else 0
		local db = if front ~= nil then U.dist(front, b) else 0
		return da < db
	end)
	return targets, held
end

local function enemy_front(s: any, world: any, team: string): string?
	if #world.visible_enemies > 0 then
		local n = #world.visible_enemies
		local sc, sr = 0, 0
		for _, e in world.visible_enemies do
			local c, r = U.offset(e.pos)
			sc += c
			sr += r
		end
		return U.from_offset(sc // n, sr // n)
	end
	local opp = core.opponent(team)
	for _, h in maps.sorted_hex_keys(s.keypoints or {}) do
		local kp = s.keypoints[h]
		if kp.center and kp.owner == opp then
			return h
		end
	end
	return nil
end

local EXCLUDED_GARRISON = { Truck = true, TransportHeli = true, HeavyTransportHeli = true, Supply = true, Howitzer = true }

local function garrison_slots(mission: string): number
	return if mission == "Defend" then 2 else 1
end

local function add_threat(t: any, k: any, w: number)
	if catalog.is_air(k) then
		t.air += w
	elseif catalog.armor_for(k, "Us") >= 3 then
		t.armor += w
	elseif catalog.is_foot(k) then
		t.infantry += w
	end
end

local function threat_mix(world: any): any
	local t = { air = 0.0, armor = 0.0, infantry = 0.0 }
	for _, e in world.visible_enemies do
		add_threat(t, U.kind(e), 1.0)
	end
	for _, g in world.ghosts do
		add_threat(t, g[2], 1.0 / (1.0 + g[3]))
	end
	return t
end

local ARMOR_BEHAVIOR = { Atgm = true, Javelin = true, Tank = true, HeavyTank = true, CavalryIfv = true }

local function garrison_fit(u: any, kp: string, mix: any): number
	local s = eval.unit_strength(u)
	local b = U.behavior(u)
	if mix.air > 0.0 and U.is_aa(U.kind(u)) then
		s += 6.0 * math.min(mix.air, 3.0)
	end
	if mix.armor > 0.0 and ARMOR_BEHAVIOR[b] then
		s += 4.0 * math.min(mix.armor, 3.0)
	end
	if mix.infantry > 0.0 and (catalog.is_foot(U.kind(u)) or b == "HumveeHmg" or b == "AaMgv") then
		s += 3.0 * math.min(mix.infantry, 3.0)
	end
	s -= 0.35 * U.dist(u.pos, kp)
	if u.pos == kp then
		s += 5.0
	end
	return s
end

local function strike_fit(u: any): number
	local s = eval.unit_strength(u)
	local b = U.behavior(u)
	if catalog.is_air(U.kind(u)) then
		s -= 4.0
	end
	if b == "Tank" or b == "HeavyTank" or b == "CavalryIfv" or b == "Ifv" then
		s += 6.0
	elseif b == "AaInfantry" or b == "AaLauncher" then
		s -= 4.0
	elseif b == "Howitzer" or b == "Mortar" or b == "MortarSquad" then
		s -= 6.0
	end
	return s
end

local function own_strength(s: any, team: string): number
	local total = 0.0
	for _, u in core.units_of(s, team) do
		total += eval.unit_strength(u)
		for _, p in u.passengers do
			total += eval.unit_strength(p)
		end
	end
	return total
end

local function known_enemy_strength(world: any): number
	local s = 0.0
	for _, e in world.visible_enemies do
		s += eval.unit_strength(e)
	end
	for _, g in world.ghosts do
		s += eval.kind_value(g[2]) * 0.5 / (1.0 + g[3])
	end
	return s
end

local function plan_mission_objectives(s, world, team, mission, targets, held, base_guards)
	local unit_objectives, garrisons = {}, {}
	local pool = {}
	for _, u in core.units_of(s, team) do
		if not EXCLUDED_GARRISON[U.behavior(u)] and not base_guards[u.label] then
			pool[#pool + 1] = U.deep_copy(u)
		end
	end
	if #pool == 0 then
		return unit_objectives, garrisons
	end
	local mix = threat_mix(world)
	local slots = garrison_slots(mission)
	local raw_need = #held * slots
	local need
	if mission == "Defend" then
		need = math.min(raw_need, #pool)
	else
		need = math.min(raw_need, math.max(#pool - 2, 0))
	end
	if mission == "Defend" and #targets > 0 then
		local surplus = own_strength(s, team) > known_enemy_strength(world) * 1.2
		local spare = math.max(#pool - need, 0)
		if surplus and spare >= 2 then
			local n = math.min(2, spare)
			U.stable_sort(pool, function(a, b)
				return strike_fit(a) > strike_fit(b)
			end)
			local picked = {}
			for i = 1, n do
				unit_objectives[pool[i].label] = targets[1]
				picked[pool[i].label] = true
			end
			local rest = {}
			for _, u in pool do
				if not picked[u.label] then
					rest[#rest + 1] = u
				end
			end
			pool = rest
		end
	end
	local remaining = need
	for _, kp in held do
		if remaining == 0 then
			break
		end
		local left = math.min(slots, remaining)
		while left > 0 and #pool > 0 do
			-- max_by 取最后一个最大值
			local best_i, best_fit = 1, -math.huge
			for i, u in pool do
				local f = garrison_fit(u, kp, mix)
				if f >= best_fit then
					best_fit = f
					best_i = i
				end
			end
			local u = table.remove(pool, best_i)
			garrisons[u.label] = kp
			unit_objectives[u.label] = kp
			left -= 1
			remaining -= 1
		end
	end
	for _, u in pool do
		local obj
		if mission == "Defend" then
			local bh, bd = nil, math.huge
			for _, kp in held do
				local d = U.dist(u.pos, kp)
				if d < bd then
					bd = d
					bh = kp
				end
			end
			obj = bh or targets[1]
		else
			obj = targets[1]
		end
		if obj ~= nil then
			unit_objectives[u.label] = obj
		end
	end
	return unit_objectives, garrisons
end

local function guard_posts(s: any, team: string): { string }
	local hq = supply.hq_pos(s, team)
	if hq == nil then
		return {}
	end
	local hc, hr = U.offset(hq)
	local cands = {}
	for dc = -2, 2 do
		for dr = -2, 2 do
			local h = U.from_offset(hc + dc, hr + dr)
			if U.contains(s, h) and not U.set(s.map.obstacles)[h] and not U.set(s.map.water)[h] then
				local d = U.dist(hq, h)
				if d <= 2 then
					cands[#cands + 1] = { d = d, m = math.abs(dc) + math.abs(dr), h = h }
				end
			end
		end
	end
	U.stable_sort(cands, function(a, b)
		if a.d ~= b.d then
			return a.d < b.d
		end
		return a.m < b.m
	end)
	local out = {}
	for i, c in cands do
		out[i] = c.h
	end
	return out
end

local function base_guard_assignment(s: any, team: string, unit_objectives: any): { [string]: boolean }
	local guards = {}
	local aa = {}
	for _, u in core.units_of(s, team) do
		if U.behavior(u) == "AaInfantry" then
			aa[#aa + 1] = u
		end
	end
	if #aa == 0 then
		return guards
	end
	local hq = supply.hq_pos(s, team)
	if hq == nil then
		return guards
	end
	U.stable_sort(aa, function(a, b)
		return U.dist(a.pos, hq) < U.dist(b.pos, hq)
	end)
	local posts = guard_posts(s, team)
	for i = 1, math.min(2, #aa) do
		local u = aa[i]
		guards[u.label] = true
		unit_objectives[u.label] = posts[i] or hq
	end
	return guards
end

-- build ---------------------------------------------------------------------

function operational.build(s: any, world: any, team: string): any
	local cfg = operational.cfg_of(s, team)
	local mission = operational.mission_of(s, team)
	local hq = supply.hq_pos(s, team)
	local from = hq or team_centroid(s, team) or U.from_offset(s.map.cols // 2, s.map.rows // 2)
	local teams = threat.teams_for(s, world, team)
	local defending = turn.defense_triggered(s, team)
	local front = enemy_front(s, world, team)
	local targets, held = keypoint_lists(s, team, from, front)
	local guard_objectives = {}
	local base_guards = base_guard_assignment(s, team, guard_objectives)
	local unit_objectives, garrisons = {}, {}
	local has_kp = next(s.keypoints or {}) ~= nil
	if not defending then
		if not has_kp then
			if #teams > 0 then
				unit_objectives = threat.assign_units(s, team, teams)
			end
		else
			unit_objectives, garrisons = plan_mission_objectives(s, world, team, mission, targets, held, base_guards)
		end
	end
	for label, post in guard_objectives do
		unit_objectives[label] = post
	end
	local objective
	if defending then
		objective = hq
	elseif has_kp then
		if mission == "Defend" then
			objective = held[1] or targets[1] or (teams[1] and teams[1].center) or operational.objective(s, world, team, from)
		else
			objective = targets[1] or (teams[1] and teams[1].center) or operational.objective(s, world, team, from)
		end
	elseif teams[1] ~= nil then
		objective = teams[1].center
	else
		objective = operational.objective(s, world, team, from)
	end
	-- recon_target
	local recon_target = (teams[1] and teams[1].center) or targets[1]
	if recon_target == nil then
		local bh, bd = nil, math.huge
		for _, e in world.visible_enemies do
			local d = U.dist(from, e.pos)
			if d < bd then
				bd = d
				bh = e.pos
			end
		end
		recon_target = bh
	end
	if recon_target == nil then
		local bh, bd = nil, math.huge
		for _, g in world.ghosts do
			local d = U.dist(from, g[1])
			if d < bd then
				bd = d
				bh = g[1]
			end
		end
		recon_target = bh
	end
	if recon_target == nil then
		local bh, bd = nil, math.huge
		for _, h in require("ai.v2.belief").hotspots(world.belief, 8) do
			local d = U.dist(from, h)
			if d < bd then
				bd = d
				bh = h
			end
		end
		recon_target = bh
	end
	recon_target = recon_target or objective or U.from_offset(s.map.cols // 2, s.map.rows // 2)
	local focus = pick_focus(s, world, team)
	local roles = assign_roles(s, team, cfg)
	return {
		roles = roles, focus = focus, objective = objective, recon_target = recon_target,
		hq = hq, teams = teams, unit_objectives = unit_objectives, base_guards = base_guards,
		mission = mission, targets = targets, held = held, garrisons = garrisons,
	}
end

return operational
