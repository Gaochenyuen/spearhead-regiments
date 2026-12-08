-- 期望伤害/击杀/压制/主动防御模型：逐字移植 ai/src/v2/eval.rs。
local catalog = require("content.catalog")
local core = require("rules.core")
local weapons = require("rules.weapons")
local combat = require("rules.combat")
local U = require("ai.v2.util")

local eval = {}

function eval.kind_value(k: any): number
	return U.value(k)
end

function eval.expected_direct(s: any, attacker: any, target: any): any
	local target_h = target.pos
	local hit = combat.direct_hit_rate(s, attacker.pos, attacker, target, target_h, true, true)
	local p_hit = math.max(0.0, math.min(hit / 100.0, 1.0))
	local e = { p_hit = p_hit, p_kill = 0.0, e_hp = 0.0, p_suppress = 0.0, e_ad = 0.0 }
	local atk = weapons.eff_attack(attacker)
	local arm = weapons.armor(target)
	local hp = math.max(target.hp, 1)
	local keep = 1.0
	if atk == arm then
		keep = 1.0 - weapons.armor_deflect_chance_pct(attacker, U.dist(attacker.pos, target_h)) / 100.0
	end
	local tk = U.kind(target)
	-- 反工事火箭筒：楼内目标（非屋顶）强制击杀
	local xm = weapons.is_bunker_rocket_mode(attacker)
		and not catalog.is_air(tk)
		and U.set(s.map.buildings)[target_h]
		and not target.rooftop
	if xm then
		e.p_kill = p_hit
		e.e_hp = p_hit * hp
		return e
	end
	-- 压制
	if weapons.is_direct_suppressible(target)
		and weapons.is_suppressing_weapon(attacker)
		and (not (weapons.is_underbarrel_grenade_mode(attacker) or weapons.is_recoilless_rifle_mode(attacker))
			or catalog.is_foot(tk))
	then
		local rate = combat.suppression_rate(s, target, target_h, weapons.suppression_base(attacker))
		e.p_suppress = math.max(0.0, math.min(rate / 100.0, 1.0))
	end
	if atk < arm then
		return e
	end
	local surv = weapons.survivability(target) / 100.0
	local p2
	if not catalog.is_foot(tk) and atk > arm and surv > 0.0 then
		p2 = surv
	elseif weapons.is_heavy_mg_damage_mode(attacker) and catalog.is_foot(tk) then
		p2 = surv
	else
		p2 = 0.0
	end
	local dmg_given_hit = math.min(1.0 + p2, hp)
	local kill_given_hit
	if hp <= 1.0 then
		kill_given_hit = 1.0
	elseif hp <= 2.0 then
		kill_given_hit = p2
	else
		kill_given_hit = 0.0
	end
	if target.ad_uses > 0 and not weapons.is_tank_gun_mode(attacker) then
		e.p_kill = 0.0
		e.e_hp = 0.0
		e.e_ad = p_hit
		return e
	end
	e.p_kill = p_hit * kill_given_hit * keep
	e.e_hp = p_hit * dmg_given_hit * keep
	return e
end

function eval.area_hit_rate(attacker: any, center: string, cell: string): number
	local b = U.behavior(attacker)
	if b == "Howitzer" and attacker.missile_mode then
		return 1.0
	end
	if b == "Howitzer" then
		return if cell == center then 0.8 else 0.5
	elseif b == "MortarSquad" then
		return if cell == center then 0.6 else 0.4
	elseif b == "Mortar" then
		return if cell == center then 0.6 else 0.3
	end
	return 0.0
end

local function ghost_value(ghosts: { any }, cell: string): number?
	local best = nil
	for _, g in ghosts do
		if U.dist(g[1], cell) <= 1 and not catalog.is_air(g[2]) then
			local v = eval.kind_value(g[2])
			if best == nil or v > best then
				best = v
			end
		end
	end
	return best
end

function eval.blast_score(s: any, team: string, attacker: any, center: string, visible: any, ghosts: { any }, b: any): number
	local cells = { center }
	for _, n in U.neighbors(center) do
		if U.contains(s, n) then
			cells[#cells + 1] = n
		end
	end
	local score = 0.0
	local ak = U.kind(attacker)
	local aatk = weapons.eff_attack(attacker)
	for _, cell in cells do
		local rate = eval.area_hit_rate(attacker, center, cell)
		local occ = core.unit_at(s, cell)
		if occ ~= nil then
			local ok = U.kind(occ)
			if not catalog.is_air(ok) then
				local tv = eval.kind_value(ok)
				local oarmor = weapons.armor(occ)
				local can_dmg = aatk >= oarmor
				if occ.team == team then
					score -= rate * tv * 0.8
				elseif visible[cell] then
					if can_dmg then
						local deflect = if aatk == oarmor then 0.5 else 1.0
						local hpv = tv / U.max_hp(occ)
						score += rate * hpv * 1.2 * deflect
						if occ.hp == 1 then
							score += rate * (tv + 6.0) * 0.15 * deflect
						end
					end
					if U.artillery_suppresses(ak, ok) then
						score += tv * 0.25
					end
				else
					local gv = ghost_value(ghosts, cell)
					if gv ~= nil then
						score += rate * gv * 0.25
					end
				end
			end
		else
			local gv = ghost_value(ghosts, cell)
			if gv ~= nil then
				score += rate * gv * 0.25
			end
		end
		if not visible[cell] then
			local bp = b.ground_p[cell] or 0.0
			if bp > 0.0 then
				score += rate * bp * 20.0
			end
		end
	end
	return score
end

-- 权重 ----------------------------------------------------------------------

local DEFAULT = {
	kill = 1.0, dmg = 0.7, suppress = 0.5, ad = 0.5, expose = 1.0,
	cover = 1.0, objective = 1.5, ammo = 0.4, focus = 2.5, info = 0.8,
}

function eval.weights_for(d: string): any
	if d == "Recruit" then
		return { kill = 0.6, dmg = 0.5, suppress = 0.3, ad = 0.3, expose = 0.5,
			cover = 0.6, objective = 1.0, ammo = 0.9, focus = 0.8, info = 0.3 }
	elseif d == "Veteran" then
		return { kill = 1.3, dmg = 0.8, suppress = 0.6, ad = 0.7, expose = 1.2,
			cover = 1.2, objective = 1.8, ammo = 0.3, focus = 3.5, info = 1.0 }
	elseif d == "Elite" then
		return { kill = 1.6, dmg = 0.9, suppress = 0.7, ad = 0.9, expose = 1.4,
			cover = 1.35, objective = 2.0, ammo = 0.2, focus = 4.5, info = 1.2 }
	end
	return DEFAULT
end

function eval.unit_strength(u: any): number
	local frac = math.max(u.hp, 0) / math.max(U.max_hp(u), 1)
	return eval.kind_value(U.kind(u)) * (0.5 + 0.5 * frac)
end

function eval.score_state(s: any, team: string, objective: string?): number
	local opp = core.opponent(team)
	local sc = 0.0
	for _, u in core.units_of(s, team) do
		sc += eval.unit_strength(u)
		for _, p in u.passengers do
			sc += eval.unit_strength(p)
		end
	end
	for _, u in core.units_of(s, opp) do
		sc -= 0.95 * eval.unit_strength(u)
		for _, p in u.passengers do
			sc -= 0.95 * eval.unit_strength(p)
		end
	end
	local own_ground = {}
	for _, u in core.units_of(s, team) do
		if not catalog.is_air(U.kind(u)) then
			own_ground[#own_ground + 1] = u.pos
		end
	end
	for _, h in require("content.maps").sorted_hex_keys(s.keypoints or {}) do
		local kp = s.keypoints[h]
		if not kp.center then
			if kp.controller == team then
				sc += 4.0
				local guarded = false
				for _, p in own_ground do
					if U.dist(p, h) <= 2 then
						guarded = true
						break
					end
				end
				sc += if guarded then 2.2 else -2.2
			else
				sc -= 4.0
				if #own_ground > 0 then
					local d = math.huge
					for _, p in own_ground do
						d = math.min(d, U.dist(p, h))
					end
					sc -= 0.3 * math.min(d, 20.0)
				end
			end
		end
	end
	if objective ~= nil then
		local d, n = 0.0, 0.0
		for _, u in core.units_of(s, team) do
			if not catalog.is_air(U.kind(u)) then
				d += U.dist(u.pos, objective)
				n += 1.0
			end
		end
		if n > 0.0 then
			sc -= 0.6 * (d / n)
		end
	end
	local foes = core.units_of(s, opp)
	for _, u in core.units_of(s, team) do
		for _, e in foes do
			if U.can_attack(U.kind(e)) and U.dist(u.pos, e.pos) <= U.movement(e) + U.eff_range(s, e) then
				sc -= 0.15
			end
		end
	end
	return sc
end

function eval.attack_utility(e: any, target: any, w: any): number
	local tv = eval.kind_value(U.kind(target))
	local hpv = tv / U.max_hp(target)
	return w.kill * e.p_kill * (tv + 6.0)
		+ w.dmg * e.e_hp * hpv
		+ w.suppress * e.p_suppress * (tv * 0.5)
		+ w.ad * e.e_ad * (tv * 0.3)
		- w.ammo
end

return eval
