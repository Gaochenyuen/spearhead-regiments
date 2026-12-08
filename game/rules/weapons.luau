-- 武器/模式层：逐字对应旧 content/src/unit.rs 的 Unit 武器方法。
-- 所有函数接收单位表 u（含 kind/faction/missile_mode/aa_mode/...）。
local catalog = require("content.catalog")
local core = require("rules.core")

local W = {}

local function kind(u)
	return core.kind_of(u)
end

local function rules(u)
	return catalog.rules(kind(u), u.faction)
end

local function stats(u)
	return catalog.stats(kind(u), u.faction)
end

-- 当前激活武器（weapon()）：步兵班按 loadout profile.effects，其余按 rules 三槽。
function W.weapon(u)
	local l = catalog.squad_loadout(kind(u))
	if l ~= nil then
		if u.aa_mode then
			return catalog.weapon_defaults(catalog.profile("n", l.n).effects)
		end
		if u.missile_mode then
			return catalog.weapon_defaults(catalog.profile("m", l.m).effects)
		end
	end
	local r = rules(u)
	if u.aa_mode then
		return r.tertiary or r.primary
	elseif u.missile_mode then
		return r.secondary or r.primary
	end
	return r.primary
end

function W.range(u)
	return catalog.range_for(kind(u), u.faction)
end
function W.armor(u)
	return catalog.armor_for(kind(u), u.faction)
end
function W.attack(u)
	return catalog.attack_for(kind(u), u.faction)
end
function W.hit_rate(u)
	return catalog.hit_rate_for(kind(u), u.faction)
end
function W.survivability(u)
	return stats(u).survivability
end
function W.evasion_pct(u)
	return catalog.stats(kind(u), "Us").evasion_pct
end
function W.action_count(u)
	return catalog.action_count(kind(u))
end

function W.night_scale(v)
	return math.floor((v * 3 + 4) / 5)
end
function W.night_immune(u)
	return rules(u).night_vision
end

-- 模式判定 ------------------------------------------------------------------
function W.is_underbarrel_grenade_mode(u) return W.weapon(u).grenade end
function W.is_gpmg_mode(u) return W.weapon(u).machine_gun end
function W.is_bunker_rocket_mode(u) return W.weapon(u).bunker end
function W.is_extended_rocket_mode(u) return W.weapon(u).extended_rocket end
function W.is_recoilless_rifle_mode(u) return W.weapon(u).recoilless end
function W.is_direct_fire_vehicle_gun(u) return W.weapon(u).direct_vehicle_gun end
function W.is_tank_gun_mode(u) return W.weapon(u).tank_gun end
function W.is_stinger_mode(u) return W.weapon(u).air_only end

function W.eff_attack(u)
	local l = catalog.squad_loadout(kind(u))
	if l ~= nil then
		if u.aa_mode then return catalog.profile("n", l.n).attack end
		if u.missile_mode then return catalog.profile("m", l.m).attack end
	end
	local w = W.weapon(u).attack
	if w ~= nil then return w end
	return W.attack(u)
end

function W.eff_hit_rate(u)
	local l = catalog.squad_loadout(kind(u))
	if l ~= nil then
		if u.aa_mode then return catalog.profile("n", l.n).hit_rate end
		if u.missile_mode then return catalog.profile("m", l.m).hit_rate end
	end
	local w = W.weapon(u).hit_rate
	if w ~= nil then return w end
	return W.hit_rate(u)
end

function W.is_heavy_mg_mode(u)
	return W.weapon(u).heavy_mg
		or W.is_gpmg_mode(u)
		or (W.is_direct_fire_vehicle_gun(u) and W.eff_attack(u) == 1)
end
function W.is_heavy_mg_damage_mode(u)
	return W.is_heavy_mg_mode(u) and not W.weapon(u).no_heavy_damage
end
function W.is_autocannon_mode(u)
	return not W.weapon(u).heavy_mg and W.is_direct_fire_vehicle_gun(u) and W.eff_attack(u) == 2
end
function W.is_tank_or_autocannon_mode(u)
	return W.is_tank_gun_mode(u) or (W.weapon(u).efficient_autocannon and W.is_autocannon_mode(u))
end

function W.eff_range_at(u, night)
	local base
	local l = catalog.squad_loadout(kind(u))
	if l ~= nil then
		if u.aa_mode then base = catalog.profile("n", l.n).range
		elseif u.missile_mode then base = catalog.profile("m", l.m).range end
	end
	if base == nil then base = W.weapon(u).range end
	if base == nil then base = W.range(u) end
	if night and not W.night_immune(u) then
		return W.night_scale(base)
	end
	return base
end
function W.eff_range(u) return W.eff_range_at(u, false) end

function W.efficient_range(u)
	if W.is_tank_or_autocannon_mode(u) then
		return math.floor(W.range(u) * (W.weapon(u).efficient_range_pct or 0) / 100)
	end
	return 0
end
function W.beyond_efficient_range(u, distance)
	return W.is_tank_or_autocannon_mode(u) and distance > W.efficient_range(u)
end
function W.beyond_efficient_range_ricochet_pct(u)
	if W.is_tank_or_autocannon_mode(u) then
		return W.weapon(u).long_range_deflect_pct or 100
	end
	return 100
end
function W.armor_deflect_chance_pct(u, distance)
	local base = 50
	if W.beyond_efficient_range(u, distance) then
		return math.floor(base * W.beyond_efficient_range_ricochet_pct(u) / 100)
	end
	return base
end

function W.suppression_base(u)
	local pct = W.weapon(u).suppression
	if pct ~= nil then return pct end
	if W.is_heavy_mg_mode(u) then return 90 end
	return 100
end

function W.is_suppressing_weapon(u)
	return W.weapon(u).suppression ~= nil
		or W.is_heavy_mg_mode(u)
		or W.is_autocannon_mode(u)
		or W.is_underbarrel_grenade_mode(u)
		or W.is_recoilless_rifle_mode(u)
end

function W.direct_double_damage_chance(u, target_kind)
	if not catalog.is_foot(target_kind) then return 0 end
	local pct = W.weapon(u).fixed_double_chance
	if pct ~= nil then return pct end
	if W.is_heavy_mg_damage_mode(u) then
		return catalog.stats(target_kind, "Us").survivability
	end
	return 0
end

-- 类别/能力 ------------------------------------------------------------------
function W.can_deploy(u)
	local r = rules(u)
	if r.primary.needs_setup then return true end
	for _, w in { r.secondary, r.tertiary } do
		if w ~= nil and w.needs_setup then return true end
	end
	return false
end
function W.is_area_attacker_kind(k)
	return catalog.rules(k).primary.area_hit ~= nil
end
function W.is_area_attacker(u)
	return rules(u).primary.area_hit ~= nil
end
function W.area_suppression_chance(u)
	return rules(u).area_suppression
end
function W.requires_deploy_to_fire(u)
	return W.weapon(u).needs_setup
end
function W.is_dual_weapon(u)
	return rules(u).secondary ~= nil
end
function W.has_tertiary(u)
	return rules(u).tertiary ~= nil
end
function W.is_aa(u)
	return rules(u).interception ~= nil
end
function W.is_aa_weapon(u)
	return W.is_aa(u)
end
function W.can_hit_air(u)
	return catalog.def(kind(u).id).targets.air
end
function W.can_hit_ground(u)
	return catalog.def(kind(u).id).targets.ground
end
function W.is_direct_suppressible(u)
	return catalog.is_foot(kind(u)) or rules(u).light_vehicle
end
function W.can_damage(u, target)
	return W.eff_attack(u) >= W.armor(target)
end
function W.can_target_unit(u, target_kind)
	if W.weapon(u).air_only then return catalog.is_air(target_kind) end
	if W.weapon(u).vehicles_only then return catalog.is_vehicle(target_kind) end
	return (W.is_gpmg_mode(u) and catalog.is_air(target_kind))
		or catalog.can_target(kind(u), target_kind)
end
function W.ammo_shown(u)
	if u.aa_mode then return u.aa_ammo end
	if u.missile_mode then return u.missile_ammo end
	return u.ammo
end
function W.aa_fire(u)
	local r = rules(u)
	if r.interception == nil then return nil end
	local range, hit, attack = r.interception[1], r.interception[2], r.interception[3]
	if r.intercept_base_stats then
		return { W.range(u), W.hit_rate(u), attack }
	end
	return { range, hit, attack }
end
function W.aa_interception_ready(u)
	return W.is_aa_weapon(u)
		and u.actions_left >= W.action_count(u)
		and u.suppression_stacks <= 0
		and not u.suppressed
end
function W.add_suppression(u, stacks)
	if stacks <= 0 then return end
	u.suppression_stacks += stacks
	u.display_suppression = (u.display_suppression or 0) + stacks
	u.suppressed = true
end

return W