-- 战略层：逐字移植 ai/src/v2/strategic.rs（反制组成优化）。
local catalog = require("content.catalog")
local core = require("rules.core")
local supply = require("rules.supply")
local deployment = require("rules.deployment")
local turn = require("rules.turn")
local vision = require("rules.vision")
local U = require("ai.v2.util")
local operational = require("ai.v2.operational")
local maps = require("content.maps")

local strategic = {}

local deployment_formations
local ROLES = { "AntiArmor", "AntiAir", "AntiInfantry", "Recon", "FireSupport", "Transport", "Line" }

local function add_kind(c: any, k: any, w: number)
	local armor = catalog.armor_for(k, "Us")
	if catalog.is_air(k) then
		c.air += w
	elseif armor >= 3 then
		c.armor_heavy += w
	elseif catalog.is_vehicle(k) and armor >= 2 then
		c.armor_light += w
	elseif catalog.is_foot(k) then
		c.infantry += w
	end
	if U.is_area_attacker(k) then
		c.indirect += w
	end
	local b = U.behavior_k(k)
	if b == "Scout" or b == "Drone" then
		c.recon += w
	end
end

function strategic.estimate_enemy(s: any, team: string): any
	local c = { armor_heavy = 0.0, armor_light = 0.0, air = 0.0, infantry = 0.0, indirect = 0.0, recon = 0.0 }
	local vis = U.set(vision.vision(s, team).enemy_units)
	for _, e in core.units_of(s, core.opponent(team)) do
		if vis[e.pos] then
			add_kind(c, U.kind(e), 1.0)
		end
	end
	local g = (s.ghosts or {})[team]
	if g ~= nil then
		for _, h in maps.sorted_hex_keys(g) do
			if not vis[h] then
				local rec = g[h]
				add_kind(c, catalog.parse_kind(rec[1]), 1.0 / (1.0 + rec[2]))
			end
		end
	end
	return c
end

local function role_weights(k: any): { any }
	return catalog.rules(k).ai_roles or { { "Line", 1.0 } }
end

local function kind_cap(k: any): number
	local b = U.behavior_k(k)
	if b == "Tank" or b == "HeavyTank" or b == "AttackHeli" or b == "Howitzer" or b == "CavalryIfv" then
		return 4
	elseif b == "Supply" then
		return 1
	end
	return 5
end

local function own_kinds(s: any, team: string): { any }
	local v = {}
	for _, u in core.units_of(s, team) do
		v[#v + 1] = U.kind(u)
		for _, p in u.passengers do
			v[#v + 1] = U.kind(p)
		end
	end
	return v
end

local function kkey(k: any): string
	return host.json_encode(catalog.kind_json(k))
end

local function current_supply(s: any, team: string): { [string]: number }
	local sup = {}
	for _, k in own_kinds(s, team) do
		for _, rw in role_weights(k) do
			sup[rw[1]] = (sup[rw[1]] or 0.0) + rw[2]
		end
	end
	return sup
end

local TRANSPORT_BEHAVIOR = { Truck = true, TransportHeli = true, HeavyTransportHeli = true }

local function desired_roles(s: any, team: string, e: any): { [string]: number }
	local own = own_kinds(s, team)
	local howitzers, trucks, infantry, transports = 0, 0, 0, 0
	for _, k in own do
		local b = U.behavior_k(k)
		if b == "Howitzer" then
			howitzers += 1
		end
		if b == "Truck" then
			trucks += 1
		end
		if catalog.is_infantry(k) then
			infantry += 1
		end
		if TRANSPORT_BEHAVIOR[b] then
			transports += 1
		end
	end
	local need_truck = if howitzers > trucks then 2.0 else 0.0
	local n = #own
	local enemy_total = e.armor_heavy + e.armor_light + e.air + e.infantry + e.indirect
	local ferry_desired = 0.0
	if enemy_total > 0.0 then
		if infantry >= 5 then
			ferry_desired = 2.0
		elseif infantry >= 2 then
			ferry_desired = 1.0
		end
	end
	local transport_need = math.max(need_truck, math.max(ferry_desired - transports, 0.0))
	local d = {
		AntiArmor = 1.8 + 0.7 * e.armor_heavy + 0.35 * e.armor_light,
		AntiAir = 0.6 + 0.9 * e.air,
		AntiInfantry = 2.4 + 0.4 * e.infantry + 0.5 * e.indirect,
		Recon = 1.5 + 0.3 * e.recon,
		FireSupport = 0.5 + 0.5 * (e.infantry + e.indirect),
		Transport = transport_need,
		Line = 1.2 + 0.45 * n,
	}
	if e.air >= 1.0 then
		d.AntiAir += 0.5 * e.air
	end
	local mission = operational.mission_of(s, team)
	if mission == "Defend" then
		d.AntiAir += 0.6
		d.AntiArmor += 0.4
		d.AntiInfantry += 0.4
		d.FireSupport += 0.4
		d.Transport = math.min(transport_need, 1.0)
	elseif mission == "Hold" then
		d.AntiArmor += 0.4
		d.Line += 0.3
		d.AntiAir += 0.2
	elseif mission == "Attack" then
		d.AntiArmor += 0.3
		d.Line += 0.3
	end
	return d
end

local function compute_needs(s: any, team: string, e: any): { [string]: number }
	local desired = desired_roles(s, team, e)
	local sup = current_supply(s, team)
	local needs = {}
	for _, r in ROLES do
		needs[r] = math.max((desired[r] or 0.0) - (sup[r] or 0.0), 0.0)
	end
	return needs
end

local function kind_role_value(k: any, needs: { [string]: number }): number
	local v = 0.0
	for _, rw in role_weights(k) do
		v += rw[2] * math.max(needs[rw[1]] or 0.0, 0.0)
	end
	return v
end

function strategic.rank_formations(s: any, team: string, choices: { number })
	local faction = core.faction_for(s, team)
	local needs = compute_needs(s, team, strategic.estimate_enemy(s, team))
	local forms = deployment_formations(s, team)
	local function score(index: number): number
		local p = forms[index + 1]
		local value = 0.0
		for _, g in p.groups do
			local gv = kind_role_value(catalog.parse_kind(g.kind), needs) + 0.6
			for _, ck in g.cargo or {} do
				gv += kind_role_value(catalog.parse_kind(ck), needs) + 0.6
			end
			value += gv * g.count
		end
		return value / U.platoon_cost(p, faction)
	end
	U.stable_sort(choices, function(a, b)
		return score(a) > score(b)
	end)
end

function deployment_formations(s: any, team: string): { any }
	local f = core.faction_for(s, team)
	return (s.platoons or {})[if f == "Ru" then "ru" else "us"] or {}
end
strategic.formations = deployment_formations

function strategic.plan_recruits(s: any, team: string, max_buy: number): { any }
	local faction = core.faction_for(s, team)
	local e = strategic.estimate_enemy(s, team)
	local needs = compute_needs(s, team, e)
	local counts = {}
	for _, k in own_kinds(s, team) do
		local key = kkey(k)
		counts[key] = (counts[key] or 0) + 1
	end
	local points = (s.recruit_points or {})[team] or 0
	local out = {}
	local recruitable = catalog.recruits()
	for _ = 1, math.max(max_buy, 1) do
		local best_eff, best_k = nil, nil
		for _, id in recruitable do
			local k = catalog.kind(id)
			local key = kkey(k)
			local cnt = counts[key] or 0
			if cnt >= kind_cap(k) then
				continue
			end
			local cost = deployment.recruit_cost_for(k, faction)
			if cost > points then
				continue
			end
			local b = U.behavior_k(k)
			if TRANSPORT_BEHAVIOR[b] and (needs.Transport or 0.0) <= 0.0 then
				continue
			end
			local value = kind_role_value(k, needs)
			local dup = 1.0 / (1.0 + 0.35 * cnt)
			local guard_bonus = if b == "AaInfantry" and cnt < 2 then 3.0 else 0.0
			local eff = (value * dup + 0.6 + guard_bonus) / cost
			if best_eff == nil or eff > best_eff then
				best_eff = eff
				best_k = k
			end
		end
		if best_k == nil then
			break
		end
		points -= deployment.recruit_cost_for(best_k, faction)
		local key = kkey(best_k)
		counts[key] = (counts[key] or 0) + 1
		for _, rw in role_weights(best_k) do
			if needs[rw[1]] ~= nil then
				needs[rw[1]] = math.max(needs[rw[1]] - rw[2], 0.0)
			end
		end
		out[#out + 1] = best_k
	end
	return out
end

local function free_spot(s: any, kind: any, candidates: { string }): string?
	local ok = {}
	local obs, water, bld = U.set(s.map.obstacles), U.set(s.map.water), U.set(s.map.buildings)
	for _, h in candidates do
		if catalog.is_air(kind) then
			if s.air_units[h] ~= nil then
				continue
			end
		else
			if core.unit_at(s, h) ~= nil then
				continue
			end
			if obs[h] or water[h] then
				continue
			end
			if bld[h] and not catalog.is_foot(kind) then
				continue
			end
		end
		ok[#ok + 1] = h
	end
	if #ok == 0 then
		return nil
	end
	local idx = ops.rng.range_usize(s.rng, 0, #ok)
	return ok[idx + 1]
end

local function hq_area(s: any, team: string): { string }
	local hq = supply.hq_pos(s, team)
	if hq == nil then
		return {}
	end
	local hc, hr = U.offset(hq)
	local v = {}
	for dc = -2, 2 do
		for dr = -2, 2 do
			local h = U.from_offset(hc + dc, hr + dr)
			if U.dist(hq, h) <= 2 and U.contains(s, h) and not deployment.zone_occupied(s, team, h) then
				v[#v + 1] = h
			end
		end
	end
	return v
end

local function buy_platoons(s: any, team: string, log: { string })
	local faction = core.faction_for(s, team)
	local forms = deployment_formations(s, team)
	local limit = if s.deploying or s.turn <= s.recruit_zone_turn then 64 else 12
	for _ = 1, limit do
		local points = (s.recruit_points or {})[team] or 0
		local choices = {}
		for i, p in forms do
			if U.platoon_cost(p, faction) <= points then
				choices[#choices + 1] = i - 1
			end
		end
		ops.rng.shuffle(s.rng, choices)
		if #choices == 0 then
			break
		end
		strategic.rank_formations(s, team, choices)
		local placed = false
		for _, i in choices do
			local anchors = turn.formation_anchors(s, team, i)
			if #anchors == 0 then
				continue
			end
			local idx = ops.rng.range_usize(s.rng, 0, #anchors)
			local pos = anchors[idx + 1]
			local labels, err = deployment.buy_platoon(s, team, i, pos)
			if err == nil then
				log[#log + 1] = string.format("[AI] %s @%s（%d 点）",
					U.platoon_label(forms[i + 1], faction), U.label(pos), U.platoon_cost(forms[i + 1], faction))
				placed = true
				break
			end
		end
		if not placed then
			break
		end
	end
end

function strategic.reinforce_turn(s: any, team: string, log: { string })
	if not s.sustain then
		return
	end
	if s.platoon_recruitment then
		buy_platoons(s, team, log)
		return
	end
	local pts = (s.recruit_points or {})[team] or 0
	local broad = s.recruit_zone_turn > 0 and s.turn <= s.recruit_zone_turn
	local zone = if broad then deployment.deploy_cells(s, team) else hq_area(s, team)
	local max_buy = if broad then 64 else math.max(3, math.min(pts // 25, 12))
	local kinds = strategic.plan_recruits(s, team, max_buy)
	if #kinds == 0 then
		return
	end
	local names = {}
	for _, k in kinds do
		names[#names + 1] = core.name_for(k, "Us")
	end
	log[#log + 1] = "[AI] 🧠 反制招募：" .. table.concat(names, "、")
	for _, k in kinds do
		local pos = free_spot(s, k, zone)
		local name = core.name_for(k, "Us")
		if pos == nil then
			log[#log + 1] = "[AI] 部署区/大本营周围无空位，暂缓招募 " .. name
			continue
		end
		local label, err = deployment.reinforce_unit(s, team, k, pos)
		if err == nil then
			log[#log + 1] = string.format("[AI增援] %s %s → %s（反制）", label, name, U.label(pos))
		else
			log[#log + 1] = string.format("[AI] 增援 %s 失败: %s", name, err)
		end
	end
end

function strategic.deploy_initial(s: any, team: string): { string }
	local log = {}
	if s.platoon_recruitment then
		buy_platoons(s, team, log)
		return log
	end
	local kinds = strategic.plan_recruits(s, team, 14)
	local zone = deployment.deploy_cells(s, team)
	for _, k in kinds do
		local pos = free_spot(s, k, zone)
		if pos ~= nil then
			local name = core.name_for(k, "Us")
			local label, err = deployment.deploy_unit(s, team, k, pos)
			if err == nil then
				log[#log + 1] = string.format("[AI部署] %s %s → %s（反制）", label, name, U.label(pos))
			else
				log[#log + 1] = string.format("[AI] 部署 %s 失败: %s", name, err)
			end
		end
	end
	return log
end

return strategic
