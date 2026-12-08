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

-- 范围攻击/齐射/校验：逐字对应旧 combat.rs 553-1487 + decisions.rs 205-234/637-694。
local maps = require("content.maps")

local function artillery_suppresses(kind, target_kind)
	local r = catalog.rules(kind)
	if r.suppress_foot_only then
		return catalog.is_foot(target_kind)
	end
	return not W.is_area_attacker_kind(kind) or catalog.armor_for(target_kind, "Us") < 2
end

-- 范围压制层数：pct/100 层 + 余数掷骰（RNG 逐字）
local function area_suppression_stacks(s, kind)
	local pct = catalog.rules(kind).area_suppression
	local stacks = math.floor(pct / 100)
	local rem = pct % 100
	if rem > 0 and ops.rng.range_i32(s.rng, 0, 100) < rem then
		stacks += 1
	end
	return stacks
end

function combat.resolve_area_attacker(s, ah, center, mode_override)
	local attacker = s.units[ah]
	if attacker == nil then return nil, "攻击方不存在" end
	attacker = core.copy_unit(attacker)
	if mode_override ~= nil then
		attacker.aa_mode = mode_override[1]
		attacker.missile_mode = mode_override[2]
	end
	local k = core.kind_of(attacker)
	if not W.is_area_attacker(attacker) then
		return nil, string.format("%s 不是范围攻击单位", core.name_with_label(attacker))
	end
	if W.requires_deploy_to_fire(attacker) and not attacker.deployed then
		return nil, string.format("%s 尚未架设，无法开火（先架设消耗 1 次行动）", core.name_with_label(attacker))
	end
	local cost = catalog.stats(k, "Us").attack_cost
	if attacker.actions_left < cost then
		return nil, string.format("%s 行动次数不足（当前剩余 %d）", core.name_with_label(attacker), attacker.actions_left)
	end
	local m864 = attacker.missile_mode and W.weapon(attacker).area_hit ~= nil
	if m864 and attacker.missile_ammo < 1 then
		return nil, string.format("%s M864 子母弹耗尽（仅剩 %d 发常规弹，可切回常规模式）",
			core.name_with_label(attacker), attacker.ammo)
	end
	if not m864 and attacker.ammo < 1 then
		return nil, string.format("%s 弹药耗尽，无法炮击", core.name_with_label(attacker))
	end
	if not geometry_contains(s, center) then return nil, "炮击目标不在地图内" end
	local d = dist(ah, center)
	local er = combat.eff_range(s, attacker)
	if d > er then
		return nil, string.format("%s 射程 %d 格，目标在 %d 格外，超出射程", core.name_with_label(attacker), er, d)
	end
	return attacker, m864
end

function combat.validate_simul_order(s, order)
	if order.attacker == order.target then return nil, "不能攻击自己所在格" end
	local u = s.units[order.attacker]
	local is_area = u ~= nil and W.is_area_attacker(u)
	if is_area then
		local a, e = combat.resolve_area_attacker(s, order.attacker, order.target, { order.aa_mode, order.missile_mode })
		if a == nil then return nil, e end
	else
		local a, e = combat.resolve_attacker_target(s, order.attacker, order.target, order.air_first, { order.aa_mode, order.missile_mode })
		if a == nil then return nil, e end
	end
	return true
end

-- 单发范围炮击
function combat.area_attack(s, attacker_h, center)
	local attacker = s.units[attacker_h]
	if attacker == nil then return nil, "攻击方不存在" end
	attacker = core.copy_unit(attacker)
	if W.requires_deploy_to_fire(attacker) and not attacker.deployed then
		return nil, string.format("%s 尚未架设，无法开火（先架设消耗 1 次行动）", core.name_with_label(attacker))
	end
	local cost = catalog.stats(core.kind_of(attacker), "Us").attack_cost
	if attacker.actions_left < cost then
		return nil, string.format("%s 行动次数不足（当前剩余 %d）", core.name_with_label(attacker), attacker.actions_left)
	end
	local m864 = attacker.missile_mode and W.weapon(attacker).area_hit ~= nil
	if m864 and attacker.missile_ammo < 1 then
		return nil, string.format("%s M864 子母弹耗尽（仅剩 %d 发常规弹，可切回常规模式）",
			core.name_with_label(attacker), attacker.ammo)
	end
	if not m864 and attacker.ammo < 1 then
		return nil, string.format("%s 弹药耗尽，无法炮击", core.name_with_label(attacker))
	end
	local d = dist(attacker_h, center)
	local er = combat.eff_range(s, attacker)
	if d > er then
		return nil, string.format("%s 射程 %d 格，目标在 %d 格外，超出射程", core.name_with_label(attacker), er, d)
	end
	local foe = core.opponent(attacker.team)
	if not vision.is_unit_visible(s, foe, attacker_h) then
		if s.fog_fire_marks[foe] == nil then s.fog_fire_marks[foe] = {} end
		s.fog_fire_marks[foe][attacker_h] = s.turn
		core.elog(s, string.format("⚠ %s 从迷雾中开火，开火位置被对方标记", core.name_with_label(attacker)))
	end
	attacker.actions_left -= cost
	if m864 then attacker.missile_ammo -= 1 else attacker.ammo -= 1 end
	s.units[attacker_h] = core.copy_unit(attacker)
	local atk = W.eff_attack(attacker)

	local blast = { center }
	local cq, cr = center:match("^(-?%d+),(-?%d+)$")
	cq, cr = tonumber(cq), tonumber(cr)
	for _, n in ipairs(ops.hex.neighbors(cq, cr)) do
		if geometry_contains(s, n) then table.insert(blast, n) end
	end

	local hits = {}
	local forests, buildings = set(s.map.forests), set(s.map.buildings)
	local elev = s.map.elevations or {}
	for _, h in ipairs(blast) do
		local u = s.units[h]
		if u ~= nil and not catalog.is_air(core.kind_of(u)) then
			u = core.copy_unit(u)
			local area_hit = W.weapon(attacker).area_hit or { 0, 0 }
			local rate = if h == center then area_hit[1] else area_hit[2]
			if forests[h] then
				rate = math.floor(rate * 4 / 5)
			elseif buildings[h] then
				rate = math.floor(rate * 3 / 5)
			end
			local ev = catalog.stats(core.kind_of(u), "Us").evasion_pct
			if ev ~= 100 then rate = math.floor(rate * ev / 100) end
			if (elev[attacker_h] or 0) > (elev[h] or 0) then
				rate = math.floor(rate * 6 / 5)
			end
			-- RNG：每格命中掷骰
			local roll = ops.rng.range_i32(s.rng, 0, 100)
			local hit = roll < rate
			local arm = W.armor(u)
			-- RNG：护甲抵挡（仅攻==护甲且命中时消耗）
			local armor_block = hit and combat.armor_deflects(s, atk, arm)
			table.insert(hits, {
				hex = h, name = core.name_with_label(u), roll = roll, rate = rate,
				hit = hit, damages = hit and atk >= arm and not armor_block, armor_block = armor_block,
			})
		end
	end

	-- 压制（命中与否都压制；RNG：余数掷骰）
	local suppressed_names = {}
	for _, h in ipairs(blast) do
		local u = s.units[h]
		if u ~= nil and u.team ~= attacker.team and not catalog.is_air(core.kind_of(u))
			and artillery_suppresses(core.kind_of(attacker), core.kind_of(u)) then
			local stacks = area_suppression_stacks(s, core.kind_of(attacker))
			local su = core.copy_unit(u)
			W.add_suppression(su, stacks)
			s.units[h] = su
			table.insert(suppressed_names, core.name_with_label(u))
		end
	end

	local parts, kills, killed_units, damaged_units = {}, {}, {}, {}
	for _, bh in ipairs(hits) do
		if bh.damages then
			local u = s.units[bh.hex]
			if u ~= nil then
				u = core.copy_unit(u)
				local hp_before = u.hp
				u.hp -= 1
				if u.hp > 0 then
					table.insert(damaged_units, { hex = bh.hex, team = u.team, kind = u.kind, label = u.label, hp_before = hp_before })
					s.units[bh.hex] = u
					table.insert(parts, string.format("%s: 命中%d/%d 受创(剩%d)", bh.name, bh.roll, bh.rate, u.hp))
				else
					table.insert(killed_units, { hex = bh.hex, team = u.team, kind = u.kind, label = u.label, hp_before = hp_before })
					local passenger_names = {}
					for _, p in ipairs(u.passengers or {}) do
						table.insert(passenger_names, core.name_with_label(p))
					end
					events.note_kill(s, u, { attacker.team, attacker.label, attacker.kind, attacker_h }, "Artillery")
					local extra = events.remove_unit_in_layer(s, bh.hex, false)
					table.insert(kills, bh.hex)
					local extra_txt = ""
					if extra > 0 then
						extra_txt = string.format("，搭载的%s也随之阵亡", table.concat(passenger_names, "、"))
					end
					table.insert(parts, string.format("%s: 命中%d/%d 被摧毁%s", bh.name, bh.roll, bh.rate, extra_txt))
				end
			end
		elseif bh.armor_block then
			table.insert(parts, string.format("%s: 命中%d/%d 但被护甲抵挡", bh.name, bh.roll, bh.rate))
		elseif bh.hit then
			table.insert(parts, string.format("%s: 命中%d/%d 但被护甲挡下", bh.name, bh.roll, bh.rate))
		else
			table.insert(parts, string.format("%s: 未命中%d/%d", bh.name, bh.roll, bh.rate))
		end
	end

	local air_only = {}
	for _, h in ipairs(blast) do
		local u = s.air_units[h]
		if u ~= nil and u.team ~= attacker.team then
			table.insert(air_only, core.name_with_label(u))
		end
	end
	local message
	if #parts == 0 then
		if #air_only == 0 then
			message = string.format("%s 炮击 %s：范围内无目标", core.name_with_label(attacker), ops.hex.label(cq, cr))
		else
			message = string.format("%s 炮击 %s：范围内只有空中单位（%s），间瞄火力打不到空中目标",
				core.name_with_label(attacker), ops.hex.label(cq, cr), table.concat(air_only, "、"))
		end
	else
		local area_hit = W.weapon(attacker).area_hit or { 0, 0 }
		message = string.format("%s 炮击 %s（中心%d%%/周围%d%%）：%s",
			core.name_with_label(attacker), ops.hex.label(cq, cr), area_hit[1], area_hit[2], table.concat(parts, "；"))
	end
	local ammo_left = if m864 then attacker.missile_ammo else attacker.ammo
	if ammo_left == 0 then
		message ..= if m864 then "（M864 耗尽！）" else "（弹药耗尽！）"
	elseif ammo_left <= 2 then
		message ..= string.format("（%s剩 %d）", if m864 then "M864" else "弹药", ammo_left)
	end
	if #suppressed_names > 0 then
		message ..= string.format("（压制：%s 新回合行动-1）", table.concat(suppressed_names, "、"))
	end
	local any_hit, any_blocked = false, false
	for _, h in ipairs(hits) do
		if h.hit then any_hit = true end
		if h.hit and not h.damages then any_blocked = true end
	end
	ui_push(s, { Fire = {
		team = attacker.team, label = attacker.label, kind = attacker.kind,
		from = attacker_h, target = center,
		target_team = core.opponent(attacker.team), target_label = "?", target_kind = attacker.kind,
		aa_mode = false, missile_mode = m864,
		area = true, smoke_shell = false, blast = blast,
		hit = any_hit, blocked = any_blocked, killed = #kills > 0,
		target_hp_before = 0, dmg = 1,
		killed_units = killed_units, damaged_units = damaged_units,
	} })
	return { message = message, hit = any_hit, blocked = false, killed = #kills > 0, kills = kills }
end

-- 齐射结算
function combat.simultaneous_attack(s, orders)
	if #orders == 0 then return nil, "没有同时攻击命令" end
	local validated = {}
	local seen = {}
	for _, order in ipairs(orders) do
		local u = s.units[order.attacker]
		local is_area = u ~= nil and W.is_area_attacker(u)
		if is_area then
			local attacker, e = combat.resolve_area_attacker(s, order.attacker, order.target, { order.aa_mode, order.missile_mode })
			if attacker == nil then return nil, e end
			local key = order.attacker .. "|false"
			if seen[key] then
				return nil, string.format("%s 重复下达同时攻击命令", core.name_with_label(attacker))
			end
			seen[key] = true
			table.insert(validated, { area = true, attacker = attacker, order = order })
		else
			local attacker, target = combat.resolve_attacker_target(s, order.attacker, order.target, order.air_first, { order.aa_mode, order.missile_mode })
			if attacker == nil then return nil, target end
			local key = order.attacker .. "|" .. tostring(order.air_first)
			if seen[key] then
				return nil, string.format("%s 重复下达同时攻击命令", core.name_with_label(attacker))
			end
			seen[key] = true
			table.insert(validated, { area = false, attacker = attacker, target = target, order = order })
		end
	end

	-- 迷雾警告 + 消耗（全部校验通过后）
	for _, prep in ipairs(validated) do
		local attacker, order = prep.attacker, prep.order
		local foe = core.opponent(attacker.team)
		if not vision.is_unit_visible(s, foe, order.attacker) then
			if s.fog_fire_marks[foe] == nil then s.fog_fire_marks[foe] = {} end
			s.fog_fire_marks[foe][order.attacker] = s.turn
			core.elog(s, string.format("⚠ %s 从迷雾中开火，开火位置被对方标记", core.name_with_label(attacker)))
		end
		local att = core.copy_unit(attacker)
		att.actions_left -= catalog.stats(core.kind_of(att), "Us").attack_cost
		if att.aa_mode then att.aa_ammo -= 1
		elseif att.missile_mode then att.missile_ammo -= 1
		else att.ammo -= 1 end
		movement.put_unit(s, att)
	end

	local target_counts = {}
	for _, prep in ipairs(validated) do
		if not prep.area then
			target_counts[prep.order.target] = (target_counts[prep.order.target] or 0) + 1
		end
	end
	local target_state = {}
	for _, prep in ipairs(validated) do
		if not prep.area and target_state[prep.order.target] == nil then
			target_state[prep.order.target] = core.copy_unit(prep.target)
		end
	end

	local shots = {}
	local area_suppress = {}
	local empty_area_outcomes = {}
	local forests, buildings = set(s.map.forests), set(s.map.buildings)
	for _, prep in ipairs(validated) do
		local attacker, order = prep.attacker, prep.order
		if not prep.area then
			local t = target_state[order.target]
			local use_flares = t.flares > 0
			local maneuver_evasion = not ((target_counts[order.target] or 0) >= 2
				and catalog.rules(core.kind_of(t)).maneuver_hit_pct ~= nil)
			local rate, note = combat.direct_hit_rate(s, order.attacker, attacker, t, order.target, use_flares, maneuver_evasion)
			-- RNG：命中掷骰
			local roll = ops.rng.range_i32(s.rng, 0, 100)
			local hit = roll < rate
			if use_flares and t.flares > 0 then t.flares -= 1 end
			local atk = W.eff_attack(attacker)
			local arm = W.armor(t)
			local ricochet_pct = W.armor_deflect_chance_pct(attacker, dist(order.attacker, order.target))
			local tk = core.kind_of(t)
			local xm1176 = W.is_bunker_rocket_mode(attacker) and not catalog.is_air(tk)
				and buildings[order.target] and not t.rooftop
			local suppress = false
			if W.is_direct_suppressible(t) and W.is_suppressing_weapon(attacker)
				and (not (W.is_underbarrel_grenade_mode(attacker) or W.is_recoilless_rifle_mode(attacker))
					or catalog.is_foot(tk)) then
				local base = combat.suppression_base_for(s, attacker, t, order.attacker, order.target)
				local sr = combat.suppression_rate(s, t, order.target, base)
				suppress = roll < sr
			end
			local tank_gun = W.is_tank_gun_mode(attacker)
			local dmg, cook_off = 1, false
			local survivability = W.survivability(t)
			local double_pct = W.direct_double_damage_chance(attacker, tk)
			-- RNG：重弹
			if double_pct > 0 and ops.rng.range_i32(s.rng, 0, 100) < double_pct then dmg = 2 end
			-- RNG：殉爆
			if not catalog.is_foot(tk) and atk > arm and survivability > 0
				and ops.rng.range_i32(s.rng, 0, 100) < survivability then
				dmg = 2
				cook_off = true
			end
			table.insert(shots, {
				target_h = order.target,
				attacker_team = attacker.team, attacker_label = attacker.label, attacker_kind = attacker.kind,
				attacker_from = order.attacker, attacker_aa_mode = attacker.aa_mode, attacker_missile_mode = attacker.missile_mode,
				attacker_name = core.name_with_label(attacker),
				target_team = t.team, target_label = t.label, target_kind = t.kind, target_name = core.name_with_label(t),
				roll = roll, rate_txt = string.format("%d%s", rate, note),
				hit = hit, blocked = hit and atk < arm, armor_block = false,
				atk = atk, arm = arm, ricochet_pct = ricochet_pct,
				dmg = dmg, cook_off = cook_off, xm1176 = xm1176, area = false,
				ad_blocked = false, suppress = suppress, tank_gun = tank_gun,
			})
		else
			local center = order.target
			local blast = { center }
			local cq, cr = center:match("^(-?%d+),(-?%d+)$")
			cq, cr = tonumber(cq), tonumber(cr)
			for _, n in ipairs(ops.hex.neighbors(cq, cr)) do
				if geometry_contains(s, n) then table.insert(blast, n) end
			end
			table.insert(area_suppress, { attacker.team, core.kind_of(attacker), blast })
			local before = #shots
			local area_hit = W.weapon(attacker).area_hit or { 0, 0 }
			for _, h in ipairs(blast) do
				local u = s.units[h]
				if u ~= nil and not catalog.is_air(core.kind_of(u)) then
					u = core.copy_unit(u)
					local rate = if h == center then area_hit[1] else area_hit[2]
					if forests[h] then rate = math.floor(rate * 4 / 5)
					elseif buildings[h] then rate = math.floor(rate * 3 / 5) end
					local ev = catalog.stats(core.kind_of(u), "Us").evasion_pct
					if ev ~= 100 then rate = math.floor(rate * ev / 100) end
					-- RNG：范围每格掷骰
					local roll = ops.rng.range_i32(s.rng, 0, 100)
					local hit = roll < rate
					local atk = W.eff_attack(attacker)
					local arm = W.armor(u)
					table.insert(shots, {
						target_h = h,
						attacker_team = attacker.team, attacker_label = attacker.label, attacker_kind = attacker.kind,
						attacker_from = order.attacker, attacker_aa_mode = attacker.aa_mode, attacker_missile_mode = attacker.missile_mode,
						attacker_name = core.name_with_label(attacker),
						target_team = u.team, target_label = u.label, target_kind = u.kind, target_name = core.name_with_label(u),
						roll = roll, rate_txt = tostring(rate),
						hit = hit, blocked = hit and atk < arm, armor_block = false,
						atk = atk, arm = arm, ricochet_pct = 50,
						dmg = 1, cook_off = false, xm1176 = false, area = true,
						ad_blocked = false, suppress = false, tank_gun = false,
					})
				end
			end
			if #shots == before then
				table.insert(empty_area_outcomes, {
					message = string.format("⚔ %s 炮击 %s：范围内无目标", core.name_with_label(attacker), ops.hex.label(cq, cr)),
					hit = false, blocked = false, killed = false, kills = {},
				})
			end
		end
	end

	-- 诱饵弹消耗写回
	for _, t in pairs(target_state) do movement.put_unit(s, t) end

	-- 按目标分组（Hex 序）
	local group_keys = {}
	for _, shot in ipairs(shots) do
		if not table.find(group_keys, shot.target_h) then table.insert(group_keys, shot.target_h) end
	end
	table.sort(group_keys, maps.hex_key_lt)
	local groups = {}
	for _, k in ipairs(group_keys) do groups[k] = {} end
	for _, shot in ipairs(shots) do table.insert(groups[shot.target_h], shot) end

	local outcomes = {}
	for _, target_h in ipairs(group_keys) do
		local target_shots = groups[target_h]
		local target = core.unit_at(s, target_h)
		if target ~= nil then
			target = core.copy_unit(target)
			local target_hp_before = target.hp
			-- 主动防御：每次齐射触发一次
			if target.ad_uses > 0 then
				local actual = {}
				for i, sh in ipairs(target_shots) do
					if sh.hit and not sh.blocked and not sh.area and not sh.tank_gun then
						table.insert(actual, i)
					end
				end
				if #actual > 0 then
					target.ad_uses -= 1
					if s.notices[target.team] == nil then s.notices[target.team] = {} end
					table.insert(s.notices[target.team], string.format("🛡 %s 启动主动防御，抵消一次同时攻击（剩余 %d 次）",
						core.name_with_label(target), target.ad_uses))
					-- RNG：多发命中时随机抵消一发
					local chosen = if #actual == 1 then actual[1] else actual[ops.rng.range_usize(s.rng, 0, #actual) + 1]
					target_shots[chosen].ad_blocked = true
				end
			end
			-- 护甲抵挡掷骰（AD 之后）
			for _, sh in ipairs(target_shots) do
				if sh.hit and not sh.ad_blocked and sh.atk == sh.arm then
					sh.armor_block = ops.rng.range_i32(s.rng, 0, 100) < sh.ricochet_pct
				end
			end
			local total_dmg, special_kill, any_hit, any_blocked = 0, false, false, false
			local parts = {}
			for _, shot in ipairs(target_shots) do
				if not shot.hit then
					table.insert(parts, string.format("%s 未命中 %d/%s", shot.attacker_name, shot.roll, shot.rate_txt))
				elseif shot.ad_blocked then
					any_hit, any_blocked = true, true
					table.insert(parts, string.format("%s 命中 %d/%s，但被 %s 主动防御抵消", shot.attacker_name, shot.roll, shot.rate_txt, shot.target_name))
				elseif shot.blocked then
					any_hit, any_blocked = true, true
					table.insert(parts, string.format("%s 命中 %d/%s，但攻击力 %d < 护甲 %d，未造成伤害", shot.attacker_name, shot.roll, shot.rate_txt, shot.atk, shot.arm))
				elseif shot.armor_block then
					any_hit, any_blocked = true, true
					local range_note = ""
					if shot.ricochet_pct > 50 then
						range_note = string.format("（距离 %d 超出高效射程，跳弹概率 %d%%）", dist(shot.attacker_from, shot.target_h), shot.ricochet_pct)
					end
					table.insert(parts, string.format("%s 命中 %d/%s，但攻击力 %d = 护甲 %d，被护甲抵挡%s，未造成伤害", shot.attacker_name, shot.roll, shot.rate_txt, shot.atk, shot.arm, range_note))
				elseif shot.xm1176 then
					any_hit, special_kill = true, true
					table.insert(parts, string.format("%s 命中 %d/%s，反工事火箭筒对楼房内目标强制击杀!", shot.attacker_name, shot.roll, shot.rate_txt))
				else
					any_hit = true
					total_dmg += shot.dmg
					local note = ""
					if shot.dmg == 2 then note = if shot.cook_off then "（殉爆！）" else "（重弹！）" end
					table.insert(parts, string.format("%s 命中 %d/%s，造成 %d 点伤害%s", shot.attacker_name, shot.roll, shot.rate_txt, shot.dmg, note))
				end
			end
			if special_kill then
				target.hp = 0
			elseif total_dmg > 0 then
				target.hp -= total_dmg
			end
			local killed = target.hp <= 0
			local target_name = core.name_with_label(target)
			local kills = {}
			local passenger_txt = ""
			if killed and #(target.passengers or {}) > 0 then
				local names = {}
				for _, p in ipairs(target.passengers) do table.insert(names, core.name_with_label(p)) end
				passenger_txt = string.format("，搭载的%s也随之阵亡", table.concat(names, "、"))
			end
			if killed then
				table.insert(kills, target_h)
				local primary = nil
				for _, sh in ipairs(target_shots) do
					if sh.xm1176 then
						primary = sh
						break
					end
				end
				if primary == nil then
					for _, sh in ipairs(target_shots) do
						if sh.hit then
							primary = sh
							break
						end
					end
				end
				if primary ~= nil then
					local cause = if primary.area then "Artillery" else "DirectFire"
					events.note_kill(s, target, { primary.attacker_team, primary.attacker_label, primary.attacker_kind, primary.attacker_from }, cause)
				else
					events.note_kill(s, target, nil, "DirectFire")
				end
				events.remove_unit_in_layer(s, target_h, catalog.is_air(core.kind_of(target)))
				table.insert(parts, string.format("%s 被摧毁%s！", target_name, passenger_txt))
			else
				if total_dmg > 0 or special_kill then
					table.insert(parts, string.format("%s 合计受到 %s 点伤害，剩余血量 %d", target_name,
						if special_kill then "致命" else tostring(total_dmg), target.hp))
				end
				local suppress_stacks = 0
				for _, sh in ipairs(target_shots) do
					if sh.suppress then suppress_stacks += 1 end
				end
				if suppress_stacks > 0 then
					W.add_suppression(target, suppress_stacks)
					table.insert(parts, string.format("受到 %d 层压制", suppress_stacks))
				end
				movement.put_unit(s, target)
			end
			local kill_assigned = false
			for _, sh in ipairs(target_shots) do
				local shot_kill = killed and not kill_assigned and sh.hit and not sh.blocked and not sh.ad_blocked and not sh.armor_block
				if shot_kill then kill_assigned = true end
				local no_damage = not sh.hit or sh.blocked or sh.ad_blocked or sh.armor_block
				ui_push(s, { Fire = {
					team = sh.attacker_team, label = sh.attacker_label, kind = sh.attacker_kind,
					from = sh.attacker_from, target = target_h,
					target_team = sh.target_team, target_label = sh.target_label, target_kind = sh.target_kind,
					aa_mode = sh.attacker_aa_mode, missile_mode = sh.attacker_missile_mode,
					area = sh.area, smoke_shell = false, blast = {},
					hit = sh.hit, blocked = sh.blocked or sh.ad_blocked or sh.armor_block, killed = shot_kill,
					target_hp_before = target_hp_before,
					dmg = if shot_kill then target_hp_before elseif no_damage then 0 else sh.dmg,
					killed_units = if shot_kill then { { hex = target_h, team = sh.target_team, kind = sh.target_kind, label = sh.target_label, hp_before = target_hp_before } } else {},
					damaged_units = {},
				} })
			end
			local message = string.format("⚔ 同时攻击 %s：%s", target_name, table.concat(parts, "；"))
			core.elog(s, message)
			table.insert(outcomes, { message = message, hit = any_hit, blocked = any_blocked, killed = #kills > 0, kills = kills })
		end
	end

	-- 范围压制
	local suppressed_names = {}
	for _, entry in ipairs(area_suppress) do
		local team, attacker_kind, cells = entry[1], entry[2], entry[3]
		for _, h in ipairs(cells) do
			local u = s.units[h]
			if u ~= nil and u.team ~= team and not catalog.is_air(core.kind_of(u))
				and artillery_suppresses(attacker_kind, core.kind_of(u)) then
				local stacks = area_suppression_stacks(s, attacker_kind)
				local su = core.copy_unit(u)
				W.add_suppression(su, stacks)
				s.units[h] = su
				table.insert(suppressed_names, core.name_with_label(u))
			end
		end
	end
	if #suppressed_names > 0 then
		local msg = string.format("💥 同时攻击炮击压制：%s 新回合行动减少", table.concat(suppressed_names, "、"))
		core.elog(s, msg)
		table.insert(outcomes, { message = msg, hit = false, blocked = false, killed = false, kills = {} })
	end
	for _, o in ipairs(empty_area_outcomes) do table.insert(outcomes, o) end
	if #outcomes == 0 then return nil, "同时攻击结算失败：所有目标均已消失" end
	return outcomes
end

return combat
