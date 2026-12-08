-- 战术层：逐字移植 ai/src/v2/plan.rs。
-- PlanAction = {t="Fire"/"Move"/"Deploy"/"Unload"/"Board"/"Hold", ...}。
-- 贪心路径（search=false，大规模部队）完全确定；束搜索/determinized 以确定性预算实现
-- （去掉旧版墙钟超时；测试用 >24 单位局面走贪心路径，与旧版一致）。
local catalog = require("content.catalog")
local core = require("rules.core")
local vision = require("rules.vision")
local weapons = require("rules.weapons")
local combat = require("rules.combat")
local movement = require("rules.movement")
local deployment = require("rules.deployment")
local turn = require("rules.turn")
local supply = require("rules.supply")
local U = require("ai.v2.util")
local eval = require("ai.v2.eval")
local world = require("ai.v2.world")
local operational = require("ai.v2.operational")
local strategic = require("ai.v2.strategic")
local belief = require("ai.v2.belief")
local S = require("ai.v2.support_ref")
local maps = require("content.maps")

local plan = {}

local FAST_SEARCH_MAX_UNITS = 24

-- 行动顺序/工具 -------------------------------------------------------------

local function is_transport(k: any): boolean
	local b = U.behavior_k(k)
	return b == "Truck" or b == "TransportHeli" or b == "HeavyTransportHeli"
end

local function find_unit_pos(s: any, label: string): string?
	for _, h in maps.sorted_hex_keys(s.units) do
		if s.units[h].label == label then
			return h
		end
	end
	for _, h in maps.sorted_hex_keys(s.air_units) do
		if s.air_units[h].label == label then
			return h
		end
	end
	return nil
end

local function candidate_cap(d: string): number
	if d == "Recruit" then
		return 6
	elseif d == "Veteran" then
		return 20
	elseif d == "Elite" then
		return 32
	end
	return 12
end

local function overkill_factor(committed: any, target: any): number
	local c = committed[target.pos] or 0.0
	if c <= 0.0 then
		return 1.0
	end
	local hp = math.max(target.hp, 1)
	local frac = math.min(c / hp, 1.5)
	if frac >= 1.0 then
		return 0.05
	end
	return math.max(1.0 - 0.75 * frac, 0.1)
end

-- 攻击/位置评分 -------------------------------------------------------------

local function attack_score_from(s, w, op, attacker, target, weights): number?
	if weapons.ammo_shown(attacker) <= 0 or not U.can_attack(U.kind(attacker)) then
		return nil
	end
	if weapons.requires_deploy_to_fire(attacker) and not attacker.deployed then
		return nil
	end
	if U.dist(attacker.pos, target.pos) > U.eff_range(s, attacker) then
		return nil
	end
	if not U.can_target_unit(attacker, U.kind(target)) then
		return nil
	end
	local is_area = U.is_area_attacker(U.kind(attacker))
	if not is_area and not world.los_for(w, s, attacker, attacker.pos, target, target.pos) then
		return nil
	end
	local e = eval.expected_direct(s, attacker, target)
	if e.p_hit <= 0.0 then
		return nil
	end
	if weapons.eff_attack(attacker) < weapons.armor(target) and e.p_suppress <= 0.0 then
		return nil
	end
	local sc = eval.attack_utility(e, target, weights)
	if op.focus == target.pos then
		sc += weights.focus * eval.kind_value(U.kind(target))
	end
	if catalog.is_air(U.kind(target)) and U.is_aa(U.kind(attacker)) then
		sc += weights.focus * 1.5
	end
	return sc
end

local function can_shoot_from(s, w, u, h, e): boolean
	if U.dist(h, e.pos) > U.eff_range(s, u) then
		return false
	end
	if not U.can_target_unit(u, U.kind(e)) then
		return false
	end
	if weapons.eff_attack(u) < weapons.armor(e) then
		return false
	end
	if U.is_area_attacker(U.kind(u)) then
		return true
	end
	return world.los_for(w, s, u, h, e, e.pos)
end

local function engaged(s, w, u, h): boolean
	for _, e in w.visible_enemies do
		if can_shoot_from(s, w, u, h, e) then
			return true
		end
	end
	return false
end

local function position_score(s, w, op, mover, from, to, weights): number
	local role = operational.role_of(op, mover.label)
	local sc = 0.0
	if U.set(s.map.forests)[to] then
		sc += weights.cover * 6.0
	end
	if catalog.is_foot(U.kind(mover)) and U.set(s.map.buildings)[to] then
		sc += weights.cover * 10.0
	end
	if s.smoke[to] ~= nil then
		sc += weights.cover * 8.0
	end
	local exp_w = if role == "Recon" then 0.6 elseif role == "FireSupport" then 1.3 elseif role == "Reserve" then 1.1 else 1.0
	sc -= weights.expose * exp_w * world.exposure(w, s, mover, to)
	local unit_obj = operational.objective_for(op, mover.label)
	local objective
	if role == "Reserve" and not turn.defense_triggered(s, mover.team) then
		objective = op.hq or unit_obj
	else
		objective = unit_obj
	end
	local is_guard = op.base_guards[mover.label] or op.garrisons[mover.label] ~= nil
	local engaged_now = engaged(s, w, mover, from)
	if objective ~= nil then
		if is_guard or not engaged_now then
			local d0 = U.dist(from, objective)
			local d1 = U.dist(to, objective)
			sc += weights.objective * (d0 - d1)
		end
	end
	if role == "Recon" then
		local v = core.vision_of(s, mover)
		local gain = world.info_gain(w, s, to, v) - world.info_gain(w, s, from, v)
		sc += weights.info * gain * 0.15
		if not engaged_now and op.recon_target ~= nil then
			local d0 = U.dist(from, op.recon_target)
			local d1 = U.dist(to, op.recon_target)
			sc += weights.info * (d0 - d1)
		end
	end
	if to ~= from and S.air_defense_suppressed(s, mover.team)
		and not catalog.is_air(U.kind(mover)) and U.dist(from, to) <= 2
		and (objective == nil or U.dist(to, objective) <= U.dist(from, objective)) then
		local here = S.adjacent_allies(s, mover.team, from, mover.label)
		local there = S.adjacent_allies(s, mover.team, to, mover.label)
		if there < here then
			sc += 4.0 * (here - there)
			sc -= 0.2 * U.dist(from, to)
		end
	end
	return sc
end

local function candidate_dests(s, w, op, u, cap): { string }
	local reach = U.reachable(s, u)
	local role = operational.role_of(op, u.label)
	local reference
	if role == "Recon" then
		reference = op.recon_target or operational.objective_for(op, u.label)
	elseif role == "Reserve" and not turn.defense_triggered(s, u.team) then
		reference = op.hq or operational.objective_for(op, u.label)
	else
		reference = operational.objective_for(op, u.label)
	end
	local is_guard = op.base_guards[u.label] or op.garrisons[u.label] ~= nil
	local engaged_now = engaged(s, w, u, u.pos)
	local forests, bld = U.set(s.map.forests), U.set(s.map.buildings)
	local er = U.eff_range(s, u)
	local scored = {}
	for _, h in reach do
		if catalog.is_air(U.kind(u)) then
			local other = s.air_units[h]
			if other ~= nil and other.label ~= u.label then
				continue
			end
		end
		local sc = 0.0
		if reference ~= nil then
			local pull = if engaged_now and not is_guard then 0.25 else 1.0
			sc -= pull * U.dist(h, reference)
		end
		if forests[h] then
			sc += 1.5
		end
		if catalog.is_foot(U.kind(u)) and bld[h] then
			sc += 2.5
		end
		if s.smoke[h] ~= nil then
			sc += 1.5
		end
		for _, e in w.visible_enemies do
			if U.dist(h, e.pos) <= er then
				sc += 1.0
				break
			end
		end
		scored[#scored + 1] = { s = sc, h = h }
	end
	U.stable_sort(scored, function(a, b)
		return a.s > b.s
	end)
	local out = {}
	for i = 1, math.min(cap, #scored) do
		out[i] = scored[i].h
	end
	return out
end

-- 炮击中心 ------------------------------------------------------------------

local function best_blast(s, team, w, op, u): string?
	if weapons.ammo_shown(u) <= 0 or u.actions_left < catalog.stats(U.kind(u), "Us").attack_cost then
		return nil
	end
	local range = U.eff_range(s, u)
	local frontier = { u.pos }
	local seen = { [u.pos] = true }
	local best_score, best_h = nil, nil
	while #frontier > 0 do
		local h = table.remove(frontier) -- LIFO
		for _, n in U.neighbors(h) do
			if U.contains(s, n) and not seen[n] then
				seen[n] = true
				if U.dist(u.pos, n) <= range then
					frontier[#frontier + 1] = n
					if s.air_units[n] ~= nil and s.units[n] == nil then
						continue
					end
					local sc = eval.blast_score(s, team, u, n, w.visible_enemy_hexes, w.ghosts, w.belief)
					if sc > 0.0 and op.focus ~= nil and U.dist(n, op.focus) <= 1 then
						sc += 6.0
					end
					if sc > 4.0 and (best_score == nil or sc > best_score) then
						best_score = sc
						best_h = n
					end
				end
			end
		end
	end
	return best_h
end

-- 运输摆渡 ------------------------------------------------------------------

local TRANSPORT_SAFE_ENEMY = 6
local TRANSPORT_UNLOAD_MIN = 5
local TRANSPORT_PICKUP_REAR = 6
local TRANSPORT_PICKUP_RANGE = 16

local function nearest_enemy_dist(w, h): number
	local m = math.huge
	for _, e in w.visible_enemies do
		m = math.min(m, U.dist(h, e.pos))
	end
	return m
end

local function nearest_friend_dist(s, team, h, exclude): number
	local m = math.huge
	for _, x in core.units_of(s, team) do
		if x.label ~= exclude then
			m = math.min(m, U.dist(h, x.pos))
		end
	end
	return m
end

local function move_toward(s, u, target): any?
	if u.pos == target then
		return nil
	end
	local path = U.plan_move(s, u, u.pos, target, true)
	if #path <= 1 then
		return nil
	end
	return { t = "Move", hex = path[#path] }
end

local function is_blocked(s, h): boolean
	return s.units[h] ~= nil
end

local function transport_unload_action(s, w, u, require_safe): any?
	if #u.passengers == 0 then
		return nil
	end
	local label = u.passengers[1].label
	if catalog.is_air(U.kind(u)) then
		if U.set(s.map.obstacles)[u.pos] or is_blocked(s, u.pos) then
			return nil
		end
		if require_safe and nearest_enemy_dist(w, u.pos) < TRANSPORT_UNLOAD_MIN then
			return nil
		end
		return { t = "Unload", label = label, dest = nil }
	end
	local best_fd, best_h = nil, nil
	for _, n in U.neighbors(u.pos) do
		if U.contains(s, n) and not is_blocked(s, n) and not U.set(s.map.water)[n] then
			if not (require_safe and nearest_enemy_dist(w, n) < TRANSPORT_UNLOAD_MIN) then
				local fd = nearest_friend_dist(s, u.team, n, u.label)
				if best_fd == nil or fd < best_fd then
					best_fd = fd
					best_h = n
				end
			end
		end
	end
	if best_h == nil then
		return nil
	end
	return { t = "Unload", label = label, dest = best_h }
end

local function is_loadable_now(u, inf_pos): boolean
	if catalog.is_air(U.kind(u)) then
		return u.pos == inf_pos
	end
	return U.dist(u.pos, inf_pos) == 1
end

local function pickup_target(s, u, focus): string?
	local best_d, best_h = nil, nil
	for _, x in core.units_of(s, u.team) do
		if x.label ~= u.label and catalog.is_infantry(U.kind(x)) then
			if not (catalog.is_air(U.kind(u)) and x.actions_left < 1) then
				if U.dist(x.pos, focus) > TRANSPORT_PICKUP_REAR then
					local d = U.dist(u.pos, x.pos)
					if d <= TRANSPORT_PICKUP_RANGE and (best_d == nil or d < best_d) then
						best_d = d
						best_h = x.pos
					end
				end
			end
		end
	end
	return best_h
end

local function transport_plan(s, w, op, u): any?
	local team = u.team
	if #u.passengers > 0 then
		local ed = nearest_enemy_dist(w, u.pos)
		if ed <= TRANSPORT_SAFE_ENEMY then
			local a = transport_unload_action(s, w, u, true)
			if a ~= nil then
				return a
			end
			return { t = "Hold" }
		end
		local focus = operational.objective_for(op, u.label) or op.objective
		if focus ~= nil then
			local front_friend, best_d = nil, math.huge
			for _, x in core.units_of(s, team) do
				if x.label ~= u.label and not is_transport(U.kind(x)) then
					local d = U.dist(x.pos, focus)
					if d < best_d then
						best_d = d
						front_friend = x.pos
					end
				end
			end
			local target = front_friend or focus
			local a = move_toward(s, u, target)
			if a ~= nil then
				return a
			end
		end
		local a = transport_unload_action(s, w, u, true)
		if a ~= nil then
			return a
		end
		return { t = "Hold" }
	end
	if #w.visible_enemies > 0 then
		local focus = operational.objective_for(op, u.label) or op.objective
		if focus ~= nil then
			local inf_pos = pickup_target(s, u, focus)
			if inf_pos ~= nil then
				if is_loadable_now(u, inf_pos) then
					return { t = "Board", target = inf_pos }
				end
				local a = move_toward(s, u, inf_pos)
				if a ~= nil then
					return a
				end
			end
		end
	end
	local hq = supply.hq_pos(s, team)
	if hq ~= nil then
		if U.dist(u.pos, hq) <= 1 then
			return { t = "Hold" }
		end
		local a = move_toward(s, u, hq)
		if a ~= nil then
			return a
		end
	end
	return { t = "Hold" }
end

local function transport_action(s, w, u): any?
	if #u.passengers == 0 then
		return nil
	end
	local near = false
	for _, e in w.visible_enemies do
		if U.dist(e.pos, u.pos) <= 4 then
			near = true
			break
		end
	end
	if not near then
		return nil
	end
	if catalog.is_air(U.kind(u)) then
		if not U.set(s.map.obstacles)[u.pos] and not is_blocked(s, u.pos) then
			return { t = "Unload", label = u.passengers[1].label, dest = nil }
		end
		return nil
	end
	local pass = u.passengers[1].label
	for _, n in U.neighbors(u.pos) do
		if U.contains(s, n) and not is_blocked(s, n) and not U.set(s.map.water)[n] then
			return { t = "Unload", label = pass, dest = n }
		end
	end
	return nil
end

-- 特殊武器切换 --------------------------------------------------------------

local function auto_switch_weapons(s, pos, w): (boolean?, string?)
	local u0 = core.unit_at(s, pos)
	if u0 == nil then
		return nil, "单位不存在"
	end
	local u = U.deep_copy(u0)
	if not weapons.is_dual_weapon(u) and not weapons.has_tertiary(u) then
		return false, nil
	end
	local es = w.visible_enemies
	local function heli_in(r)
		for _, e in es do
			if catalog.is_air(U.kind(e)) and U.dist(u.pos, e.pos) <= r then
				return true
			end
		end
		return false
	end
	local function veh_in(r)
		for _, e in es do
			local ek = U.kind(e)
			if not catalog.is_air(ek) and catalog.is_vehicle(ek) and weapons.armor(e) >= 2 and U.dist(u.pos, e.pos) <= r then
				return true
			end
		end
		return false
	end
	local function inf_in_building(r)
		for _, e in es do
			if catalog.is_foot(U.kind(e)) and U.dist(u.pos, e.pos) <= r and U.set(s.map.buildings)[e.pos] then
				return true
			end
		end
		return false
	end
	local function heavy_in(r)
		for _, e in es do
			if U.dist(u.pos, e.pos) <= r and weapons.armor(e) >= 3 then
				return true
			end
		end
		return false
	end
	local function soft_in(r)
		for _, e in es do
			local ek = U.kind(e)
			if not catalog.is_air(ek) and weapons.armor(e) < 2 and not catalog.rules(ek).light_vehicle and U.dist(u.pos, e.pos) <= r then
				return true
			end
		end
		return false
	end
	local b = U.behavior(u)
	local want_aa, want_missile = nil, nil
	if b == "SpecialForces" then
		if veh_in(3) and u.missile_ammo > 0 then
			want_aa, want_missile = false, true
		elseif soft_in(8) and u.aa_ammo > 0 then
			want_aa = true
		else
			want_aa, want_missile = false, false
		end
	elseif catalog.is_squad(U.kind(u).id) then
		local l = catalog.squad_loadout(U.kind(u))
		local mp = catalog.profile("m", l.m)
		local np = catalog.profile("n", l.n)
		local use_m = u.missile_ammo > 0
		if mp.effects.bunker then
			use_m = use_m and inf_in_building(mp.range)
		elseif mp.effects.recoilless then
			use_m = use_m and (veh_in(mp.range) or soft_in(mp.range))
		else
			use_m = use_m and veh_in(mp.range)
		end
		if use_m then
			want_aa, want_missile = false, true
		elseif u.aa_ammo > 0 and (soft_in(np.range) or (np.effects.machine_gun and heli_in(np.range))) then
			want_aa, want_missile = true, false
		else
			want_aa, want_missile = false, false
		end
	elseif b == "WeaponsSquad" then
		if veh_in(5) and u.missile_ammo > 0 then
			want_aa, want_missile = false, true
		elseif soft_in(5) and u.deployed and u.aa_ammo > 0 then
			want_aa = true
		else
			want_aa, want_missile = false, false
		end
	elseif b == "AaMgv" then
		want_missile = heli_in(8) and u.missile_ammo > 0
	elseif b == "Howitzer" then
		want_missile = heavy_in(20) and u.missile_ammo > 0
	elseif b == "Ifv" or b == "CavalryIfv" then
		want_missile = veh_in(8) and u.missile_ammo > 0
	elseif b == "AttackHeli" then
		want_missile = veh_in(9) and u.missile_ammo > 0
	elseif b == "Tank" or b == "HeavyTank" then
		local mg = U.deep_copy(u)
		mg.missile_mode = true
		local mg_range = weapons.eff_range_at(mg, core.is_night(s))
		local main_range = catalog.range_for(U.kind(u), u.faction or "Us")
		if core.is_night(s) and not catalog.rules(U.kind(u)).night_vision then
			main_range = weapons.night_scale(main_range)
		end
		want_missile = u.missile_ammo > 0 and soft_in(mg_range) and not veh_in(main_range)
	end
	local cur = core.unit_at(s, pos)
	if cur == nil then
		return nil, "单位不存在"
	end
	local switched = false
	if want_aa ~= nil and cur.aa_mode ~= want_aa then
		local _, err = combat.toggle_aa_mode(s, pos)
		if err ~= nil then
			return nil, err
		end
		switched = true
	end
	if want_missile ~= nil and cur.missile_mode ~= want_missile then
		local _, err = combat.toggle_missile_mode_for(s, pos, catalog.is_air(U.kind(u)))
		if err ~= nil then
			return nil, err
		end
		switched = true
	end
	return switched, nil
end

-- rank_actions --------------------------------------------------------------

local function rank_actions(s, team, w, op, u, max_n, committed): { any }
	local d = s.ai_difficulty or "Regular"
	local weights = eval.weights_for(d)
	local b = U.behavior(u)
	local uk = U.kind(u)
	if b == "Howitzer" then
		if not u.deployed then
			return { { a = { t = "Deploy" }, s = 0.0 } }
		end
		local t = best_blast(s, team, w, op, u)
		return if t ~= nil then { { a = { t = "Fire", hex = t }, s = 1.0 } } else {}
	end
	if b == "Mortar" or b == "MortarSquad" then
		local t = best_blast(s, team, w, op, u)
		return if t ~= nil then { { a = { t = "Fire", hex = t }, s = 1.0 } } else {}
	end
	if is_transport(uk) then
		local a = transport_plan(s, w, op, u)
		return if a ~= nil then { { a = a, s = 1.0 } } else {}
	end
	local ta = transport_action(s, w, u)
	if ta ~= nil then
		return { { a = ta, s = 0.0 } }
	end
	local out = {}
	local stay_pos = position_score(s, w, op, u, u.pos, u.pos, weights)
	out[#out + 1] = { a = { t = "Hold" }, s = stay_pos }
	local attack_cost = catalog.stats(uk, "Us").attack_cost
	local needs_setup = weapons.requires_deploy_to_fire(u) and not u.deployed
	local aa_hold = weapons.is_aa_weapon(u) and not S.aa_may_maneuver(s, team, u)
	if not needs_setup and U.can_attack(uk) and u.actions_left >= attack_cost and weapons.ammo_shown(u) > 0 then
		for _, t in w.visible_enemies do
			if S.aa_may_attack(s, team, u, t) then
				local sc = attack_score_from(s, w, op, u, t, weights)
				if sc ~= nil then
					sc = sc * overkill_factor(committed, t)
					out[#out + 1] = { a = { t = "Fire", hex = t.pos }, s = sc + stay_pos }
				end
			end
		end
	end
	if U.movement(u) > 0 and not aa_hold then
		local can_move_and_fire = not needs_setup and d ~= "Recruit" and U.can_attack(uk)
			and u.actions_left >= 1 + attack_cost and weapons.ammo_shown(u) > 0
		for _, dest in candidate_dests(s, w, op, u, candidate_cap(d)) do
			local mover = U.deep_copy(u)
			mover.pos = dest
			if weapons.can_deploy(mover) then
				mover.deployed = false
			end
			local atk = 0.0
			if can_move_and_fire then
				for _, t in w.visible_enemies do
					local sc = attack_score_from(s, w, op, mover, t, weights)
					if sc ~= nil then
						sc = sc * overkill_factor(committed, t)
						if sc > atk then
							atk = sc
						end
					end
				end
			end
			local ps = position_score(s, w, op, mover, u.pos, dest, weights)
			out[#out + 1] = { a = { t = "Move", hex = dest }, s = atk + ps }
		end
	end
	if needs_setup and u.actions_left >= 1 then
		local deployed_u = U.deep_copy(u)
		deployed_u.deployed = true
		local sc = stay_pos
		if u.actions_left >= 1 + attack_cost and U.can_attack(uk) and weapons.ammo_shown(u) > 0 then
			for _, t in w.visible_enemies do
				local ts = attack_score_from(s, w, op, deployed_u, t, weights)
				if ts ~= nil then
					ts = ts * overkill_factor(committed, t)
					sc = math.max(sc, ts + stay_pos)
				end
			end
		end
		out[#out + 1] = { a = { t = "Deploy" }, s = sc }
	end
	U.stable_sort(out, function(x, y)
		return x.s > y.s
	end)
	local res = {}
	for i = 1, math.min(math.max(max_n, 1), #out) do
		res[i] = out[i]
	end
	return res
end

local function choose_action(s, team, w, op, u, committed): any?
	local ranked = rank_actions(s, team, w, op, u, 1, committed)
	if #ranked > 0 then
		return ranked[1].a
	end
	return nil
end

-- approach ------------------------------------------------------------------

local function approach(s, op, u, log): string?
	if U.movement(u) <= 0 then
		return nil
	end
	if weapons.is_aa_weapon(u) and not S.aa_may_maneuver(s, u.team, u) then
		return nil
	end
	local obj
	if operational.role_of(op, u.label) == "Recon" then
		obj = op.recon_target or operational.objective_for(op, u.label)
	else
		obj = operational.objective_for(op, u.label)
	end
	if obj == nil then
		return nil
	end
	local path = U.plan_move(s, u, u.pos, obj, true)
	if #path <= 1 then
		return nil
	end
	local np, err = movement.move_unit(s, u.pos, path, catalog.is_air(U.kind(u)))
	if err ~= nil then
		return nil
	end
	log[#log + 1] = string.format("[AI] %s 推进 → %s", core.name_with_label(u), U.label(np))
	return np
end

-- 齐射 ----------------------------------------------------------------------

local function try_volley(s, team, log): { [string]: boolean }
	local done = {}
	local cache = (s.vis_cache or {})[team]
	local vis
	if cache ~= nil and cache[1] == s.turn then
		vis = U.set(cache[2])
	else
		vis = U.set(vision.vision(s, team).enemy_units)
	end
	local target = nil
	for _, e in core.units_of(s, core.opponent(team)) do
		local b = U.behavior(e)
		if (b == "HeavyTank" or b == "CavalryIfv") and e.ad_uses > 0 and vis[e.pos] then
			target = e
			break
		end
	end
	if target == nil then
		return done
	end
	local orders = {}
	for _, u in core.units_of(s, team) do
		local uk = U.kind(u)
		if U.can_attack(uk) and u.actions_left >= catalog.stats(uk, "Us").attack_cost and weapons.ammo_shown(u) > 0 then
			if S.aa_may_attack(s, team, u, target) and U.can_target_unit(u, U.kind(target)) then
				local is_area = U.is_area_attacker(uk)
				if is_area or weapons.eff_attack(u) >= weapons.armor(target) then
					local order = {
						attacker = u.pos, target = target.pos, air_first = catalog.is_air(uk),
						aa_mode = u.aa_mode, missile_mode = u.missile_mode,
					}
					local _, err = combat.validate_simul_order(s, order)
					if err == nil then
						orders[#orders + 1] = order
					end
				end
			end
		end
	end
	if #orders < 2 then
		return done
	end
	local outcomes, err = combat.simultaneous_attack(s, orders)
	if err == nil then
		for _, o in outcomes do
			log[#log + 1] = "[AI] " .. o.message
		end
		for _, o in orders do
			local u = core.unit_at(s, o.attacker)
			if u ~= nil then
				done[u.label] = true
			end
		end
	else
		log[#log + 1] = "[AI] 同时攻击失败: " .. err
	end
	return done
end

-- 宏行动执行 ----------------------------------------------------------------

local function apply_plan_action(s, label, action): (string?, string?)
	local pos = find_unit_pos(s, label)
	if pos == nil then
		return nil, "单位不存在"
	end
	if action.t == "Hold" then
		return nil, nil
	elseif action.t == "Deploy" then
		local _, err = combat.deploy(s, pos)
		if err ~= nil then
			return nil, err
		end
		local u = core.unit_at(s, pos)
		local name = if u ~= nil then core.name_with_label(u) else ""
		return "[AI] " .. name .. " 完成架设", nil
	elseif action.t == "Fire" then
		local out, err = combat.attack(s, pos, action.hex)
		if err ~= nil then
			return nil, err
		end
		return "[AI] " .. out.message, nil
	elseif action.t == "Move" then
		local u = core.unit_at(s, pos)
		if u == nil then
			return nil, "单位不存在"
		end
		local path = U.plan_move(s, u, pos, action.hex, true)
		if #path <= 1 then
			return nil, "无路径"
		end
		local np, err = movement.move_unit(s, pos, path, catalog.is_air(U.kind(u)))
		if err ~= nil then
			return nil, err
		end
		return string.format("[AI] %s → %s", core.name_with_label(u), U.label(np)), nil
	elseif action.t == "Unload" then
		local u = core.unit_at(s, pos)
		if u == nil then
			return nil, "单位不存在"
		end
		if catalog.is_air(U.kind(u)) then
			local _, err = movement.heli_unload(s, pos)
			if err ~= nil then
				return nil, err
			end
		elseif action.dest ~= nil then
			local _, err = movement.disembark(s, pos, action.label, action.dest)
			if err ~= nil then
				return nil, err
			end
		else
			return nil, "无落点"
		end
		return "[AI] " .. core.name_with_label(u) .. " 放下搭载步兵", nil
	elseif action.t == "Board" then
		local u = core.unit_at(s, pos)
		if u == nil then
			return nil, "单位不存在"
		end
		if catalog.is_air(U.kind(u)) then
			local _, err = movement.heli_board(s, pos)
			if err ~= nil then
				return nil, err
			end
		else
			local _, err = movement.board(s, pos, action.target)
			if err ~= nil then
				return nil, err
			end
		end
		return "[AI] " .. core.name_with_label(u) .. " 搭载步兵", nil
	end
	return nil, nil
end

-- 束搜索（确定性预算） ------------------------------------------------------

local function next_unit(s, order, done): string?
	for _, lb in order do
		if not done[lb] then
			local h = find_unit_pos(s, lb)
			if h ~= nil then
				local u = core.unit_at(s, h)
				if u ~= nil and u.actions_left > 0 then
					return lb
				end
			end
		end
	end
	return nil
end

local function search_world(base, s): any
	local w = {
		team = base.team,
		visible_enemy_hexes = base.visible_enemy_hexes,
		visible_enemies = {},
		terrain = base.terrain,
		ghosts = base.ghosts,
		belief = base.belief,
	}
	world.refresh_enemies(w, s)
	return w
end

local function beam_params(d: string): any
	if d == "Regular" then
		return { k = 2, b = 4, ms = 25 }
	elseif d == "Veteran" then
		return { k = 4, b = 8, ms = 80 }
	elseif d == "Elite" then
		return { k = 8, b = 12, ms = 150 }
	end
	return nil
end

local function now_ms(): number
	return os.clock() * 1000.0
end

local function beam_search(s, team, base, order, objective, k, b, budget_ms): any?
	local start = now_ms()
	local root = U.clone_state(s)
	U.strip_transient(root)
	local beam = { { state = root, plan = {}, score = -math.huge, done = {} } }
	local max_steps = math.max(#order * 4, 8)
	for _ = 1, max_steps do
		if now_ms() - start > budget_ms then
			return nil -- 超时 → 放弃，回退贪心（与旧版墙钟预算一致）
		end
		local all_done = true
		for _, n in beam do
			if next_unit(n.state, order, n.done) ~= nil then
				all_done = false
				break
			end
		end
		if all_done then
			break
		end
		local nxt = {}
		for _, node in beam do
			local label = next_unit(node.state, order, node.done)
			if label == nil then
				local st = U.clone_state(node.state)
				U.strip_transient(st)
				nxt[#nxt + 1] = { state = st, plan = node.plan, score = node.score, done = node.done }
				continue
			end
			local w = search_world(base, node.state)
			local op = operational.build(node.state, w, team)
			local pre = U.clone_state(node.state)
			local h = find_unit_pos(pre, label)
			if h ~= nil then
				auto_switch_weapons(pre, h, w)
			end
			U.strip_transient(pre)
			local hp = find_unit_pos(pre, label)
			local u = if hp ~= nil then core.unit_at(pre, hp) else nil
			if u == nil then
				continue
			end
			u = U.deep_copy(u)
			for _, ranked in rank_actions(pre, team, w, op, u, b, {}) do
				local action = ranked.a
				local child = U.clone_state(pre)
				local _, err = apply_plan_action(child, label, action)
				if err == nil then
					U.strip_transient(child)
					local board = eval.score_state(child, team, objective)
					local p = {}
					for _, x in node.plan do
						p[#p + 1] = x
					end
					p[#p + 1] = { label, action }
					local done = {}
					for kk, vv in node.done do
						done[kk] = vv
					end
					local ch = find_unit_pos(child, label)
					local cu = if ch ~= nil then core.unit_at(child, ch) else nil
					local child_left = if cu ~= nil then cu.actions_left else 0
					if action.t == "Hold" or child_left <= 0 then
						done[label] = true
					end
					nxt[#nxt + 1] = { state = child, plan = p, score = board + 0.25 * ranked.s, done = done }
				end
			end
		end
		if #nxt == 0 then
			break
		end
		U.stable_sort(nxt, function(a, c)
			return a.score > c.score
		end)
		local trimmed = {}
		for i = 1, math.min(math.max(k, 1), #nxt) do
			trimmed[i] = nxt[i]
		end
		beam = trimmed
	end
	-- max_by 末位胜出
	local best, best_score = nil, -math.huge
	for _, n in beam do
		if n.score >= best_score then
			best_score = n.score
			best = n
		end
	end
	return if best ~= nil then best.plan else nil
end

local function execute_plan(s, team, p, log)
	local w = world.build(s, team)
	for _, step in p do
		local label, action = step[1], step[2]
		if turn.game_over(s) then
			break
		end
		local pos = find_unit_pos(s, label)
		if pos ~= nil then
			local u = core.unit_at(s, pos)
			if u ~= nil and u.actions_left > 0 then
				auto_switch_weapons(s, pos, w)
				local msg, err = apply_plan_action(s, label, action)
				if err == nil and msg ~= nil then
					log[#log + 1] = msg
				end
			end
		end
	end
end

-- determinized --------------------------------------------------------------

local function determinize(s, team, b, visible, rng)
	local hidden = {}
	for _, e in core.units_of(s, core.opponent(team)) do
		if not visible[e.pos] then
			hidden[#hidden + 1] = { e.pos, U.deep_copy(e) }
		end
	end
	for _, pair in hidden do
		local old, u = pair[1], pair[2]
		local new = nil
		for _ = 1, 24 do
			local h = belief.sample(b, rng)
			if h == nil then
				break
			end
			if h ~= old and U.contains(s, h) and not U.set(s.map.obstacles)[h]
				and core.unit_at(s, h) == nil
				and (catalog.is_air(U.kind(u)) or not U.set(s.map.water)[h])
				and (catalog.is_foot(U.kind(u)) or not U.set(s.map.buildings)[h]) then
				new = h
				break
			end
		end
		if new ~= nil then
			if s.units[old] ~= nil then
				s.units[old] = nil
			else
				s.air_units[old] = nil
			end
			u.pos = new
			if catalog.is_air(U.kind(u)) then
				s.air_units[new] = u
			else
				s.units[new] = u
			end
		end
	end
end

local function try_determinized(s, team, base, order, objective): any?
	local samples, k, b, total_ms
	local d = s.ai_difficulty or "Regular"
	if d == "Veteran" then
		samples, k, b, total_ms = 2, 3, 6, 150
	elseif d == "Elite" then
		samples, k, b, total_ms = 3, 4, 8, 250
	else
		return nil
	end
	if belief.is_empty(base.belief) then
		return nil
	end
	local start = now_ms()
	local rng = U.deep_copy(s.rng)
	local sample_states, plans = {}, {}
	for _ = 1, samples do
		if now_ms() - start > total_ms then
			break
		end
		local st = U.clone_state(s)
		U.strip_transient(st)
		determinize(st, team, base.belief, base.visible_enemy_hexes, rng)
		local w = search_world(base, st)
		for _, e in core.units_of(st, core.opponent(team)) do
			w.visible_enemy_hexes[e.pos] = true
		end
		world.refresh_enemies(w, st)
		local p = beam_search(st, team, w, order, objective, k, b, 50)
		if p ~= nil then
			sample_states[#sample_states + 1] = st
			plans[#plans + 1] = p
		end
	end
	if #plans == 0 then
		return nil
	end
	local best_avg, best_plan = nil, nil
	for _, p in plans do
		local total, n = 0.0, 0
		for _, st in sample_states do
			local c = U.clone_state(st)
			local sink = {}
			execute_plan(c, team, p, sink)
			U.strip_transient(c)
			total += eval.score_state(c, team, objective)
			n += 1
		end
		if n > 0 then
			local avg = total / n
			if best_avg == nil or avg > best_avg then
				best_avg = avg
				best_plan = p
			end
		end
	end
	return best_plan
end

-- run_turn_mode -------------------------------------------------------------

function plan.run_turn_mode(s: any, team: string, log: { string }, search: boolean, overkill: boolean)
	if s.test_mode and team == "Ai" then
		return
	end
	vision.prune_fog_fire_marks(s)
	local supply_log = supply.auto_resupply(s, team)
	for _, l in supply_log do
		log[#log + 1] = l
	end
	if s.sustain then
		s.sustain_deploying = true
		strategic.reinforce_turn(s, team, log)
		s.sustain_deploying = false
	end
	if s.sustain then
		local opp = core.opponent(team)
		for _, h in maps.sorted_hex_keys(s.keypoints or {}) do
			local kp = s.keypoints[h]
			if kp.owner == opp and kp.center then
				s.hq_seen[team] = h
				break
			end
		end
	end
	local volleyed = try_volley(s, team, log)
	if turn.game_over(s) then
		return
	end
	local w = world.build(s, team)
	local op0 = operational.build(s, w, team)
	local has_objective = false
	for _, kp in s.keypoints or {} do
		if not kp.center then
			has_objective = true
			break
		end
	end
	if has_objective then
		log[#log + 1] = string.format("[AI] 🎯 任务：%s（待夺取据点 %d · 己方据点 %d）",
			operational.mission_name(op0.mission), #op0.targets, #op0.held)
	end
	-- 行动顺序
	local order = {}
	for _, u in core.units_of(s, team) do
		local role = operational.role_of(op0, u.label)
		local prio = if is_transport(U.kind(u)) then 3 else operational.role_priority(role)
		order[#order + 1] = { prio = prio, val = U.value(U.kind(u)), label = u.label, pos = u.pos }
	end
	U.stable_sort(order, function(a, b)
		if a.prio ~= b.prio then
			return a.prio > b.prio
		end
		if a.val ~= b.val then
			return a.val > b.val
		end
		local aq, ar = U.parse(a.pos)
		local bq, br = U.parse(b.pos)
		if aq ~= bq then
			return aq < bq
		end
		return ar < br
	end)
	local beam_order = {}
	for _, o in order do
		if not volleyed[o.label] then
			beam_order[#beam_order + 1] = o.label
		end
	end
	if search then
		local p = try_determinized(s, team, w, beam_order, op0.objective)
		if p == nil then
			local bp = beam_params(s.ai_difficulty or "Regular")
			if bp ~= nil then
				p = beam_search(s, team, w, beam_order, op0.objective, bp.k, bp.b, bp.ms)
			end
		end
		if p ~= nil then
			execute_plan(s, team, p, log)
			return
		end
	end
	-- 贪心
	local committed = {}
	local full_refresh = false
	for _, o in order do
		local label0, start = o.label, o.pos
		local pos = start
		if not volleyed[label0] then
			if full_refresh then
				w = world.build(s, team)
			else
				world.refresh_enemies(w, s)
			end
			local op = operational.build(s, w, team)
			full_refresh = operational.role_of(op, label0) == "Recon"
			local guard = 0
			while true do
				guard += 1
				if guard > 16 then
					break
				end
				local u0 = core.unit_at(s, pos)
				if u0 == nil or u0.actions_left <= 0 then
					break
				end
				world.refresh_enemies(w, s)
				local switched, serr = auto_switch_weapons(s, pos, w)
				if serr == nil and switched == true then
					continue
				end
				local u = core.unit_at(s, pos)
				if u == nil then
					break
				end
				u = U.deep_copy(u)
				local chosen = choose_action(s, team, w, op, u, committed)
				if chosen == nil then
					local np = approach(s, op, u, log)
					if np ~= nil then
						pos = np
						continue
					end
					break
				elseif chosen.t == "Hold" then
					break
				elseif chosen.t == "Deploy" then
					local _, err = combat.deploy(s, pos)
					if err == nil then
						log[#log + 1] = "[AI] " .. core.name_with_label(u) .. " 完成架设"
					else
						break
					end
					continue
				elseif chosen.t == "Unload" then
					local ok
					if catalog.is_air(U.kind(u)) then
						local _, err = movement.heli_unload(s, pos)
						ok = err == nil
					elseif chosen.dest ~= nil then
						local _, err = movement.disembark(s, pos, chosen.label, chosen.dest)
						ok = err == nil
					else
						ok = false
					end
					if ok then
						log[#log + 1] = "[AI] " .. core.name_with_label(u) .. " 放下搭载步兵"
					else
						break
					end
				elseif chosen.t == "Board" then
					local ok
					if catalog.is_air(U.kind(u)) then
						local _, err = movement.heli_board(s, pos)
						ok = err == nil
					else
						local _, err = movement.board(s, pos, chosen.target)
						ok = err == nil
					end
					if ok then
						log[#log + 1] = "[AI] " .. core.name_with_label(u) .. " 搭载步兵"
					else
						break
					end
				elseif chosen.t == "Fire" then
					if overkill then
						local target = core.unit_at(s, chosen.hex)
						if target ~= nil then
							local e = eval.expected_direct(s, u, target)
							local dmg = math.max(e.e_hp, e.p_kill * math.max(target.hp, 1))
							committed[chosen.hex] = (committed[chosen.hex] or 0.0) + dmg
						end
					end
					local out, err = combat.attack(s, pos, chosen.hex)
					if err == nil then
						local killed = out.killed
						log[#log + 1] = "[AI] " .. out.message
						if killed and turn.game_over(s) then
							return
						end
					else
						log[#log + 1] = "[AI] " .. err
						break
					end
				elseif chosen.t == "Move" then
					local path = U.plan_move(s, u, pos, chosen.hex, true)
					if #path <= 1 then
						break
					end
					local np, err = movement.move_unit(s, pos, path, catalog.is_air(U.kind(u)))
					if err == nil then
						log[#log + 1] = string.format("[AI] %s → %s", core.name_with_label(u), U.label(np))
						pos = np
					else
						log[#log + 1] = "[AI] 移动失败: " .. err
						break
					end
				end
				local left_u = core.unit_at(s, pos)
				local left = if left_u ~= nil then left_u.actions_left else 0
				if left <= 0 then
					break
				end
			end
		end
	end
end

function plan.run_turn(s, team, log)
	plan.run_turn_mode(s, team, log, true, false)
end

return plan
