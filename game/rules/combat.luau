-- 战斗：逐字对应旧 rules/src/game/combat.rs + decisions.rs 命中/压制段。
-- RNG 纪律：gen_range 调用点与旧版一一对应（见各注释）。
local core = require("rules.core")
local catalog = require("content.catalog")
local W = require("rules.weapons")
local vision = require("rules.vision")
local events = require("rules.events")
local movement = require("rules.movement")

local combat = {}

local function ui_push(s, ev)
	if s.ui_events == nil then s.ui_events = {} end
	table.insert(s.ui_events, ev)
end

local function set(t)
	local out = {}
	for _, h in ipairs(t or {}) do out[h] = true end
	return out
end

local function dist(a, b)
	local qa, ra = a:match("^(-?%d+),(-?%d+)$")
	local qb, rb = b:match("^(-?%d+),(-?%d+)$")
	return ops.hex.distance(tonumber(qa), tonumber(ra), tonumber(qb), tonumber(rb))
end

local function pct_txt(v)
	-- Rust `pct as f32 / 100.0` 的 Display（0.8/0.7/0.6…）
	return tostring(v / 100)
end

function combat.mode_name(u)
	local l = catalog.squad_loadout(core.kind_of(u))
	if l ~= nil then
		if u.aa_mode then return catalog.profile("n", l.n).name end
		if u.missile_mode then return catalog.profile("m", l.m).name end
	end
	return W.weapon(u).name
end

function combat.eff_range(s, u)
	return W.eff_range_at(u, core.is_night(s))
end

-- 压制基础值（枪挂榴弹双方同楼紧邻提升）
function combat.suppression_base_for(s, attacker, target, ah, th)
	if not attacker.rooftop and not target.rooftop
		and dist(ah, th) == 1
		and set(s.map.buildings)[ah] and set(s.map.buildings)[th] then
		local pct = W.weapon(attacker).adjacent_building_suppression
		if pct ~= nil then return pct end
	end
	return W.suppression_base(attacker)
end

function combat.suppression_rate(s, target, th, base)
	local rate = base
	if not catalog.is_air(core.kind_of(target)) then
		if set(s.map.forests)[th] then
			rate = math.floor(rate * 4 / 5)
		elseif set(s.map.buildings)[th] and not target.rooftop then
			rate = math.floor(rate * 3 / 5)
		end
		local ev = catalog.stats(core.kind_of(target), "Us").evasion_pct
		if ev ~= 100 then rate = math.floor(rate * ev / 100) end
		if s.smoke[th] ~= nil then rate = math.floor(rate * 3 / 5) end
	end
	return rate
end

-- 直射命中率（全部乘区，整数除法逐字）
function combat.direct_hit_rate(s, ah, attacker, target, th, use_flares, maneuver_evasion)
	local hit_rate = W.eff_hit_rate(attacker)
	local note = ""
	local tk = core.kind_of(target)
	local buildings = set(s.map.buildings)
	local forests = set(s.map.forests)
	if not attacker.rooftop and not target.rooftop and dist(ah, th) == 1
		and buildings[ah] and buildings[th] then
		local rate = W.weapon(attacker).adjacent_building_hit
		if rate ~= nil then
			hit_rate = rate
			note = string.format("（%s楼内紧邻基础%d%%）", combat.mode_name(attacker), rate)
		end
	end
	local armored_rate = W.weapon(attacker).armored_hit_rate
	if not catalog.is_air(tk) then
		if armored_rate ~= nil then
			if buildings[th] then
				hit_rate = armored_rate
				note = string.format("（%s 楼房抵消×0.6→%d%%）", combat.mode_name(attacker), armored_rate)
			elseif W.armor(target) >= 2 then
				hit_rate = armored_rate
				note = string.format("（%s 对装甲×%d%%）", combat.mode_name(attacker), armored_rate)
			end
			if forests[th] then
				hit_rate = math.floor(hit_rate * 4 / 5)
				note ..= "（森林×0.8）"
			end
		else
			if forests[th] then
				hit_rate = math.floor(hit_rate * 4 / 5)
				note ..= "（森林隐蔽×0.8）"
			elseif buildings[th] and not target.rooftop then
				hit_rate = math.floor(hit_rate * 3 / 5)
				note ..= "（楼房隐蔽×0.6）"
			end
		end
		local ev = catalog.stats(tk, "Us").evasion_pct
		if ev ~= 100 then
			hit_rate = math.floor(hit_rate * ev / 100)
			local label = catalog.rules(tk).evasion_label or "单位闪避"
			note ..= string.format("（%s×%s）", label, pct_txt(ev))
		end
		if s.smoke[th] ~= nil then
			hit_rate = math.floor(hit_rate * 3 / 5)
			note ..= "（烟雾×0.6）"
		end
	end
	local passive = catalog.rules(tk).passive_hit_pct
	if passive ~= nil then
		hit_rate = math.floor(hit_rate * passive / 100)
		note ..= string.format("（运直闪避×%s）", pct_txt(passive))
	end
	if use_flares and catalog.is_air(tk) and target.flares > 0 then
		local pct = catalog.rules(tk).flare_hit_pct or 100
		hit_rate = math.floor(hit_rate * pct / 100)
		note ..= string.format("（诱饵弹×%s）", pct_txt(pct))
	end
	local maneuver = catalog.rules(tk).maneuver_hit_pct
	if maneuver ~= nil and maneuver_evasion then
		hit_rate = math.floor(hit_rate * maneuver / 100)
		note ..= string.format("（机动规避×%s）", pct_txt(maneuver))
	end
	local ea = (s.map.elevations or {})[ah] or 0
	local et = (s.map.elevations or {})[th] or 0
	if ea > et then
		hit_rate = math.floor(hit_rate * 6 / 5)
		note ..= "（高地×1.2）"
	end
	local air_pct = catalog.rules(tk).air_hit_pct
	if air_pct ~= nil then
		hit_rate = math.floor(hit_rate * air_pct / 100)
		note ..= string.format("（无人机规避×%s）", pct_txt(air_pct))
	end
	return hit_rate, note
end

-- 护甲抵挡：仅攻防相等时消耗随机数
function combat.armor_deflects_pct(s, atk, arm, pct)
	return atk == arm and ops.rng.range_i32(s.rng, 0, 100) < pct
end

function combat.armor_deflects(s, atk, arm)
	return combat.armor_deflects_pct(s, atk, arm, 50)
end

-- 攻击者/目标解析（含模式快照 override）
function combat.resolve_attacker_target(s, ah, th, air_first, mode_override)
	local attacker
	if air_first then
		attacker = s.air_units[ah] or s.units[ah]
	else
		attacker = core.unit_at(s, ah)
	end
	if attacker == nil then return nil, "攻击方不存在" end
	attacker = core.copy_unit(attacker)
	if mode_override ~= nil then
		attacker.aa_mode = mode_override[1]
		attacker.missile_mode = mode_override[2]
	end
	if catalog.stats(core.kind_of(attacker), "Us").attack <= 0 then
		return nil, string.format("%s 不能发动攻击", core.name_with_label(attacker))
	end
	local target
	local g = s.units[th]
	local a = s.air_units[th]
	if g ~= nil then
		if g.team ~= attacker.team then
			target = g
		elseif a ~= nil and a.team ~= attacker.team then
			target = a
		else
			target = g
		end
	elseif a ~= nil then
		target = a
	else
		return nil, "目标不存在"
	end
	target = core.copy_unit(target)
	if attacker.team == target.team then return nil, "不能攻击友军" end
	local tk = core.kind_of(target)
	if not W.can_target_unit(attacker, tk) then
		local why
		if W.is_stinger_mode(attacker) then
			why = "Stinger 防空导弹只能攻击直升机"
		elseif W.weapon(attacker).vehicles_only and not catalog.is_air(tk) then
			why = "反坦克导弹只能攻击车辆单位"
		elseif catalog.is_air(tk) then
			why = "无法攻击空中单位（只有武装直升机与防空单位能打直升机）"
		else
			why = "该单位只能攻击直升机"
		end
		return nil, string.format("%s 无法攻击目标：%s", core.name_with_label(attacker), why)
	end
	if catalog.is_air(tk) and W.is_heavy_mg_mode(attacker)
		and set(s.map.buildings)[ah] and not attacker.rooftop then
		return nil, string.format("%s 在楼房内无法对空（重机枪需登上屋顶才能对空）", core.name_with_label(attacker))
	end
	if catalog.is_air(tk) and (W.is_aa(attacker) or W.is_stinger_mode(attacker))
		and set(s.map.buildings)[ah] and not attacker.rooftop then
		return nil, string.format("%s 在楼房内无法对空（防空导弹需登上屋顶才能射击飞行器）", core.name_with_label(attacker))
	end
	if W.requires_deploy_to_fire(attacker) and not attacker.deployed then
		return nil, string.format("%s 尚未架设，无法开火（先架设消耗 1 次行动）", core.name_with_label(attacker))
	end
	local cost = catalog.stats(core.kind_of(attacker), "Us").attack_cost
	if attacker.actions_left < cost then
		return nil, string.format("%s 行动次数不足（攻击需%d次，当前剩余%d）",
			core.name_with_label(attacker), cost, attacker.actions_left)
	end
	local sec_ammo
	if attacker.aa_mode then sec_ammo = attacker.aa_ammo
	elseif attacker.missile_mode then sec_ammo = attacker.missile_ammo
	else sec_ammo = attacker.ammo end
	if sec_ammo < 1 then
		local name
		if attacker.aa_mode then
			name = combat.mode_name(attacker)
		elseif attacker.missile_mode then
			local l = catalog.squad_loadout(core.kind_of(attacker))
			name = if l ~= nil then catalog.profile("m", l.m).ammo_name else nil
			if name == nil then name = W.weapon(attacker).ammo_name end
			if name == nil then name = "副武器弹" end
		else
			name = "弹药"
		end
		return nil, string.format("%s %s耗尽，无法发起攻击", core.name_with_label(attacker), name)
	end
	local d = dist(ah, th)
	local er = combat.eff_range(s, attacker)
	if d > er then
		return nil, string.format("%s 射程 %d 格，目标在 %d 格外，超出射程", core.name_with_label(attacker), er, d)
	end
	if not vision.is_unit_visible(s, attacker.team, th) then
		return nil, string.format("%s 的目标 %s 未被侦察到（可能因隐蔽需要更近）",
			core.name_with_label(attacker), core.name_with_label(target))
	end
	if not vision.direct_los_ok(s, attacker, ah, target, th) then
		return nil, string.format("%s 的直射视线被海拔/岩石/楼房/烟雾阻隔，无法开火", core.name_with_label(attacker))
	end
	return attacker, target
end

-- 单目标攻击结算（attack_inner 直射分支）
function combat.attack_inner(s, ah, th, air_first)
	local au = core.unit_at(s, ah)
	if au ~= nil and W.is_area_attacker(au) then
		return combat.area_attack(s, ah, th)
	end
	local attacker, target = combat.resolve_attacker_target(s, ah, th, air_first, nil)
	if attacker == nil then return nil, target end
	local target_hp_before = target.hp
	local target_team, target_label, target_kind = target.team, target.label, target.kind

	-- 迷雾开火警告
	local foe = core.opponent(attacker.team)
	if not vision.is_unit_visible(s, foe, ah) then
		if s.fog_fire_marks[foe] == nil then s.fog_fire_marks[foe] = {} end
		s.fog_fire_marks[foe][ah] = s.turn
		core.elog(s, string.format("⚠ %s 从迷雾中开火，开火位置被对方标记", core.name_with_label(attacker)))
	end

	attacker.actions_left -= catalog.stats(core.kind_of(attacker), "Us").attack_cost
	if attacker.aa_mode then
		attacker.aa_ammo -= 1
	elseif attacker.missile_mode then
		attacker.missile_ammo -= 1
	else
		attacker.ammo -= 1
	end
	movement.put_unit(s, attacker)

	local use_flares = target.flares > 0
	local hit_rate, terrain_note = combat.direct_hit_rate(s, ah, attacker, target, th, use_flares, true)
	if use_flares and target.flares > 0 then
		target.flares -= 1
	end
	local rate_txt = string.format("%d%s", hit_rate, terrain_note)

	-- RNG#1：命中检定（压制共用同一随机数）
	local roll = ops.rng.range_i32(s.rng, 0, 100)
	local hit = roll < hit_rate
	local atk = W.eff_attack(attacker)
	local arm = W.armor(target)
	local target_distance = dist(ah, th)
	local ricochet_pct = W.armor_deflect_chance_pct(attacker, target_distance)

	local tk = core.kind_of(target)
	local suppress = false
	if W.is_direct_suppressible(target) and W.is_suppressing_weapon(attacker)
		and (not (W.is_underbarrel_grenade_mode(attacker) or W.is_recoilless_rifle_mode(attacker))
			or catalog.is_foot(tk)) then
		local base = combat.suppression_base_for(s, attacker, target, ah, th)
		local sr = combat.suppression_rate(s, target, th, base)
		suppress = roll < sr
	end

	local xm1176_building = W.is_bunker_rocket_mode(attacker)
		and not catalog.is_air(tk)
		and set(s.map.buildings)[th]
		and not target.rooftop

	local ev_dmg = 0
	local kill_cause = "DirectFire"
	local message, hit_flag, blocked, killed
	if not hit then
		message = string.format("%s 攻击 %s: 命中检定 %d/%s —— 未命中!",
			core.name_with_label(attacker), core.name_with_label(target), roll, rate_txt)
		hit_flag, blocked, killed = false, false, false
	elseif xm1176_building then
		target.hp = 0
		ev_dmg = target_hp_before
		message = string.format("%s 攻击 %s: 命中检定 %d/%s 命中! 反工事火箭筒对楼房内目标强制击杀!",
			core.name_with_label(attacker), core.name_with_label(target), roll, rate_txt)
		hit_flag, blocked, killed = true, false, true
	elseif target.ad_uses > 0 and atk >= arm and not W.is_tank_gun_mode(attacker) then
		target.ad_uses -= 1
		if s.notices[target.team] == nil then s.notices[target.team] = {} end
		table.insert(s.notices[target.team], string.format("🛡 %s 启动主动防御，抵消 %s 的一次攻击（剩余 %d 次）",
			core.name_with_label(target), core.name_with_label(attacker), target.ad_uses))
		message = string.format("%s 攻击 %s: 命中检定 %d/%s 命中! 但 %s 启动主动防御，免疫本次伤害（剩余 %d 次）",
			core.name_with_label(attacker), core.name_with_label(target), roll, rate_txt,
			core.name_with_label(target), target.ad_uses)
		hit_flag, blocked, killed = true, true, false
	elseif combat.armor_deflects_pct(s, atk, arm, ricochet_pct) then
		-- RNG#2（仅攻防相等时消耗）
		local range_note = ""
		if ricochet_pct > 50 then
			range_note = string.format("（距离 %d > 高效射程 %d，跳弹概率 %d%%）",
				target_distance, W.efficient_range(attacker), ricochet_pct)
		end
		message = string.format("%s 攻击 %s: 命中检定 %d/%s 命中! 但攻击力 %d = 护甲 %d，被护甲抵挡%s，未造成伤害!",
			core.name_with_label(attacker), core.name_with_label(target), roll, rate_txt, atk, arm, range_note)
		hit_flag, blocked, killed = true, true, false
	elseif atk < arm then
		message = string.format("%s 攻击 %s: 命中检定 %d/%s 命中，但攻击力 %d < 护甲 %d，攻击无效!",
			core.name_with_label(attacker), core.name_with_label(target), roll, rate_txt, atk, arm)
		hit_flag, blocked, killed = true, true, false
	else
		local dmg = 1
		local cook_off = false
		local survivability = W.survivability(target)
		local double_pct = W.direct_double_damage_chance(attacker, tk)
		-- RNG#3（仅 double_pct>0）
		if double_pct > 0 and ops.rng.range_i32(s.rng, 0, 100) < double_pct then
			dmg = 2
		end
		-- RNG#4（仅非步兵且攻>护甲且生存性>0）
		if not catalog.is_foot(tk) and atk > arm and survivability > 0
			and ops.rng.range_i32(s.rng, 0, 100) < survivability then
			dmg = 2
			cook_off = true
		end
		local dmg_note = ""
		if dmg == 2 then
			dmg_note = if cook_off then "（殉爆！）" else "（重弹！）"
		end
		ev_dmg = dmg
		target.hp -= dmg
		killed = target.hp <= 0
		local passenger_txt = ""
		if killed and #(target.passengers or {}) > 0 then
			local names = {}
			for _, p in ipairs(target.passengers) do
				table.insert(names, core.name_with_label(p))
			end
			passenger_txt = string.format("，搭载的%s也随之阵亡", table.concat(names, "、"))
		end
		if killed then
			message = string.format("%s 攻击 %s: 命中检定 %d/%s 命中! 攻击力 %d ≥ 护甲 %d，造成%d点伤害%s，%s 被摧毁%s!",
				core.name_with_label(attacker), core.name_with_label(target), roll, rate_txt,
				atk, arm, dmg, dmg_note, core.name_with_label(target), passenger_txt)
		else
			message = string.format("%s 攻击 %s: 命中检定 %d/%s 命中! 造成%d点伤害%s（%s 剩余血量 %d）",
				core.name_with_label(attacker), core.name_with_label(target), roll, rate_txt,
				dmg, dmg_note, core.name_with_label(target), target.hp)
		end
		hit_flag, blocked = true, false
	end

	local kills = {}
	if killed then
		table.insert(kills, th)
		events.note_kill(s, target, { attacker.team, attacker.label, attacker.kind, ah }, kill_cause)
		events.remove_unit_in_layer(s, th, catalog.is_air(tk))
	else
		if suppress then W.add_suppression(target, 1) end
		movement.put_unit(s, target)
	end
	ui_push(s, { Fire = {
		team = attacker.team, label = attacker.label, kind = attacker.kind,
		from = ah, target = th,
		target_team = target_team, target_label = target_label, target_kind = target_kind,
		aa_mode = attacker.aa_mode, missile_mode = attacker.missile_mode,
		area = false, smoke_shell = false, blast = {},
		hit = hit_flag, blocked = blocked, killed = killed,
		target_hp_before = target_hp_before, dmg = ev_dmg,
		killed_units = if killed then { { hex = th, team = target_team, kind = target_kind, label = target_label, hp_before = target_hp_before } } else {},
		damaged_units = {},
	} })
	if suppress and not killed then
		message ..= "（压制！）"
	end
	local shown = W.ammo_shown(attacker)
	local ammo_name = combat.mode_name(attacker)
	if shown == 0 then
		message ..= string.format("（%s耗尽！）", ammo_name)
	elseif shown <= 2 then
		message ..= string.format("（%s剩 %d）", ammo_name, shown)
	end
	core.elog(s, message)
	return { message = message, hit = hit_flag, blocked = blocked, killed = #kills > 0, kills = kills }
end

function combat.attack(s, ah, th)
	return combat.attack_inner(s, ah, th, false)
end

function combat.attack_air(s, ah, th)
	return combat.attack_inner(s, ah, th, true)
end

-- 武器模式切换 / 架设 / 烟雾弹 ------------------------------------------------
function combat.toggle_missile_mode_on(u)
	if not W.is_dual_weapon(u) then return nil, "该单位没有副武器" end
	u.missile_mode = not u.missile_mode
	u.aa_mode = false
	return true
end

function combat.toggle_missile_mode(s, h)
	local u = core.unit_at(s, h)
	if u == nil then return nil, "单位不存在" end
	return combat.toggle_missile_mode_on(u)
end

function combat.toggle_missile_mode_for(s, h, air)
	local u = if air then s.air_units[h] else core.unit_at(s, h)
	if u == nil then return nil, "单位不存在" end
	return combat.toggle_missile_mode_on(u)
end

function combat.toggle_aa_mode(s, h)
	local u = core.unit_at(s, h)
	if u == nil then return nil, "单位不存在" end
	if not W.has_tertiary(u) then return nil, "该单位没有第三武器模式" end
	u.aa_mode = not u.aa_mode
	u.missile_mode = false
	return true
end

function combat.deploy(s, ah)
	local u = s.units[ah]
	if u == nil then return nil, "单位不存在" end
	u = core.copy_unit(u)
	if not W.can_deploy(u) then return nil, "该单位不需要架设" end
	if u.deployed then return true end
	if u.actions_left < 1 then return nil, "行动次数不足" end
	u.actions_left -= 1
	u.deployed = true
	core.elog(s, string.format("%s 完成架设", core.name_with_label(u)))
	movement.record_unit_state(s, u.team, u.label, core.kind_of(u), u.pos, true, true, { false, true })
	s.units[ah] = u
	return true
end

local function geometry_contains(s, h)
	local q, r = h:match("^(-?%d+),(-?%d+)$")
	local col, row = ops.hex.to_offset(tonumber(q), tonumber(r))
	return col >= 0 and col < s.map.cols and row >= 0 and row < s.map.rows
end

function combat.smoke_shot(s, ah, center)
	local attacker = s.units[ah]
	if attacker == nil then return nil, "攻击方不存在" end
	attacker = core.copy_unit(attacker)
	if not W.is_area_attacker(attacker) then return nil, "只有榴弹炮/自行迫击炮能发射烟雾弹" end
	if W.requires_deploy_to_fire(attacker) and not attacker.deployed then
		return nil, string.format("%s 尚未架设，无法发射烟雾弹（先架设消耗 1 次行动）", core.name_with_label(attacker))
	end
	if attacker.actions_left < 1 then return nil, "行动次数不足" end
	if attacker.ammo < 1 then return nil, "弹药耗尽，无法发射烟雾弹" end
	if dist(ah, center) > combat.eff_range(s, attacker) then return nil, "超出射程" end
	attacker.actions_left -= 1
	attacker.ammo -= 1
	local radius = catalog.rules(core.kind_of(attacker)).smoke_radius
	local cells = { center }
	local cq, cr = center:match("^(-?%d+),(-?%d+)$")
	cq, cr = tonumber(cq), tonumber(cr)
	for _, n in ipairs(ops.hex.neighbors(cq, cr)) do
		if geometry_contains(s, n) then table.insert(cells, n) end
	end
	if radius >= 2 then
		for _, n in ipairs(ops.hex.neighbors(cq, cr)) do
			local nq, nr = n:match("^(-?%d+),(-?%d+)$")
			for _, m in ipairs(ops.hex.neighbors(tonumber(nq), tonumber(nr))) do
				if m ~= center and geometry_contains(s, m) and not table.find(cells, m) then
					table.insert(cells, m)
				end
			end
		end
	end
	for _, h in ipairs(cells) do s.smoke[h] = 2 end
	s.units[ah] = attacker
	core.elog(s, string.format("%s 发射烟雾弹 @%s（半径%d，持续2回合）",
		core.name_with_label(attacker), ops.hex.label(cq, cr), radius))
	ui_push(s, { Fire = {
		team = attacker.team, label = attacker.label, kind = attacker.kind,
		from = ah, target = center,
		target_team = core.opponent(attacker.team), target_label = "?", target_kind = attacker.kind,
		aa_mode = false, missile_mode = false,
		area = true, smoke_shell = true, blast = cells,
		hit = true, blocked = false, killed = false,
		target_hp_before = 0, dmg = 0, killed_units = {}, damaged_units = {},
	} })
	return cells
end

return combat
