-- legacy AI 逐字移植（旧 ai/src/legacy.rs）。规则 API 只读复用。
-- 纪律：RNG 逐字（range_i32/range_usize 按旧类型宽度）、units_of/BTreeMap 序、
-- 稳定排序序号装饰、~=、缺键 or {}、action_guard>64 保留。
-- 注：Company 风格（company_update/company_unit_turn/ai_company_deploy/排级采购）
-- 默认 Defender 差分不经过，暂以占位实现（见文末 TODO），其余路径逐字。
local catalog = require("content.catalog")
local core = require("rules.core")
local vision = require("rules.vision")
local weapons = require("rules.weapons")
local combat = require("rules.combat")
local movement = require("rules.movement")
local deployment = require("rules.deployment")
local turn = require("rules.turn")
local supply = require("rules.supply")
local maps = require("content.maps")
local support = require("ai.support")
local U = require("ai.v2.util")

local M = {}

-- 兵种谓词 -----------------------------------------------------------------
local function k(u) return core.kind_of(u) end
local function beh(u) return catalog.behavior_base(k(u)) end
local function beh_k(kind) return catalog.behavior_base(kind) end
local function value(kind) return catalog.stats(kind, "Us").value end
local function attack_cost(kind) return catalog.stats(kind, "Us").attack_cost end
local function needs_deploy(kind) return catalog.rules(kind).primary.needs_setup == true end
local function is_area(kind) return catalog.rules(kind).primary.area_hit ~= nil end
local function is_aa_kind(kind) return catalog.rules(kind).interception ~= nil end
local function is_humvee(kind) return catalog.rules(kind).light_vehicle == true end
local function can_attack(kind) return catalog.attack_for(kind, "Us") > 0 end
local function range_at_night(kind, night)
	local r = catalog.range_for(kind, "Us")
	if night and not catalog.rules(kind).night_vision then return weapons.night_scale(r) end
	return r
end
local function capacity(u) return catalog.stats(k(u), "Us").capacity or 0 end
local function used_weight(u)
	local w = 0
	for _, p in u.passengers or {} do w += catalog.stats(k(p), "Us").cargo_weight or 0 end
	return w
end
local function has_space(u) return capacity(u) > 0 and used_weight(u) < capacity(u) end
local function can_carry(u, other)
	return core.can_load_cargo(k(u), k(other)) and (catalog.stats(k(other), "Us").cargo_weight or 0) <= capacity(u)
end
local function is_squad(kind) return catalog.is_squad(kind.id) end
local function kind_eq(a, b)
	if a.id ~= b.id then return false end
	local la, lb = catalog.squad_loadout(a), catalog.squad_loadout(b)
	if la == nil or lb == nil then return la == lb end
	return la.m == lb.m and la.n == lb.n
end
local function kind_in(arr, kind)
	for _, d in arr do if kind_eq(d, kind) then return true end end
	return false
end
local function kind_count(arr, kind)
	local n = 0
	for _, d in arr do if kind_eq(d, kind) then n += 1 end end
	return n
end
local function bunker_grenade() return catalog.kind("InfantrySquad", { m = "BunkerRocket", n = "UnderbarrelGrenade" }) end
local function extended_gpmg() return catalog.kind("InfantrySquad", { m = "ExtendedRocket", n = "Gpmg" }) end
local function mech_squad() return catalog.kind("MechInfantry", { m = "ExtendedRocket", n = "Gpmg" }) end

-- 集合/几何 -----------------------------------------------------------------
local function mset(s, name)
	local t = {}
	for _, h in s.map[name] or {} do t[h] = true end
	return t
end
local function enemies_of(s, team) return core.units_of(s, core.opponent(team)) end
local function dist(a, b) return U.dist(a, b) end
local function label(h) return U.label(h) end
local function from_offset(c, r) return U.from_offset(c, r) end
local function offset(h) return U.offset(h) end
local function key_lt(a, b)
	for i = 1, math.max(#a, #b) do
		local x, y = a[i], b[i]
		if x == nil then return true end
		if y == nil then return false end
		if x ~= y then return x < y end
	end
	return false
end
local function min_by(arr, keyfn)
	local best, bk = nil, nil
	for _, v in arr do
		local key = keyfn(v)
		if bk == nil or key < bk then bk = key best = v end
	end
	return best
end
local function plan_move(s, u, start, target, avoid) return U.plan_move(s, u, start, target, avoid) end
local function do_move(s, u, path) return movement.move_unit(s, u.pos, path, catalog.is_air(k(u))) end
local function cfg_of(s, team)
	return (s.ai_configs or {})[team] or {
		style = "Defender", recon_units = 1, recon_forward = 6, focus_attacks = 3,
		arty_hit_center = 77, arty_hit_edge = 43, mortar_hit_center = 70,
		retreat_threats = 2, cover_search = 2, defend_radius = 11,
		assault_gap = 15, hq_spread = 1, village_hold = 1,
		platoon_points = 68, platoon_count = 2, arty_platoons = 2,
		recon_per = 1, armor_per = 2, recon_retreat = 2, platoon_retreat = 2, platoon_pattern = 0,
	}
end

-- 防空感知/屋顶 -------------------------------------------------------------
local function enemy_air_present(s, team)
	for _, e in enemies_of(s, team) do if catalog.is_air(k(e)) then return true end end
	return false
end
local function count_aa(s, team)
	local n = 0
	for _, u in core.units_of(s, team) do
		local b = beh(u)
		if b == "AaLauncher" or b == "AaMgv" or b == "AaInfantry" then n += 1 end
	end
	return n
end
local function aa_lost(s, team)
	local prev = (s.aa_count_last or {})[team]
	if prev == nil then return false end
	return count_aa(s, team) < prev
end
local function aa_trigger(s, team) return enemy_air_present(s, team) or aa_lost(s, team) end

local function ai_rooftop_opt(s, team, log)
	local has_vis = false
	for _, e in enemies_of(s, team) do
		if vision.is_unit_visible(s, team, e.pos) then has_vis = true break end
	end
	if not has_vis then return end
	local buildings = mset(s, "buildings")
	for _, h in maps.sorted_hex_keys(s.units) do
		local u = s.units[h]
		if u ~= nil and u.team == team and not u.rooftop then
			local b = beh(u)
			if (b == "AaInfantry" or b == "Atgm" or b == "Javelin") and buildings[h] then
				if not (weapons.is_aa_weapon(u) and not support.aa_may_maneuver(s, team, u)) and u.actions_left >= 1 then
					u.rooftop = true
					u.actions_left -= 1
					log[#log + 1] = string.format("[AI] %s 登上屋顶（更好射击角度，耗 1 行动）", core.name_with_label(u))
				end
			end
		end
	end
end

-- 目标/机动助手 -------------------------------------------------------------
local function nearest_enemy_hex(s, u)
	local e = min_by(enemies_of(s, u.team), function(e) return dist(u.pos, e.pos) end)
	return e and e.pos or nil
end
local function nearest_enemy_dist(s, u)
	local e = min_by(enemies_of(s, u.team), function(e) return dist(u.pos, e.pos) end)
	return e and dist(u.pos, e.pos) or math.maxinteger
end
local function search_objective(s, team)
	for _, h in maps.sorted_hex_keys(s.keypoints) do
		local kp = s.keypoints[h]
		if kp.owner == core.opponent(team) and kp.center then return h end
	end
	local cols = deployment.deploy_zone(s, core.opponent(team))
	if #cols > 0 then
		local col = if team == "Player" then math.min(table.unpack(cols)) else math.max(table.unpack(cols))
		return from_offset(col, s.map.rows // 2)
	end
	return from_offset(s.map.cols // 2, s.map.rows // 2)
end
local function assault_target(s, u)
	local opp = core.opponent(u.team)
	local best, bd = nil, nil
	for _, h in maps.sorted_hex_keys(s.keypoints) do
		local kp = s.keypoints[h]
		if not kp.center and kp.controller == opp then
			local d = dist(u.pos, h)
			if bd == nil or d < bd then bd = d best = h end
		end
	end
	return best
end
local function at_cover(s, u)
	if mset(s, "forests")[u.pos] then return true end
	return catalog.is_foot(k(u)) and mset(s, "buildings")[u.pos]
end
local function nearest_cover(s, u, max_dist)
	local c0, r0 = offset(u.pos)
	local cur = nearest_enemy_hex(s, u)
	local cur_d = cur and dist(u.pos, cur) or nil
	local best, bd = nil, nil
	local buildings, forests = mset(s, "buildings"), mset(s, "forests")
	for dc = -max_dist, max_dist do
		for dr = -max_dist, max_dist do
			local cc, rr = c0 + dc, r0 + dr
			if cc >= 0 and rr >= 0 and cc < s.map.cols and rr < s.map.rows then
				local h = from_offset(cc, rr)
				local d = dist(u.pos, h)
				if d >= 1 and d <= max_dist and core.unit_at(s, h) == nil then
					local cover = if catalog.is_foot(k(u)) then (buildings[h] or forests[h]) else forests[h]
					if cover then
						local ok = true
						if cur ~= nil and cur_d ~= nil and dist(h, cur) > cur_d + 2 then ok = false end
						if ok and (bd == nil or d < bd) then bd = d best = h end
					end
				end
			end
		end
	end
	return best
end
local function evade_target(s, u, heavy)
	local best, bd = nil, nil
	local forests, buildings = mset(s, "forests"), mset(s, "buildings")
	for col = 0, s.map.cols - 1 do
		for row = 0, s.map.rows - 1 do
			local h = from_offset(col, row)
			if h ~= u.pos and core.unit_at(s, h) == nil and not catalog.is_air(k(u)) then
				local conceal = forests[h] or (catalog.is_foot(k(u)) and buildings[h]) or (s.smoke or {})[h] ~= nil
				if conceal and dist(u.pos, h) <= U.movement(u) then
					local d = dist(h, heavy)
					if bd == nil or d > bd then bd = d best = h end
				end
			end
		end
	end
	return best
end
local function choose_move_target(s, u, heavy)
	local enemies = {}
	for _, e in enemies_of(s, u.team) do
		if vision.is_unit_visible(s, u.team, e.pos) then enemies[#enemies + 1] = e end
	end
	local base, bk = nil, nil
	for _, e in enemies do
		local d = dist(u.pos, e.pos)
		local can = weapons.can_target_unit(u, k(e)) and weapons.eff_attack(u) >= weapons.armor(e)
			and (is_area(k(u)) or vision.direct_los_ok(s, u, u.pos, e, e.pos))
		local key = { d, (if can then 0 else 1), -value(k(e)) }
		if bk == nil or key_lt(key, bk) then bk = key base = e end
	end
	local focus = cfg_of(s, u.team).focus_attacks or 2
	if heavy ~= nil then
		local hpos, hits = heavy[1], heavy[2]
		if hits >= focus then
			if weapons.can_target_unit(u, catalog.kind("HeavyTank")) and dist(u.pos, hpos) > combat.eff_range(s, u) then
				return hpos
			end
		elseif dist(u.pos, hpos) <= 11 then
			local ev = evade_target(s, u, hpos)
			if ev ~= nil then return ev end
		end
	end
	local marks = (s.fog_fire_marks or {})[u.team]
	if marks ~= nil then
		local warn, wd = nil, nil
		for h in pairs(marks) do
			local d = dist(u.pos, h)
			if wd == nil or d < wd then wd = d warn = h end
		end
		if warn ~= nil then
			local d_w = dist(u.pos, warn)
			local d_e = base and dist(u.pos, base.pos) or math.maxinteger
			if d_e > d_w and d_w <= 14 then return warn end
		end
	end
	if s.sustain then
		local own, od, opp, opd = nil, nil, nil, nil
		for _, h in maps.sorted_hex_keys(s.keypoints) do
			local kp = s.keypoints[h]
			local d = dist(u.pos, h)
			if kp.owner == u.team and kp.controller ~= u.team and (od == nil or d < od) then od = d own = h end
			if kp.controller == core.opponent(u.team) and (opd == nil or d < opd) then opd = d opp = h end
		end
		if own ~= nil then return own end
		if opp ~= nil then return opp end
	end
	if base ~= nil then return base.pos end
	return search_objective(s, u.team)
end
local function choose_target(s, u, heavy)
	local focus = cfg_of(s, u.team).focus_attacks or 2
	if heavy ~= nil then
		local hpos, hits = heavy[1], heavy[2]
		if hits >= focus and weapons.can_target_unit(u, catalog.kind("HeavyTank")) then
			local e = core.unit_at(s, hpos)
			if e ~= nil and e.team ~= u.team and support.aa_may_attack(s, u.team, u, e)
				and dist(u.pos, hpos) <= combat.eff_range(s, u)
				and vision.is_unit_visible(s, u.team, hpos)
				and vision.direct_los_ok(s, u, u.pos, e, hpos) then
				return hpos
			end
		end
	end
	local best, bk = nil, nil
	local night = core.is_night(s)
	local style = cfg_of(s, u.team).style
	for _, e in enemies_of(s, u.team) do
		if support.aa_may_attack(s, u.team, u, e) then
			local d = dist(u.pos, e.pos)
			if d <= combat.eff_range(s, u) and weapons.eff_attack(u) >= weapons.armor(e)
				and vision.is_unit_visible(s, u.team, e.pos) then
				if (is_area(k(u)) or vision.direct_los_ok(s, u, u.pos, e, e.pos)) and weapons.can_target_unit(u, k(e)) then
					local threat = if dist(e.pos, u.pos) <= weapons.eff_range_at(e, night) and weapons.eff_attack(e) >= weapons.armor(u) then 1 else 0
					local key
					if style == "Blitzer" then key = { 0, -value(k(e)), -threat, d }
					elseif style == "Harasser" then key = { 0, weapons.armor(e), -threat, d }
					else key = { d, 0, -threat, -value(k(e)) } end
					if bk == nil or key_lt(key, bk) then bk = key best = e.pos end
				end
			end
		end
	end
	return best
end

-- 桥梁/炮击 -----------------------------------------------------------------
local function bridge_hexes(s)
	local water, obstacles = mset(s, "water"), mset(s, "obstacles")
	local bridges = {}
	local function land(h)
		local c, r = offset(h)
		return c >= 0 and c < s.map.cols and r >= 0 and r < s.map.rows and not water[h] and not obstacles[h]
	end
	local function row_water_cols(r)
		local v = {}
		for c = 0, s.map.cols - 1 do if water[from_offset(c, r)] then v[#v + 1] = c end end
		return v
	end
	for r = 0, s.map.rows - 1 do
		if #row_water_cols(r) == 0 then
			local up = if r > 0 then row_water_cols(r - 1) else {}
			local down = if r + 1 < s.map.rows then row_water_cols(r + 1) else {}
			if #up > 0 or #down > 0 then
				local union, seen = {}, {}
				for _, c in up do if not seen[c] then seen[c] = true union[#union + 1] = c end end
				for _, c in down do if not seen[c] then seen[c] = true union[#union + 1] = c end end
				table.sort(union)
				if union[#union] - union[1] <= 4 then
					for c = union[1], union[#union] do
						local h = from_offset(c, r)
						if land(h) then bridges[h] = true end
					end
				end
			end
		end
	end
	local function water_at(h) return water[h] == true end
	local function opposite(h)
		local c, r = offset(h)
		return land(h) and ((water_at(from_offset(c, r - 1)) and water_at(from_offset(c, r + 1)))
			or (water_at(from_offset(c + 1, r)) and water_at(from_offset(c - 1, r))))
	end
	local function water_neighbors(h)
		local n = 0
		for _, nb in U.neighbors(h) do if water[nb] then n += 1 end end
		return n
	end
	local opp_set = {}
	for c = 0, s.map.cols - 1 do
		for r = 0, s.map.rows - 1 do
			local h = from_offset(c, r)
			if land(h) and opposite(h) and not bridges[h] then opp_set[h] = true end
		end
	end
	local chain = {}
	for h in pairs(opp_set) do
		for _, nb in U.neighbors(h) do if opp_set[nb] then chain[h] = true break end end
	end
	local extra = {}
	for h in pairs(chain) do
		for _, nb in U.neighbors(h) do
			if land(nb) and water_neighbors(nb) >= 1 and not chain[nb] then extra[nb] = true end
		end
	end
	for h in pairs(chain) do bridges[h] = true end
	for h in pairs(extra) do bridges[h] = true end
	local out = {}
	for _, h in maps.sorted_hex_keys(bridges) do out[#out + 1] = h end
	return out
end
local function blast_score(s, u, center)
	local score = 0.0
	local cells = { center }
	for _, n in U.neighbors(center) do if U.contains(s, n) then cells[#cells + 1] = n end end
	local cfg = cfg_of(s, u.team)
	for _, h in cells do
		local occ = core.unit_at(s, h)
		if occ ~= nil and not catalog.is_air(k(occ)) then
			if not (occ.team ~= u.team and not vision.is_unit_visible(s, u.team, h)) then
				local b = beh(u)
				local crate_rate, rrate
				if b == "MortarSquad" then crate_rate, rrate = 0.6, 0.4
				elseif b == "Mortar" then
					crate_rate = cfg.mortar_hit_center / 100.0
					rrate = math.max(cfg.mortar_hit_center - 30, 20) / 100.0
				elseif b == "Howitzer" and u.missile_mode then crate_rate, rrate = 1.0, 1.0
				else
					crate_rate = cfg.arty_hit_center / 100.0
					rrate = cfg.arty_hit_edge / 100.0
				end
				local rate = if h == center then crate_rate else rrate
				if occ.team == u.team then score -= rate
				elseif weapons.eff_attack(u) >= weapons.armor(occ) then score += rate end
			end
		end
	end
	return score
end
local function choose_artillery_target(s, u)
	local best, bs = nil, nil
	local bridges = bridge_hexes(s)
	local frontier = { u.pos }
	local seen = { [u.pos] = true }
	while #frontier > 0 do
		local h = table.remove(frontier)
		for _, n in U.neighbors(h) do
			if U.contains(s, n) and not seen[n] then
				seen[n] = true
				if dist(u.pos, n) <= combat.eff_range(s, u) then
					frontier[#frontier + 1] = n
					if not (s.air_units[n] ~= nil and s.units[n] == nil) then
						local score = blast_score(s, u, n)
						if score > 0.0 then
							for _, b in bridges do if dist(b, n) <= 2 then score *= 1.8 break end end
							if bs == nil or score > bs then bs = score best = n end
						end
					end
				end
			end
		end
	end
	return best
end

-- 撤退/增援/侦察/防守 -------------------------------------------------------
local function ai_retreat(s, u, threat, log)
	if weapons.is_aa_weapon(u) and not support.aa_may_maneuver(s, u.team, u) then return nil end
	local best, bs = nil, nil
	local forests, buildings = mset(s, "forests"), mset(s, "buildings")
	for col = 0, s.map.cols - 1 do
		for row = 0, s.map.rows - 1 do
			local h = from_offset(col, row)
			if h ~= u.pos and core.unit_at(s, h) == nil and dist(u.pos, h) <= U.movement(u) then
				local cover = forests[h] or (catalog.is_foot(k(u)) and buildings[h]) or (s.smoke or {})[h] ~= nil
				local score = dist(h, threat) * 2 + (if cover then 8 else 0)
				if bs == nil or score > bs then bs = score best = h end
			end
		end
	end
	if best ~= nil then
		local path = plan_move(s, u, u.pos, best, true)
		if #path > 1 then
			local np = do_move(s, u, path)
			if np ~= nil then
				log[#log + 1] = string.format("[AI] %s 撤退 → %s（远离威胁）", core.name_with_label(u), label(np))
				return np
			end
		end
	end
	return nil
end
local function ai_reinforce(s, u, reinforcements, log)
	if weapons.is_aa_weapon(u) and not support.aa_may_maneuver(s, u.team, u) then return nil end
	local target = min_by(reinforcements, function(h) return dist(u.pos, h) end)
	if target == nil or dist(u.pos, target) > 16 then return nil end
	local path = plan_move(s, u, u.pos, target, true)
	if #path <= 1 then return nil end
	local np, err = do_move(s, u, path)
	if np ~= nil then
		log[#log + 1] = string.format("[AI] %s 增援 → %s", core.name_with_label(u), label(np))
		return np
	end
	log[#log + 1] = string.format("[AI] 移动失败: %s", tostring(err))
	return nil
end
local function ai_recon_move(s, u, team, log)
	local target
	local vis = min_by(enemies_of(s, team), function(e)
		return if vision.is_unit_visible(s, team, e.pos) then dist(u.pos, e.pos) else math.maxinteger
	end)
	if vis ~= nil and vision.is_unit_visible(s, team, vis.pos) then
		target = vis.pos
	else
		local kpt, kd = nil, nil
		if s.sustain then
			for _, h in maps.sorted_hex_keys(s.keypoints) do
				local kp = s.keypoints[h]
				if kp.controller == core.opponent(team) then
					local d = dist(u.pos, h)
					if kd == nil or d < kd then kd = d kpt = h end
				end
			end
		end
		if kpt ~= nil then target = kpt
		else
			local zone = deployment.deploy_zone(s, core.opponent(team))
			target = from_offset(zone[#zone // 2 + 1] or 0, s.map.rows // 2)
		end
	end
	local path = plan_move(s, u, u.pos, target, true)
	if #path <= 1 then return nil end
	local cfg = cfg_of(s, team)
	local stop_at = nil
	for _, h in path do if dist(h, target) <= cfg.recon_forward then stop_at = h break end end
	local dest = stop_at or path[#path]
	if dest == u.pos then return nil end
	local sub = {}
	for _, h in path do sub[#sub + 1] = h if h == dest then break end end
	local np, err = do_move(s, u, sub)
	if np ~= nil then
		log[#log + 1] = string.format("[AI] %s 前出侦察 → %s", core.name_with_label(u), label(np))
		return np
	end
	log[#log + 1] = string.format("[AI] 移动失败: %s", tostring(err))
	return nil
end
local function threat_hexes(s, team)
	local v = {}
	for _, e in enemies_of(s, team) do if vision.is_unit_visible(s, team, e.pos) then v[#v + 1] = e.pos end end
	local marks = (s.fog_fire_marks or {})[team]
	if marks ~= nil then for _, h in maps.sorted_hex_keys(marks) do v[#v + 1] = h end end
	return v
end
local function is_reactable(s, u)
	local b = beh(u)
	if b == "Howitzer" or b == "AaInfantry" or b == "AaMgv" or b == "AaLauncher" then return false end
	return not (catalog.is_foot(k(u)) and mset(s, "buildings")[u.pos])
end
local function intercept_spot(s, u, threats)
	local sum = 0
	for _, h in threats do local _, r = offset(h) sum += r end
	local avg = sum // math.max(#threats, 1)
	local lo = math.clamp(avg - 3, 0, s.map.rows - 1)
	local hi = math.clamp(avg + 3, 0, s.map.rows - 1)
	local ucol, urow = offset(u.pos)
	if ucol >= 19 and ucol <= 21 and urow >= lo and urow <= hi then return u.pos end
	local best, bc, bd = nil, nil, nil
	local buildings, obstacles = mset(s, "buildings"), mset(s, "obstacles")
	for col = 19, 21 do
		for row = lo, hi do
			local h = from_offset(col, row)
			if h ~= u.pos and core.unit_at(s, h) == nil then
				local ok
				if catalog.is_air(k(u)) then ok = true
				elseif catalog.is_foot(k(u)) then ok = buildings[h] == true
				else ok = not buildings[h] and not obstacles[h] end
				if ok then
					local d = dist(u.pos, h)
					if bc == nil or col < bc or (col == bc and d < bd) then bc = col bd = d best = h end
				end
			end
		end
	end
	return best
end
local function nearest_fog_fire(s, u)
	local marks = (s.fog_fire_marks or {})[u.team]
	if marks == nil then return nil end
	local best, bd = nil, nil
	for h in pairs(marks) do
		local d = dist(u.pos, h)
		if bd == nil or d < bd then bd = d best = h end
	end
	return best
end
local function at_defense_spot(s, u)
	local col = (offset(u.pos))
	if col < 19 then return false end
	if catalog.is_air(k(u)) then return true end
	if catalog.is_foot(k(u)) then return mset(s, "buildings")[u.pos] == true end
	return not mset(s, "buildings")[u.pos] and not mset(s, "obstacles")[u.pos]
end
local function nearest_defense_spot(s, u)
	local best, bs = nil, nil
	local buildings, forests, obstacles = mset(s, "buildings"), mset(s, "forests"), mset(s, "obstacles")
	for col = 19, s.map.cols - 1 do
		for row = 0, s.map.rows - 1 do
			local h = from_offset(col, row)
			if core.unit_at(s, h) == nil then
				local ok
				if catalog.is_air(k(u)) then ok = true
				elseif catalog.is_foot(k(u)) then ok = buildings[h] or forests[h]
				else ok = not buildings[h] and not obstacles[h] end
				if ok then
					local score = dist(u.pos, h) - (if catalog.is_foot(k(u)) and buildings[h] then 10 else 0)
					if bs == nil or score < bs then bs = score best = h end
				end
			end
		end
	end
	return best
end
local function ai_defend_move(s, pos, log, intercept_budget, heavy)
	local u = core.unit_at(s, pos)
	if u == nil then return nil end
	u = core.copy_unit(u)
	local threats = threat_hexes(s, "Ai")
	if #threats > 0 and intercept_budget[1] > 0 and is_reactable(s, u) then
		local spot = intercept_spot(s, u, threats)
		if spot ~= nil and spot ~= u.pos then
			local path = plan_move(s, u, u.pos, spot, true)
			if #path > 1 then
				local np, err = do_move(s, u, path)
				if np ~= nil then
					intercept_budget[1] -= 1
					log[#log + 1] = string.format("[AI] %s 调往敌袭方向阻击 → %s（威胁源 %s）", core.name_with_label(u), label(np), label(threats[1]))
					return np
				end
				log[#log + 1] = string.format("[AI] 移动失败: %s", tostring(err))
			end
		end
	end
	if at_defense_spot(s, u) then
		local in_building = catalog.is_foot(k(u)) and mset(s, "buildings")[u.pos]
		if not in_building then
			local w = nearest_fog_fire(s, u)
			if w ~= nil and dist(u.pos, w) <= 6 then
				local wc, wr = offset(w)
				local spot = if wc < 19 then from_offset(19, math.clamp(wr, 0, s.map.rows - 1)) else w
				local path = plan_move(s, u, u.pos, spot, true)
				if #path > 1 then
					local np, err = do_move(s, u, path)
					if np ~= nil then
						log[#log + 1] = string.format("[AI] %s 查探迷雾开火点 %s", core.name_with_label(u), label(np))
						return np
					end
					log[#log + 1] = string.format("[AI] 移动失败: %s", tostring(err))
				end
			end
		end
		return nil
	end
	local target = nearest_defense_spot(s, u)
	if target == nil then return nil end
	local path = plan_move(s, u, u.pos, target, false)
	if #path <= 1 then return nil end
	local np, err = do_move(s, u, path)
	if np ~= nil then
		log[#log + 1] = string.format("[AI] %s 进入防守位置 %s", core.name_with_label(u), label(np))
		return np
	end
	log[#log + 1] = string.format("[AI] 移动失败: %s", tostring(err))
	return nil
end
local function try_disperse(s, pos, log)
	local u = core.unit_at(s, pos)
	if u == nil then return nil end
	u = core.copy_unit(u)
	if u.actions_left < 1 or catalog.is_air(k(u)) or not support.air_defense_suppressed(s, u.team) then return nil end
	local anchor = nil
	local ve = min_by(enemies_of(s, u.team), function(e)
		return if vision.is_unit_visible(s, u.team, e.pos) then dist(u.pos, e.pos) else math.maxinteger
	end)
	if ve ~= nil and vision.is_unit_visible(s, u.team, ve.pos) then anchor = ve.pos end
	if anchor == nil then anchor = search_objective(s, u.team) end
	if anchor == nil then return nil end
	local dest = support.dispersion_destination(s, u, anchor, 2)
	if dest == nil then return nil end
	local path = plan_move(s, u, u.pos, dest, true)
	if #path <= 1 then return nil end
	local np = do_move(s, u, path)
	if np ~= nil then
		log[#log + 1] = string.format("[AI] %s 散开 → %s（防空被压制，避免空袭集中）", core.name_with_label(u), label(np))
		return np
	end
	return nil
end
local function ai_move(s, pos, log, heavy)
	local u = core.unit_at(s, pos)
	if u == nil then return nil end
	u = core.copy_unit(u)
	if turn.defense_triggered(s, u.team) then
		local hq = supply.hq_pos(s, u.team)
		if hq == nil then return nil end
		if dist(u.pos, hq) <= combat.eff_range(s, u) or dist(u.pos, hq) <= 2 then return nil end
		local path = plan_move(s, u, u.pos, hq, true)
		if #path <= 1 then return nil end
		local np, err = do_move(s, u, path)
		if np ~= nil then
			log[#log + 1] = string.format("[AI] %s → %s（回防指挥部）", core.name_with_label(u), label(np))
			return np
		end
		log[#log + 1] = string.format("[AI] 移动失败: %s", tostring(err))
		return nil
	end
	if turn.sustain_assault_ready(s, u.team) then
		local target = assault_target(s, u)
		if target == nil then return nil end
		local path = plan_move(s, u, u.pos, target, true)
		if #path <= 1 then return nil end
		local np, err = do_move(s, u, path)
		if np ~= nil then
			log[#log + 1] = string.format("[AI] %s → %s（总攻推进）", core.name_with_label(u), label(np))
			return np
		end
		log[#log + 1] = string.format("[AI] 移动失败: %s", tostring(err))
		return nil
	elseif catalog.is_foot(k(u)) and not at_cover(s, u) and cfg_of(s, u.team).style ~= "Blitzer" then
		local cfg = cfg_of(s, u.team)
		local cover = nearest_cover(s, u, math.min(cfg.cover_search, U.movement(u)))
		if cover ~= nil then
			local path = plan_move(s, u, u.pos, cover, true)
			if #path > 1 then
				local np, err = do_move(s, u, path)
				if np ~= nil then
					log[#log + 1] = string.format("[AI] %s 进入隐蔽地形 %s", core.name_with_label(u), label(np))
					return np
				end
				log[#log + 1] = string.format("[AI] 移动失败: %s", tostring(err))
			end
		end
	end
	local target = choose_move_target(s, u, heavy)
	if target == nil then return nil end
	local path = plan_move(s, u, u.pos, target, true)
	if #path <= 1 then return nil end
	local np, err = do_move(s, u, path)
	if np ~= nil then
		log[#log + 1] = string.format("[AI] %s → %s", core.name_with_label(u), label(np))
		return np
	end
	log[#log + 1] = string.format("[AI] 移动失败: %s", tostring(err))
	return nil
end
local function ai_move_for(s, team, pos, log, intercept_budget, heavy)
	local u = core.unit_at(s, pos)
	if u ~= nil and weapons.is_aa_weapon(u) and not support.aa_may_maneuver(s, team, u) then return nil end
	local moved
	if turn.defense_triggered(s, team) or turn.sustain_assault_ready(s, team) then
		moved = ai_move(s, pos, log, heavy)
	elseif s.level == "VillageDefense" and team == "Ai" then
		moved = ai_defend_move(s, pos, log, intercept_budget, heavy)
	else
		moved = ai_move(s, pos, log, heavy)
	end
	if moved == nil and not turn.defense_triggered(s, team) and not turn.sustain_assault_ready(s, team) then
		return try_disperse(s, pos, log)
	end
	return moved
end

-- 卸载/搭载/齐射/武器切换 ---------------------------------------------------
local function choose_unload_hex(s, u)
	local obstacles = mset(s, "obstacles")
	if catalog.is_air(k(u)) then
		if not obstacles[u.pos] and s.units[u.pos] == nil then return u.pos end
		return nil
	end
	local best, bd = nil, nil
	local water = mset(s, "water")
	for _, n in U.neighbors(u.pos) do
		if U.contains(s, n) and not obstacles[n] and s.units[n] == nil and not water[n] then
			local d = nearest_enemy_dist(s, { pos = n, team = u.team })
			if bd == nil or d < bd then bd = d best = n end
		end
	end
	return best
end
local function company_unload_hex(s, u)
	local best, bs = nil, nil
	local forests, buildings, obstacles, water = mset(s, "forests"), mset(s, "buildings"), mset(s, "obstacles"), mset(s, "water")
	for _, n in U.neighbors(u.pos) do
		if U.contains(s, n) and not obstacles[n] and s.units[n] == nil and not water[n] then
			local cover = forests[n] or buildings[n]
			local score = nearest_enemy_dist(s, { pos = n, team = u.team }) - (if cover then 10 else 0)
			if bs == nil or score < bs then bs = score best = n end
		end
	end
	return best or choose_unload_hex(s, u)
end
local function adjacent_own_infantry(s, u)
	for _, n in U.neighbors(u.pos) do
		local inf = core.unit_at(s, n)
		if inf ~= nil and inf.team == u.team and can_carry(u, inf) then return inf end
	end
	return nil
end
local function count_potential_attackers(s, team, target)
	if not vision.is_unit_visible(s, team, target) then return 0 end
	local n = 0
	local t = core.unit_at(s, target)
	for _, u in core.units_of(s, team) do
		if can_attack(k(u)) and u.actions_left >= attack_cost(k(u)) and weapons.ammo_shown(u) > 0 and t ~= nil then
			if support.aa_may_attack(s, team, u, t) and weapons.can_target_unit(u, k(t)) and weapons.eff_attack(u) >= weapons.armor(t) then
				local d = dist(u.pos, target)
				if d <= combat.eff_range(s, u) then
					if is_area(k(u)) or vision.direct_los_ok(s, u, u.pos, t, target) then n += 1 end
				elseif U.movement(u) > 0 and d - U.movement(u) <= combat.eff_range(s, u) then
					n += 1
				end
			end
		end
	end
	return n
end
local function try_ai_simultaneous_volley(s, team, focus, log)
	local done = {}
	local target = nil
	for _, e in enemies_of(s, team) do
		local b = beh(e)
		if (b == "HeavyTank" or b == "CavalryIfv") and (e.ad_uses or 0) > 0 and vision.is_unit_visible(s, team, e.pos) then
			target = e break
		end
	end
	if target == nil then return done end
	local orders = {}
	for _, u in core.units_of(s, team) do
		if can_attack(k(u)) and u.actions_left >= attack_cost(k(u)) and support.aa_may_attack(s, team, u, target) then
			local ok
			if is_area(k(u)) then ok = weapons.eff_attack(u) >= weapons.armor(target)
			else ok = weapons.can_target_unit(u, k(target)) and weapons.eff_attack(u) >= weapons.armor(target) end
			if ok then
				local order = { attacker = u.pos, target = target.pos, air_first = catalog.is_air(k(u)), aa_mode = u.aa_mode, missile_mode = u.missile_mode }
				if combat.validate_simul_order(s, order) then orders[#orders + 1] = order end
			end
		end
	end
	if #orders < math.max(focus, 2) then return done end
	local outcomes, err = combat.simultaneous_attack(s, orders)
	if outcomes ~= nil then
		for _, o in outcomes do log[#log + 1] = "[AI] " .. o.message end
		for _, o in orders do
			local u = core.unit_at(s, o.attacker)
			if u ~= nil then done[u.label] = true end
		end
	else
		log[#log + 1] = string.format("[AI] 同时攻击失败: %s", tostring(err))
	end
	return done
end
local function auto_switch_weapons(s, team, pos)
	local u = core.unit_at(s, pos)
	if u == nil then return nil, "单位不存在" end
	u = core.copy_unit(u)
	if not weapons.is_dual_weapon(u) and not weapons.has_tertiary(u) then return false end
	local es = enemies_of(s, team)
	local night = core.is_night(s)
	local buildings = mset(s, "buildings")
	local function vis(h) return vision.is_unit_visible(s, team, h) end
	local function heli_in(r)
		for _, e in es do if catalog.is_air(k(e)) and vis(e.pos) and dist(u.pos, e.pos) <= r then return true end end
		return false
	end
	local function veh_in(r)
		for _, e in es do
			if not catalog.is_air(k(e)) and catalog.is_vehicle(k(e)) and weapons.armor(e) >= 2 and vis(e.pos) and dist(u.pos, e.pos) <= r then return true end
		end
		return false
	end
	local function inf_in_building(r)
		for _, e in es do
			if catalog.is_foot(k(e)) and vis(e.pos) and dist(u.pos, e.pos) <= r and buildings[e.pos] then return true end
		end
		return false
	end
	local function heavy_in(r)
		for _, e in es do if vis(e.pos) and dist(u.pos, e.pos) <= r and weapons.armor(e) >= 3 then return true end end
		return false
	end
	local function soft_in(r)
		for _, e in es do
			if not catalog.is_air(k(e)) and weapons.armor(e) < 2 and not is_humvee(k(e)) and vis(e.pos) and dist(u.pos, e.pos) <= r then return true end
		end
		return false
	end
	local want_aa, want_missile = nil, nil
	local b = beh(u)
	if b == "SpecialForces" then
		if veh_in(3) and u.missile_ammo > 0 then want_aa, want_missile = false, true
		elseif soft_in(8) and u.aa_ammo > 0 then want_aa, want_missile = true, nil
		else want_aa, want_missile = false, false end
	elseif is_squad(k(u)) then
		local l = catalog.squad_loadout(k(u))
		local mp, np = catalog.profile("m", l.m), catalog.profile("n", l.n)
		local use_m = false
		if u.missile_ammo > 0 then
			if mp.effects.bunker then use_m = inf_in_building(mp.range)
			elseif mp.effects.recoilless then use_m = veh_in(mp.range) or (u.aa_ammo == 0 and soft_in(mp.range))
			else use_m = veh_in(mp.range) end
		end
		if use_m then want_aa, want_missile = false, true
		elseif u.aa_ammo > 0 and (soft_in(np.range) or (np.effects.machine_gun and heli_in(np.range))) then want_aa, want_missile = true, false
		else want_aa, want_missile = false, false end
	elseif b == "WeaponsSquad" then
		if veh_in(5) and u.missile_ammo > 0 then want_aa, want_missile = false, true
		elseif soft_in(5) and u.deployed and u.aa_ammo > 0 then want_aa, want_missile = true, nil
		else want_aa, want_missile = false, false end
	elseif b == "AaMgv" then
		want_missile = heli_in(8) and u.missile_ammo > 0
	elseif b == "Howitzer" then
		want_missile = heavy_in(20) and u.missile_ammo > 0
	elseif b == "AttackHeli" then
		want_missile = veh_in(9) and u.missile_ammo > 0
	elseif b == "Tank" or b == "HeavyTank" then
		local mg = core.copy_unit(u)
		mg.missile_mode = true
		local mg_range = weapons.eff_range_at(mg, night)
		want_missile = u.missile_ammo > 0 and soft_in(mg_range) and not veh_in(range_at_night(k(u), night))
	end
	u = core.unit_at(s, pos)
	if u == nil then return nil, "单位不存在" end
	local switched = false
	if want_aa ~= nil and u.aa_mode ~= want_aa then
		local _, err = combat.toggle_aa_mode(s, pos)
		if err ~= nil then return nil, err end
		switched = true
	end
	if want_missile ~= nil and u.missile_mode ~= want_missile then
		local _, err = combat.toggle_missile_mode_for(s, pos, catalog.is_air(k(u)))
		if err ~= nil then return nil, err end
		switched = true
	end
	return switched
end

-- 连排（Company）占位：默认 Defender 差分不经过。
local function company_update(s, team) end
local function company_unit_turn(s, team, pos, attacked, heavy, log) return nil end
local function company_plan_from_units(s, team) return { platoons = {} } end

-- 部署/增援 -----------------------------------------------------------------
local function ai_buy_list(s, team, max_total)
	local faction = core.faction_for(s, team)
	local deployed = {}
	local function cost(kind) return deployment.recruit_cost_for(kind, faction) end
	local function points() return (s.recruit_points or {})[team] or 0 end
	for _, kind in { catalog.kind("Tank"), catalog.kind("AaLauncher"), bunker_grenade(), catalog.kind("AttackHeli") } do
		if catalog.is_recruitable(kind) and points() >= cost(kind) and not kind_in(deployed, kind) then
			deployed[#deployed + 1] = kind
		end
	end
	local W = {
		{ catalog.kind("Tank"), 20 }, { catalog.kind("HeavyTank"), 6 }, { catalog.kind("AttackHeli"), 13 },
		{ catalog.kind("Howitzer"), 10 }, { catalog.kind("Mortar"), 8 }, { catalog.kind("Ifv"), 10 },
		{ catalog.kind("Apc"), 8 }, { mech_squad(), 8 }, { catalog.kind("HumveeHmg"), 7 }, { catalog.kind("HumveeTow"), 6 },
		{ catalog.kind("HumveeJavelin"), 5 }, { catalog.kind("AaLauncher"), 8 }, { catalog.kind("Atgm"), 9 },
		{ catalog.kind("Javelin"), 5 }, { catalog.kind("SpecialForces"), 4 }, { extended_gpmg(), 3 },
		{ bunker_grenade(), 9 }, { catalog.kind("Scout"), 12 }, { catalog.kind("AaMgv"), 8 }, { catalog.kind("AaInfantry"), 6 },
		{ catalog.kind("HmgGunner"), 6 }, { catalog.kind("Drone"), 5 },
	}
	while true do
		local pts = points()
		local function max_count(kind)
			local b = beh_k(kind)
			if b == "Tank" or b == "HeavyTank" or b == "AttackHeli" or b == "Howitzer" then return 3 end
			return 4
		end
		local pool = {}
		for _, w in W do
			local kind = w[1]
			if catalog.is_recruitable(kind) and kind_count(deployed, kind) < max_count(kind) and pts >= cost(kind) then
				pool[#pool + 1] = w
			end
		end
		if #pool == 0 then break end
		local total = 0
		for _, p in pool do total += p[2] end
		local r = ops.rng.range_i32(s.rng, 0, total)
		local pick = pool[1][1]
		for _, p in pool do
			r -= p[2]
			if r < 0 then pick = p[1] break end
		end
		deployed[#deployed + 1] = pick
	end
	local truck = catalog.kind("Truck")
	if kind_in(deployed, catalog.kind("Howitzer")) and not kind_in(deployed, truck)
		and catalog.is_recruitable(truck) and points() >= cost(truck) and #deployed < max_total then
		deployed[#deployed + 1] = truck
	end
	return deployed
end
local function ai_pick_recruit_kind(s, team)
	local aa_up = aa_trigger(s, team)
	-- 旧版：ai_configs 缺省时招募偏好用 Balanced（其余参数仍用 AiConfig::default=Defender）
	local style = if (s.ai_configs or {})[team] ~= nil then cfg_of(s, team).style else "Balanced"
	local ids
	if style == "Defender" then
		ids = { { "HmgGunner", 4 }, { "Tank", 26 }, { "HeavyTank", 12 }, { "Howitzer", 16 }, { "AaLauncher", 10 }, { "BunkerGrenade", 8 }, { "Atgm", 8 }, { "Mortar", 6 }, { "AaInfantry", 6 }, { "Ifv", 6 }, { "AttackHeli", 4 }, { "Scout", 3 }, { "Drone", 3 }, { "Javelin", 2 }, { "SpecialForces", 2 }, { "ExtendedGpmg", 2 }, { "AaMgv", 2 } }
	elseif style == "Blitzer" then
		ids = { { "HmgGunner", 4 }, { "AttackHeli", 22 }, { "Scout", 18 }, { "Tank", 18 }, { "Ifv", 12 }, { "BunkerGrenade", 10 }, { "SpecialForces", 6 }, { "Drone", 8 }, { "AaInfantry", 5 }, { "Atgm", 5 }, { "HeavyTank", 4 }, { "Mortar", 3 }, { "Howitzer", 3 }, { "Javelin", 2 }, { "ExtendedGpmg", 2 }, { "AaMgv", 2 }, { "AaLauncher", 2 } }
	elseif style == "Harasser" then
		ids = { { "HmgGunner", 4 }, { "Mortar", 22 }, { "Howitzer", 14 }, { "BunkerGrenade", 14 }, { "Atgm", 12 }, { "Javelin", 8 }, { "Scout", 10 }, { "Drone", 8 }, { "Tank", 8 }, { "AaInfantry", 6 }, { "SpecialForces", 6 }, { "AttackHeli", 6 }, { "Ifv", 5 }, { "AaMgv", 3 }, { "ExtendedGpmg", 3 }, { "HeavyTank", 2 }, { "AaLauncher", 2 } }
	else
		ids = { { "HmgGunner", 4 }, { "Tank", 20 }, { "HeavyTank", 6 }, { "AttackHeli", 13 }, { "Howitzer", 10 }, { "Mortar", 8 }, { "Ifv", 10 }, { "AaLauncher", 8 }, { "Atgm", 9 }, { "Javelin", 5 }, { "SpecialForces", 4 }, { "ExtendedGpmg", 3 }, { "BunkerGrenade", 9 }, { "Scout", 12 }, { "AaMgv", 8 }, { "AaInfantry", 6 }, { "Drone", 5 } }
	end
	local function to_kind(id)
		if id == "BunkerGrenade" then return bunker_grenade() end
		if id == "ExtendedGpmg" then return extended_gpmg() end
		return catalog.kind(id)
	end
	local weights = {}
	for _, w in ids do
		local kind = to_kind(w[1])
		local wt = w[2]
		if aa_up and (w[1] == "AaLauncher" or w[1] == "AaMgv" or w[1] == "AaInfantry" or w[1] == "Drone") then
			wt = wt * 5 // 2
		end
		if catalog.is_recruitable(kind) then weights[#weights + 1] = { kind, wt } end
	end
	if #weights == 0 then
		local all = catalog.recruits()
		if #all == 0 then return nil end
		return catalog.kind(all[ops.rng.range_usize(s.rng, 0, #all) + 1])
	end
	local total = 0
	for _, w in weights do total += w[2] end
	local r = ops.rng.range_i32(s.rng, 0, total)
	if host.debug_ai then
		host.log(string.format("[dbg pick] team=%s style=%s aa_up=%s total=%d r=%d", tostring(team), tostring(style), tostring(aa_up), total, r))
	end
	for _, w in weights do
		r -= w[2]
		if r < 0 then return w[1] end
	end
	return weights[1][1]
end
local function hq_candidates(s, team, kind, broad)
	local candidates = {}
	if broad then
		for _, hx in deployment.deploy_cells(s, team) do candidates[#candidates + 1] = hx end
	else
		local hq = supply.hq_pos(s, team)
		if hq == nil then return nil end
		local hc, hr = offset(hq)
		for dc = -2, 2 do
			for dr = -2, 2 do
				local hx = from_offset(hc + dc, hr + dr)
				if U.contains(s, hx) and dist(hq, hx) <= 2 then candidates[#candidates + 1] = hx end
			end
		end
	end
	local obstacles, water, buildings = mset(s, "obstacles"), mset(s, "water"), mset(s, "buildings")
	local out = {}
	for _, hx in candidates do
		if core.unit_at(s, hx) == nil and not deployment.zone_occupied(s, team, hx) then
			local ok = true
			if not catalog.is_air(kind) then
				if obstacles[hx] or water[hx] then ok = false end
				if buildings[hx] and not catalog.is_foot(kind) then ok = false end
			end
			if ok then out[#out + 1] = hx end
		end
	end
	return out
end
local function ai_reinforce_generic_once(s, team, log, broad)
	local next = (s.ai_recruit_plan or {})[team]
	local kind
	if next ~= nil then kind = catalog.parse_kind(next)
	else
		kind = ai_pick_recruit_kind(s, team)
		if kind == nil then return false end
		s.ai_recruit_plan = s.ai_recruit_plan or {}
		s.ai_recruit_plan[team] = catalog.kind_json(kind)
	end
	local pts = (s.recruit_points or {})[team] or 0
	local faction = core.faction_for(s, team)
	local cost = deployment.recruit_cost_for(kind, faction)
	if pts < cost then
		log[#log + 1] = string.format("[AI] 待招募 %s 还需攒 %d 点（当前 %d）", core.name_for(kind, faction), cost - pts, pts)
		return false
	end
	local candidates = hq_candidates(s, team, kind, broad)
	if candidates == nil then return false end
	if #candidates == 0 then
		log[#log + 1] = "[AI] 部署区/大本营周围无空位，暂缓招募"
		return false
	end
	local pos = candidates[ops.rng.range_usize(s.rng, 0, #candidates) + 1]
	local lbl = deployment.reinforce_unit(s, team, kind, pos)
	if lbl ~= nil then
		log[#log + 1] = string.format("[AI增援] %s %s → %s（通用招募）", lbl, core.name_for(kind, "Us"), label(pos))
		s.ai_recruit_plan[team] = nil
		return true
	end
	return false
end
local function ai_reinforce_generic(s, team, log)
	local broad = (s.recruit_zone_turn or 0) > 0 and s.turn <= s.recruit_zone_turn
	local pts = (s.recruit_points or {})[team] or 0
	local max_buy = if broad then 64 else math.clamp(pts // 25, 3, 12)
	for _ = 1, max_buy do
		if not ai_reinforce_generic_once(s, team, log, broad) then break end
	end
end
local function ai_reinforce_turn(s, team, log)
	-- platoon_recruitment / Company 的排级采购见 TODO；默认走通用。
	ai_reinforce_generic(s, team, log)
end
local function ai_deploy(s, team)
	if s.platoon_recruitment then
		local log = {}
		ai_reinforce_turn(s, team, log)
		return log
	end
	local log = {}
	local deployed = ai_buy_list(s, team, 14)
	local obstacles, buildings = mset(s, "obstacles"), mset(s, "buildings")
	for _, kind in deployed do
		local candidates = {}
		for _, hx in deployment.deploy_cells(s, team) do
			if core.unit_at(s, hx) == nil then
				local ok = true
				if not catalog.is_air(kind) then
					if obstacles[hx] then ok = false end
					if buildings[hx] and not catalog.is_foot(kind) then ok = false end
				end
				if ok then candidates[#candidates + 1] = hx end
			end
		end
		if #candidates > 0 then
			local pos = candidates[ops.rng.range_usize(s.rng, 0, #candidates) + 1]
			local lbl = deployment.deploy_unit(s, team, kind, pos)
			if lbl ~= nil then
				log[#log + 1] = string.format("[AI部署] %s %s → %s", lbl, core.name_for(kind, "Us"), label(pos))
			end
		end
	end
	return log
end

-- 主回合 -------------------------------------------------------------------
local function run_ai_turn(s, team, log)
	if s.test_mode and team == "Ai" then return end
	s.aa_count_last = s.aa_count_last or {}
	s.aa_count_last[team] = count_aa(s, team)
	for _, l in supply.auto_resupply(s, team) do log[#log + 1] = l end
	vision.prune_fog_fire_marks(s)
	s.vis_cache = s.vis_cache or {}
	s.vis_cache[team] = { s.turn, vision.vision(s, team).enemy_units }
	local cfg = cfg_of(s, team)
	ai_rooftop_opt(s, team, log)
	if cfg.style == "Company" then
		local plan = (s.company or {})[team]
		if not (plan ~= nil and #plan.platoons > 0) then
			local p = company_plan_from_units(s, team)
			if #p.platoons > 0 then s.company = s.company or {} s.company[team] = p end
		end
		if not (s.platoon_recruitment and s.sustain) then company_update(s, team) end
	end
	if s.sustain then
		s.sustain_deploying = true
		local before = #log
		ai_reinforce_turn(s, team, log)
		s.sustain_deploying = false
		if s.platoon_recruitment and cfg.style == "Company" then company_update(s, team) end
		if #log > before then log[#log + 1] = string.format("—— %s 回合增援完成 ——", core.team_cn(team)) end
	end
	if s.sustain then
		for _, h in maps.sorted_hex_keys(s.keypoints) do
			local kp = s.keypoints[h]
			if kp.owner == core.opponent(team) and kp.center then
				s.hq_seen = s.hq_seen or {} s.hq_seen[team] = h break
			end
		end
	end
	local defend = turn.defense_triggered(s, team)
	if defend then log[#log + 1] = "[AI] 🛡 敌军逼近指挥部（8 格内），转入全面防御！" end
	local assault = not defend and turn.sustain_assault_ready(s, team)
	if assault then
		log[#log + 1] = string.format("[AI] ⚔ 敌军主力已被歼灭（%d 点），发起总攻！", (s.killed_value or {})[core.opponent(team)] or 0)
	end
	local intercept_budget = { 0 }
	if s.level == "VillageDefense" and team == "Ai" then
		local reactable = 0
		for _, u in core.units_of(s, team) do if is_reactable(s, u) then reactable += 1 end end
		if reactable > 0 then
			intercept_budget[1] = if cfg.village_hold == 0 then reactable else math.clamp(reactable // (cfg.village_hold + 1), 1, 3)
		end
	end
	local heavy_plan = nil
	for _, e in enemies_of(s, team) do
		local b = beh(e)
		if (b == "HeavyTank" or b == "CavalryIfv") and (e.ad_uses or 0) > 0 and vision.is_unit_visible(s, team, e.pos) then
			heavy_plan = { e.pos, count_potential_attackers(s, team, e.pos) }
			break
		end
	end
	local volleyed = try_ai_simultaneous_volley(s, team, cfg.focus_attacks, log)
	if turn.game_over(s) then return end

	local recon_units = {}
	do
		local cand = {}
		for _, u in core.units_of(s, team) do
			if catalog.is_air(k(u)) or (core.vision_of(s, u) >= 6 and not is_aa_kind(k(u))) then
				cand[#cand + 1] = { core.vision_of(s, u), u.label }
			end
		end
		U.stable_sort(cand, function(a, b) return a[1] > b[1] end)
		for i = 1, math.min(#cand, math.max(cfg.recon_units, 1)) do recon_units[cand[i][2]] = true end
	end
	local reinforcements = {}
	local order = {}
	for _, u in core.units_of(s, team) do order[#order + 1] = { value(k(u)), u.pos } end
	U.stable_sort(order, function(a, b) return a[1] > b[1] end)

	for _, entry in order do
		local pos = entry[2]
		local u0 = core.unit_at(s, pos)
		local attacked = volleyed[u0 and u0.label or "?"] == true
		local action_guard = 0
		while true do
			action_guard += 1
			if action_guard > 64 then
				local uu = core.unit_at(s, pos)
				log[#log + 1] = string.format("[AI] %s 动作循环超过上限，结束其行动", uu and core.name_with_label(uu) or "")
				break
			end
			local u = core.unit_at(s, pos)
			if u == nil then break end
			u = core.copy_unit(u)
			if u.actions_left <= 0 then break end
			-- 游击猎手：打了就跑
			if attacked and cfg.style == "Harasser" then
				local threat = min_by(enemies_of(s, team), function(e)
					return if vision.is_unit_visible(s, team, e.pos) then dist(u.pos, e.pos) else math.maxinteger
				end)
				if threat ~= nil and vision.is_unit_visible(s, team, threat.pos) then
					local np = ai_retreat(s, u, threat.pos, log)
					if np ~= nil then
						log[#log + 1] = string.format("[AI] %s 打了就跑 → %s", core.name_with_label(u), label(np))
						pos = np
						continue
					end
				end
				break
			end
			-- 武器自动切换
			local switched, serr = auto_switch_weapons(s, team, pos)
			if switched == true then continue end
			if serr ~= nil then log[#log + 1] = string.format("[AI] 模式切换失败: %s", tostring(serr)) end

			local b = beh(u)
			if b == "Howitzer" or b == "Mortar" or b == "MortarSquad" then
				if needs_deploy(k(u)) and not u.deployed then
					local _, derr = combat.deploy(s, u.pos)
					if derr == nil then log[#log + 1] = string.format("[AI] %s 完成架设", core.name_with_label(u))
					else log[#log + 1] = string.format("[AI] 异常: %s", tostring(derr)) end
					break
				end
				if not attacked and u.actions_left >= attack_cost(k(u)) and u.ammo > 0 then
					local center = choose_artillery_target(s, u)
					if center ~= nil then
						local outcome, aerr = combat.attack(s, u.pos, center)
						if outcome ~= nil then
							attacked = true
							log[#log + 1] = "[AI] " .. outcome.message
							if outcome.killed and turn.game_over(s) then return end
							continue
						else
							log[#log + 1] = string.format("[AI] 异常: %s", tostring(aerr))
							break
						end
					end
				end
				break
			elseif b == "Ifv" or b == "Truck" or b == "TransportHeli" then
				-- 连排卡车守炮
				if cfg.style == "Company" and b == "Truck" then
					local carrying_how = false
					for _, p in u.passengers or {} do if beh(p) == "Howitzer" then carrying_how = true end end
					local how_pos = nil
					for _, x in core.units_of(s, team) do
						if beh(x) == "Howitzer" and dist(u.pos, x.pos) <= 6 then how_pos = x.pos break end
					end
					local threat_dist = math.maxinteger
					for _, e in enemies_of(s, team) do
						if vision.is_unit_visible(s, team, e.pos) then
							threat_dist = math.min(threat_dist, dist(u.pos, e.pos))
						end
					end
					if carrying_how then
						if threat_dist > 7 then
							local p = nil
							for _, pp in u.passengers or {} do if beh(pp) == "Howitzer" then p = pp break end end
							if p ~= nil then
								local dest = choose_unload_hex(s, u)
								if dest ~= nil then
									local _, derr = movement.disembark(s, u.pos, p.label, dest)
									if derr == nil then
										log[#log + 1] = string.format("[AI] %s 卸下 %s 到 %s（后方炮位）", core.name_with_label(u), core.name_with_label(p), label(dest))
										break
									end
								end
							end
						else
							local near = min_by(enemies_of(s, team), function(e) return dist(u.pos, e.pos) end)
							local np = ai_retreat(s, u, near and near.pos or u.pos, log)
							if np ~= nil then pos = np continue end
							break
						end
					else
						local danger = threat_dist <= 6 and how_pos ~= nil and dist(u.pos, how_pos) <= 2
						if danger and how_pos ~= nil then
							if u.pos == how_pos or U.set(U.neighbors(u.pos))[how_pos] then
								local _, berr = movement.board(s, u.pos, how_pos)
								if berr == nil then
									log[#log + 1] = string.format("[AI] %s 装载榴弹炮（威胁转移）", core.name_with_label(u))
									continue
								end
							end
						end
						if how_pos ~= nil then
							if dist(u.pos, how_pos) <= 2 then break end
							local path = plan_move(s, u, u.pos, how_pos, true)
							if #path > 1 then
								local np = do_move(s, u, path)
								if np ~= nil then
									log[#log + 1] = string.format("[AI] %s 守炮 → %s", core.name_with_label(u), label(np))
									pos = np continue
								end
							end
							break
						end
						break
					end
				end
				-- 卡车装载/转运榴弹炮
				if b == "Truck" then
					local carrying_how = false
					for _, p in u.passengers or {} do if beh(p) == "Howitzer" then carrying_how = true end end
					if not carrying_how and has_space(u) then
						local how_h = nil
						for _, n in U.neighbors(u.pos) do
							local x = s.units[n]
							if x ~= nil and x.team == u.team and beh(x) == "Howitzer" then how_h = n break end
						end
						if how_h == nil then
							local x = s.units[u.pos]
							if x ~= nil and x.team == u.team and beh(x) == "Howitzer" then how_h = u.pos end
						end
						if how_h ~= nil then
							local _, berr = movement.board(s, u.pos, how_h)
							if berr == nil then
								log[#log + 1] = string.format("[AI] %s 装载榴弹炮（转运后方）", core.name_with_label(u))
								continue
							end
						end
					end
					if carrying_how then
						local threat = min_by(enemies_of(s, team), function(e) return dist(u.pos, e.pos) end)
						local safe = threat == nil or dist(u.pos, threat.pos) > 7
						if safe then
							local p = nil
							for _, pp in u.passengers or {} do if beh(pp) == "Howitzer" then p = pp break end end
							if p ~= nil then
								local dest = choose_unload_hex(s, u)
								if dest ~= nil then
									local _, derr = movement.disembark(s, u.pos, p.label, dest)
									if derr == nil then
										log[#log + 1] = string.format("[AI] %s 卸下 %s 到 %s（后方炮位）", core.name_with_label(u), core.name_with_label(p), label(dest))
										break
									end
								end
							end
						elseif threat ~= nil then
							local np = ai_retreat(s, u, threat.pos, log)
							if np ~= nil then pos = np continue end
						end
					end
				end
				-- 顺路搭载步兵
				if has_space(u) and nearest_enemy_dist(s, u) > 5 then
					if catalog.is_air(k(u)) then
						local inf = s.units[u.pos]
						if inf ~= nil and inf.team == u.team and catalog.is_infantry(k(inf)) and inf.actions_left > 0 then
							local _, berr = movement.heli_board(s, u.pos)
							if berr == nil then
								log[#log + 1] = string.format("[AI] %s 载入下方 %s", core.name_with_label(u), core.name_with_label(inf))
								continue
							end
						end
					else
						local inf = adjacent_own_infantry(s, u)
						if inf ~= nil then
							local _, berr = movement.board(s, u.pos, inf.pos)
							if berr == nil then
								log[#log + 1] = string.format("[AI] %s 搭载 %s", core.name_with_label(u), core.name_with_label(inf))
								continue
							end
						end
					end
				end
				-- 攻击
				if not attacked and can_attack(k(u)) and u.actions_left >= attack_cost(k(u)) and u.ammo > 0 then
					local target = choose_target(s, u, heavy_plan)
					if target ~= nil then
						local outcome, aerr = combat.attack(s, u.pos, target)
						if outcome ~= nil then
							attacked = true
							log[#log + 1] = "[AI] " .. outcome.message
							if outcome.killed and turn.game_over(s) then return end
							continue
						else
							log[#log + 1] = string.format("[AI] %s", tostring(aerr))
							attacked = true
						end
					end
				end
				-- 放下步兵
				if #(u.passengers or {}) > 0 and nearest_enemy_dist(s, u) <= 5 then
					if catalog.is_air(k(u)) then
						local _, derr = movement.heli_unload(s, u.pos)
						if derr == nil then
							log[#log + 1] = string.format("[AI] %s 放下步兵到正下方 %s", core.name_with_label(u), label(u.pos))
							continue
						end
					else
						local p = (u.passengers or {})[1]
						if p ~= nil then
							local dest = if cfg.style == "Company" then company_unload_hex(s, u) else choose_unload_hex(s, u)
							if dest ~= nil then
								local _, derr = movement.disembark(s, u.pos, p.label, dest)
								if derr == nil then
									log[#log + 1] = string.format("[AI] %s 放下 %s 到 %s", core.name_with_label(u), core.name_with_label(p), label(dest))
									continue
								end
							end
						end
					end
				end
				-- 机动
				local vis_c = {}
				for _, e in enemies_of(s, team) do
					if vision.is_unit_visible(s, team, e.pos) then vis_c[#vis_c + 1] = e.pos end
				end
				if #vis_c > 0 then
					local danger_c, engage_c = false, false
					for _, hp in vis_c do
						local e = core.unit_at(s, hp)
						if e ~= nil then
							if dist(u.pos, hp) <= weapons.eff_range_at(e, core.is_night(s)) and weapons.eff_attack(e) >= weapons.armor(u) then danger_c = true end
							if dist(u.pos, hp) <= combat.eff_range(s, u) and weapons.can_target_unit(u, k(e)) and weapons.eff_attack(u) >= weapons.armor(e) then engage_c = true end
						end
					end
					if danger_c and not engage_c and #vis_c >= cfg.retreat_threats then
						if assault or defend then
							local np = ai_move_for(s, "Ai", pos, log, intercept_budget, heavy_plan)
							if np ~= nil then pos = np else break end
						else
							local threat = min_by(vis_c, function(hp) return dist(u.pos, hp) end) or u.pos
							ai_retreat(s, u, threat, log)
							break
						end
					elseif not engage_c then
						if assault or defend then
							local np = ai_move_for(s, "Ai", pos, log, intercept_budget, heavy_plan)
							if np ~= nil then pos = np else break end
						else
							for _, hp in vis_c do
								local found = false
								for _, r in reinforcements do if r == hp then found = true break end end
								if not found then reinforcements[#reinforcements + 1] = hp end
							end
							log[#log + 1] = string.format("[AI] %s 呼叫援军 @%s", core.name_with_label(u), label(vis_c[1]))
							break
						end
					else
						local np = ai_move_for(s, "Ai", pos, log, intercept_budget, heavy_plan)
						if np ~= nil then pos = np else break end
					end
				else
					local np = ai_reinforce(s, u, reinforcements, log)
					if np ~= nil then pos = np
					else
						local np2 = ai_move_for(s, "Ai", pos, log, intercept_budget, heavy_plan)
						if np2 ~= nil then pos = np2 else break end
					end
				end
			else
				-- 需要架设的非间瞄单位
				if needs_deploy(k(u)) and not is_area(k(u)) and not u.deployed
					and u.actions_left >= 1 and u.ammo > 0 and choose_target(s, u, heavy_plan) ~= nil then
					local _, derr = combat.deploy(s, u.pos)
					if derr == nil then log[#log + 1] = string.format("[AI] %s 完成架设", core.name_with_label(u))
					else log[#log + 1] = string.format("[AI] 异常: %s", tostring(derr)) end
					continue
				end
				if cfg.style == "Company" then
					if company_unit_turn(s, team, pos, attacked, heavy_plan, log) ~= nil then break end
				end
				-- 侦察前出
				if recon_units[u.label] and not assault and not defend then
					if not attacked and u.actions_left >= attack_cost(k(u)) and u.ammo > 0 then
						local close = false
						for _, e in enemies_of(s, team) do
							if vision.is_unit_visible(s, team, e.pos) and dist(u.pos, e.pos) <= 2 then close = true break end
						end
						if close then
							local target = choose_target(s, u, heavy_plan)
							if target ~= nil then
								local outcome, aerr = combat.attack(s, u.pos, target)
								if outcome ~= nil then
									attacked = true
									log[#log + 1] = "[AI] " .. outcome.message
									if outcome.killed and turn.game_over(s) then return end
								else
									log[#log + 1] = string.format("[AI] %s", tostring(aerr))
									attacked = true
								end
							end
						end
					end
					local np = ai_recon_move(s, u, team, log)
					if np ~= nil then pos = np else break end
					continue
				end
				-- 战斗评估
				local vis = {}
				for _, e in enemies_of(s, team) do
					if vision.is_unit_visible(s, team, e.pos) then vis[#vis + 1] = e.pos end
				end
				if #vis > 0 then
					local danger, can_engage = false, false
					for _, hp in vis do
						local e = core.unit_at(s, hp)
						if e ~= nil then
							if dist(u.pos, hp) <= weapons.eff_range_at(e, core.is_night(s)) and weapons.eff_attack(e) >= weapons.armor(u) then danger = true end
							if dist(u.pos, hp) <= combat.eff_range(s, u) and weapons.can_target_unit(u, k(e)) and weapons.eff_attack(u) >= weapons.armor(e) then can_engage = true end
						end
					end
					local allies_near = 0
					for _, a in core.units_of(s, team) do if dist(a.pos, u.pos) <= 8 then allies_near += 1 end end
					local outnumbered = #vis > allies_near
					local retreat_now = danger and not can_engage and #vis >= cfg.retreat_threats
					if can_engage and not (danger and outnumbered) then
						if not attacked and u.actions_left >= attack_cost(k(u)) and u.ammo > 0 then
							local target = choose_target(s, u, heavy_plan)
							if target ~= nil then
								local outcome, aerr = combat.attack(s, u.pos, target)
								if outcome ~= nil then
									attacked = true
									log[#log + 1] = "[AI] " .. outcome.message
									if outcome.killed and turn.game_over(s) then return end
								else
									log[#log + 1] = string.format("[AI] %s", tostring(aerr))
									attacked = true
								end
							end
						end
						local np = ai_move_for(s, "Ai", pos, log, intercept_budget, heavy_plan)
						if np ~= nil then pos = np else break end
					elseif retreat_now then
						if assault or defend then
							local np = ai_move_for(s, "Ai", pos, log, intercept_budget, heavy_plan)
							if np ~= nil then pos = np else break end
						else
							local threat = min_by(vis, function(hp) return dist(u.pos, hp) end) or u.pos
							log[#log + 1] = string.format("[AI] %s 判断不敌，撤退（%s）", core.name_with_label(u), label(threat))
							ai_retreat(s, u, threat, log)
							break
						end
					else
						if assault or defend then
							local np = ai_move_for(s, "Ai", pos, log, intercept_budget, heavy_plan)
							if np ~= nil then pos = np else break end
						else
							for _, hp in vis do
								local found = false
								for _, r in reinforcements do if r == hp then found = true break end end
								if not found then reinforcements[#reinforcements + 1] = hp end
							end
							local near = min_by(vis, function(hp) return dist(u.pos, hp) end)
							log[#log + 1] = string.format("[AI] %s 呼叫援军 @%s", core.name_with_label(u), label(near))
							if danger and #vis >= cfg.retreat_threats then
								local threat = near or u.pos
								local np = ai_retreat(s, u, threat, log)
								if np ~= nil then pos = np else break end
							else
								break
							end
						end
					end
				else
					local np = ai_reinforce(s, u, reinforcements, log)
					if np ~= nil then pos = np
					else
						local np2 = ai_move_for(s, "Ai", pos, log, intercept_budget, heavy_plan)
						if np2 ~= nil then pos = np2 else break end
					end
				end
			end
		end
	end
end

function M.deploy(s, team)
	return ai_deploy(s, team)
end

function M.take_turn(s, team)
	local log = {}
	-- 与玩家同一套规则：回合开始先决定是否呼叫战术支援（旧 lib.rs 前置）。
	for _, l in support.call_support(s, team) do log[#log + 1] = l end
	run_ai_turn(s, team, log)
	return log
end
M.run_ai_turn = run_ai_turn
M.ai_deploy = ai_deploy

return M