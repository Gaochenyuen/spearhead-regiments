-- 部署/招募/增援/撤离/试验模式/战役预置：逐字移植旧版
--   rules/src/game/deployment.rs（全文 1003 行）
--   rules/src/game/scenario.rs（apply_campaign_setup/rebuild_deploy_regions）
--   rules/src/game/turn.rs（start_sustain_multiplayer；finish_deploy 的 begin_turn 为 TODO 桩）
--   rules-protocol/src/queries.rs（deploy_zone/deploy_cells/in_deploy_zone/reinforce_cells/zone_occupied）
--   rules/src/game/decisions.rs（platoon_cells/formation_cells/check_test_cell/check_recruit_terrain）
--   content/src/platoon.rs（discounted/cost/label/size/with_squad_loadout）
-- RNG 调用点（仅 spawn_keypoints，逐字顺序）：
--   range_usize(0..cands.len) → [seen 非空] range_usize(0..n) → [n>=2] range_usize(0..n-1)
-- 语义纪律：Team.cn=玩家/AI（keypoints.team_cn）；cargo_weight/can_load_cargo 美制 quirk；
--   Hex 遍历一律 BTreeMap 序；错误约定 return nil, err（wire {Ok}/{Err} 由分发/测试钩子包装）。
-- 依赖：rules.events.remove_unit_inner（R3a）、rules.supply.hq_pos/enable_sustain（R2）、
--   rules.keypoints（R2）、rules.core（R1/R3a）。

local catalog = require("content.catalog")
local core = require("rules.core")
local maps = require("content.maps")
local supply = require("rules.supply")
local events = require("rules.events")
local keypoints = require("rules.keypoints")

local deployment = {}

-- ---------------------------------------------------------------------------
-- 局部助手
-- ---------------------------------------------------------------------------

local function parse(h: string): (number, number)
	local q, r = h:match("^(-?%d+),(-?%d+)$")
	return tonumber(q), tonumber(r)
end

local function hex_label(h: string): string
	local q, r = parse(h)
	return ops.hex.label(q, r)
end

local function dist(a: string, b: string): number
	local q1, r1 = parse(a)
	local q2, r2 = parse(b)
	return ops.hex.distance(q1, r1, q2, r2)
end

local function set_of(arr: { string }?): { [string]: boolean }
	local t = {}
	for _, k in arr or {} do
		t[k] = true
	end
	return t
end

local function map_contains(s: any, h: string): boolean
	local q, r = parse(h)
	local c, row = ops.hex.to_offset(q, r)
	return c >= 0 and c < s.map.cols and row >= 0 and row < s.map.rows
end

local function offset_col(h: string): number
	local q, r = parse(h)
	local c, _ = ops.hex.to_offset(q, r)
	return c
end

-- f64 → f32 → f64（set_equipment_scheme 的旧版 f32 运算语义）
local function f32(x: number): number
	return (string.unpack("f", string.pack("f", x)))
end

local function ui_push(s: any, ev: any)
	if s.ui_events == nil then
		s.ui_events = {}
	end
	table.insert(s.ui_events, ev)
end

-- 旧 record_unit_state：非移动/开火动作的表现事件
local function record_unit_state(s: any, team: string, label: string, kind: any, pos: string, before: boolean, after: boolean, deployed: any)
	ui_push(s, { UnitState = {
		team = team,
		label = label,
		kind = catalog.kind_json(kind),
		pos = pos,
		air = catalog.is_air(kind),
		before = before,
		after = after,
		deployed = deployed,
	} })
end

-- 初始搭载日志后缀（cargo_suffix；kind.name() 一律美制名）
local function cargo_suffix(cargo: { any }): string
	if #cargo == 0 then
		return ""
	end
	local names = {}
	for _, k in cargo do
		table.insert(names, core.name_for(k, "Us"))
	end
	return "（载：" .. table.concat(names, "、") .. "）"
end

local function parse_kinds(arr: any): { any }
	local out = {}
	for i, k in arr or {} do
		out[i] = catalog.parse_kind(k)
	end
	return out
end

-- ---------------------------------------------------------------------------
-- 区域/地形助手（queries.rs + decisions.rs）
-- ---------------------------------------------------------------------------

local function is_campaign(s: any): boolean
	local c = s.custom
	return c ~= nil and c.campaign == true
end

-- 战役地图绘制的部署格（player_cells/ai_cells；空则 nil）
local function campaign_cells(s: any, team: string): { any }?
	local c = s.custom
	local cells = if team == "Player" then c.player_cells else c.ai_cells
	if cells ~= nil and #cells > 0 then
		return cells
	end
	return nil
end

-- 大本营 hq 当前是否仍由 team 控制（hq_controlled_by）
local function hq_controlled_by(s: any, hq: string, team: string): boolean
	local kp = (s.keypoints or {})[hq]
	return kp ~= nil and kp.center == true and kp.controller == team
end

-- 部署区当前是否可用（DeployRegion::is_available）
local function region_available(s: any, r: any, team: string): boolean
	if r.hq ~= nil then
		return hq_controlled_by(s, r.hq, team)
	end
	return s.turn <= 1 -- isolated_deploy_active
end

function deployment.deploy_cells(s: any, team: string): { string }
	if is_campaign(s) then
		local regions = (s.deploy_regions or {})[team]
		if regions ~= nil and #regions > 0 then
			local v = {}
			for _, r in regions do
				if region_available(s, r, team) then
					for _, h in r.cells do
						table.insert(v, h)
					end
				end
			end
			return v
		end
		local cells = campaign_cells(s, team)
		if cells ~= nil then
			local v = {}
			for _, p in cells do
				table.insert(v, maps.axial_key(p[1], p[2]))
			end
			return v
		end
	end
	local v = {}
	for _, col in deployment.deploy_zone(s, team) do
		for row = 0, s.map.rows - 1 do
			table.insert(v, maps.axial_key(col, row))
		end
	end
	return v
end

function deployment.deploy_zone(s: any, team: string): { number }
	if s.level == "Custom" then
		local c = s.custom
		if c ~= nil and c.campaign == true then
			local regions = (s.deploy_regions or {})[team]
			if regions ~= nil and #regions > 0 then
				local cols = {}
				for _, h in deployment.deploy_cells(s, team) do
					table.insert(cols, offset_col(h))
				end
				table.sort(cols)
				local out = {}
				for _, col in cols do
					if out[#out] ~= col then
						table.insert(out, col)
					end
				end
				return out
			end
			local cells = campaign_cells(s, team)
			if cells ~= nil then
				local cols = {}
				for _, p in cells do
					table.insert(cols, p[1])
				end
				table.sort(cols)
				local out = {}
				for _, col in cols do
					if out[#out] ~= col then
						table.insert(out, col)
					end
				end
				return out
			end
		end
		if c == nil then
			return {}
		end
		return if team == "Player" then (c.player_cols or {}) else (c.ai_cols or {})
	end
	-- 内置关卡
	if team == "Player" then
		return { 0, 1, 2, 3 }
	end
	local out = {}
	if s.level == "OpenField" then
		for col = s.map.cols - 4, s.map.cols - 1 do
			table.insert(out, col)
		end
	elseif s.level == "VillageDefense" then
		for col = 19, s.map.cols - 1 do
			table.insert(out, col)
		end
	end
	return out
end

function deployment.in_deploy_zone(s: any, team: string, pos: string): boolean
	if is_campaign(s) then
		local regions = (s.deploy_regions or {})[team]
		if regions ~= nil and #regions > 0 then
			for _, r in regions do
				if region_available(s, r, team) then
					for _, h in r.cells do
						if h == pos then
							return true
						end
					end
				end
			end
			return false
		end
		local cells = campaign_cells(s, team)
		if cells ~= nil then
			local q, r = parse(pos)
			local col, row = ops.hex.to_offset(q, r)
			for _, p in cells do
				if p[1] == col and p[2] == row then
					return true
				end
			end
			return false
		end
	end
	local col = offset_col(pos)
	for _, c in deployment.deploy_zone(s, team) do
		if c == col then
			return true
		end
	end
	return false
end

function deployment.reinforce_cells(s: any, team: string): { string }
	if is_campaign(s) then
		return deployment.deploy_cells(s, team)
	end
	local hq = supply.hq_pos(s, team)
	if hq == nil then
		return {}
	end
	local hq_q, hq_r = parse(hq)
	local hc, hr = ops.hex.to_offset(hq_q, hq_r)
	local v = {}
	for dc = -2, 2 do
		for dr = -2, 2 do
			local h = maps.axial_key(hc + dc, hr + dr)
			if dist(hq, h) <= 2 and map_contains(s, h) then
				table.insert(v, h)
			end
		end
	end
	return v
end

-- 距任一敌方地面单位 ≤5 格（只统计地面层；空中不"占领"）
function deployment.zone_occupied(s: any, team: string, h: string): boolean
	for _, e in s.units do
		if e.team ~= team and not catalog.is_air(core.kind_of(e)) and dist(e.pos, h) <= 5 then
			return true
		end
	end
	return false
end

-- 招募地形校验：返回 err 或 nil（check_recruit_terrain）
function deployment.check_recruit_terrain(s: any, kind: any, pos: string): string?
	if catalog.is_air(kind) then
		return nil
	end
	local m = s.map
	if set_of(m.obstacles)[pos] then
		return "岩石上不能部署地面单位"
	end
	if set_of(m.water)[pos] then
		return "水域上不能部署地面单位"
	end
	if set_of(m.buildings)[pos] and not catalog.is_foot(kind) then
		return "车辆不能部署在楼房内"
	end
	return nil
end

-- 沙盘放置校验（check_test_cell）
function deployment.check_test_cell(s: any, kind: any, pos: string): string?
	if catalog.is_air(kind) then
		if s.air_units[pos] ~= nil then
			return "该格已有空中单位"
		end
	else
		if s.units[pos] ~= nil then
			return "该格已有地面单位"
		end
	end
	if not map_contains(s, pos) then
		return "超出地图"
	end
	return deployment.check_recruit_terrain(s, kind, pos)
end

-- 整排可放置格集合（platoon_cells；BTreeSet → 排序数组）
function deployment.platoon_cells(s: any, team: string): { string }
	local initial = s.deploying or (s.recruit_zone_turn > 0 and s.turn <= s.recruit_zone_turn)
	local cells
	if initial or (s.recruit_zone_turn > 0 and supply.hq_pos(s, team) == nil) then
		cells = deployment.deploy_cells(s, team)
	else
		cells = deployment.reinforce_cells(s, team)
	end
	local block_near_enemy = not s.deploying and (not initial or is_campaign(s))
	local set = {}
	for _, h in cells do
		if map_contains(s, h) and core.unit_at(s, h) == nil
			and not (block_near_enemy and deployment.zone_occupied(s, team, h))
		then
			set[h] = true
		end
	end
	return maps.sorted_hex_keys(set)
end

-- 放置前确定全部落点（formation_cells）；空间不足返回 nil。
-- zone 为格集合（nil = 沙盘模式，只查兵种地形）。cells 按放置序，邻格按 Hex::neighbors 序。
function deployment.formation_cells(s: any, p: any, anchor: string, zone: any): { string }?
	local cells = {}
	local cellset = {}
	for _, g in p.groups do
		local gk = catalog.parse_kind(g.kind)
		local function legal(h: string): boolean
			if zone ~= nil then
				return zone[h] == true and deployment.check_recruit_terrain(s, gk, h) == nil
			end
			return deployment.check_test_cell(s, gk, h) == nil
		end
		for _ = 1, g.count do
			local pos
			if #cells == 0 then
				if not legal(anchor) then
					return nil
				end
				pos = anchor
			else
				for _, c in cells do
					local cq, cr = parse(c)
					for _, n in ops.hex.neighbors(cq, cr) do
						if not cellset[n] and legal(n) then
							pos = n
							break
						end
					end
					if pos ~= nil then
						break
					end
				end
				if pos == nil then
					return nil
				end
			end
			table.insert(cells, pos)
			cellset[pos] = true
		end
	end
	return cells
end

-- ---------------------------------------------------------------------------
-- 费用（unit.rs loaded_recruit_cost_for / platoon.rs discounted）
-- ---------------------------------------------------------------------------

-- recruit_cost_for：stats(faction).recruit_cost + 步兵班武器加价
function deployment.recruit_cost_for(k: any, faction: string): number
	local base = catalog.stats(k, faction).recruit_cost
	local l = catalog.squad_loadout(k)
	if l ~= nil then
		base += catalog.profile("m", l.m).surcharge + catalog.profile("n", l.n).surcharge
	end
	return base
end

-- 「载具 + 初始搭载」总费用与合法性（loaded_recruit_cost_for）
function deployment.loaded_recruit_cost_for(k: any, faction: string, cargo: { any }): (number?, string?)
	if not catalog.is_recruitable(k) then
		return nil, "该兵种或载员未开放招募"
	end
	for _, c in cargo do
		if not catalog.is_recruitable(c) then
			return nil, "该兵种或载员未开放招募"
		end
	end
	local name = core.name_for(k, faction)
	if #cargo == 0 then
		return deployment.recruit_cost_for(k, faction), nil
	end
	local capacity = catalog.stats(k, faction).capacity
	if capacity == 0 then
		return nil, name .. " 不是运输单位，不能携带初始搭载"
	end
	local used = 0
	for _, c in cargo do
		if not core.can_load_cargo(k, c) then
			return nil, name .. " 不能搭载 " .. core.name_for(c, faction)
		end
		used += catalog.stats(c, "Us").cargo_weight
	end
	if used > capacity then
		return nil, string.format("%s 初始搭载超出载重（%d > %d）", name, used, capacity)
	end
	local total = deployment.recruit_cost_for(k, faction)
	for _, c in cargo do
		total += deployment.recruit_cost_for(c, faction)
	end
	return total, nil
end

-- 撤退返还：招募费用 × 当前 HP / 总 HP（四舍五入），搭载单位一并折算
function deployment.retreat_refund(u: any): number
	local k = core.kind_of(u)
	local max_hp = math.max(catalog.max_hp(k, u.faction or "Us"), 1)
	local hp = math.max(0, math.min(u.hp, max_hp))
	local cost = u.paid_recruit_cost or core.recruit_cost(u)
	local own = (cost * hp + max_hp // 2) // max_hp
	for _, p in u.passengers or {} do
		own += deployment.retreat_refund(p)
	end
	return own
end

-- ---------------------------------------------------------------------------
-- 整排招募（deployment.rs buy_platoon 系列 + platoon.rs）
-- ---------------------------------------------------------------------------

local function discounted(total: number): number
	return (total * 7 + 9) // 10
end

local function formations(s: any, team: string): { any }
	local f = core.faction_for(s, team)
	return s.platoons[if f == "Ru" then "ru" else "us"] or {}
end

local function formation_index(s: any, team: string, kind: any): number?
	for i, p in formations(s, team) do
		local g = p.groups[1]
		if g ~= nil and catalog.parse_kind(g.kind).id == kind.id then
			return i - 1 -- 0 基（wire usize）
		end
	end
	return nil
end

local function platoon_size(p: any): number
	local n = 0
	for _, g in p.groups do
		n += g.count
	end
	return n
end

local function platoon_cost(p: any, faction: string): number
	local total = 0
	for _, g in p.groups do
		local c = deployment.recruit_cost_for(catalog.parse_kind(g.kind), faction)
		for _, ck in g.cargo or {} do
			c += deployment.recruit_cost_for(catalog.parse_kind(ck), faction)
		end
		total += c * g.count
	end
	return discounted(total)
end

local function platoon_label(p: any, faction: string): string
	if p.variant ~= nil then
		return p.name .. "（" .. core.name_for(catalog.parse_kind(p.variant), faction) .. "）"
	end
	return p.name
end

local function has_configurable_squad(p: any): boolean
	for _, g in p.groups do
		if catalog.is_squad(catalog.parse_kind(g.kind).id) then
			return true
		end
		for _, ck in g.cargo or {} do
			if catalog.is_squad(catalog.parse_kind(ck).id) then
				return true
			end
		end
	end
	return false
end

local function with_squad_loadout(p: any, loadout: any): any
	local out = { name = p.name, variant = p.variant, groups = {} }
	for i, g in p.groups do
		local gk = catalog.with_loadout(catalog.parse_kind(g.kind), loadout)
		local cargo = {}
		for j, ck in g.cargo or {} do
			cargo[j] = catalog.kind_json(catalog.with_loadout(catalog.parse_kind(ck), loadout))
		end
		out.groups[i] = { count = g.count, kind = catalog.kind_json(gk), cargo = cargo }
	end
	return out
end

local function place_platoon(s: any, team: string, kind: any, pos: string, cargo: { any }): (string?, string?)
	if #cargo > 0 then
		return nil, "整排使用编制内的载员"
	end
	local index = formation_index(s, team, kind)
	if index == nil then
		return nil, "该兵种没有独立的排编制"
	end
	local labels, err = deployment.buy_platoon(s, team, index, pos)
	if err ~= nil then
		return nil, err
	end
	return labels[1], nil
end

function deployment.buy_platoon(s: any, team: string, index: number, anchor: string): ({ string }?, string?)
	return deployment.buy_platoon_with_loadout(s, team, index, anchor, nil)
end

function deployment.buy_platoon_with_loadout(s: any, team: string, index: number, anchor: string, loadout: any): ({ string }?, string?)
	if not s.test_mode
		and (not s.platoon_recruitment
			or not (s.deploying
				or s.sustain
				or (s.recruit_zone_turn > 0
					and (s.turn <= s.recruit_zone_turn or supply.hq_pos(s, team) == nil))))
	then
		return nil, "当前未开放整排招募"
	end
	local faction = core.faction_for(s, team)
	local base_p = formations(s, team)[index + 1]
	if base_p == nil then
		return nil, "该阵营没有此排编制"
	end
	local p = base_p
	if loadout ~= nil and has_configurable_squad(base_p) then
		p = with_squad_loadout(base_p, loadout)
	end
	local total = if s.test_mode then 0 else platoon_cost(p, faction)
	local points = s.recruit_points[team] or 0
	if points < total then
		return nil, string.format("整排需要 %d 点，剩余 %d 点", total, points)
	end
	local zone = nil
	if not s.test_mode then
		zone = set_of(deployment.platoon_cells(s, team))
	end
	local cells = deployment.formation_cells(s, p, anchor, zone)
	if cells == nil then
		return nil, string.format("此处无法放置整排，需要 %d 个相连的合法格", platoon_size(p))
	end
	local exhausted = not s.test_mode
		and not s.deploying
		and not (s.recruit_zone_turn > 0 and s.turn <= s.recruit_zone_turn)
	local labels = {}
	local subtotal = 0
	for _, g in p.groups do
		local gk = catalog.parse_kind(g.kind)
		local gcargo = parse_kinds(g.cargo)
		for _ = 1, g.count do
			local pos = cells[#labels + 1]
			local label = core.next_label(s, team)
			core.spawn_with_cargo(s, gk, team, pos, label, gcargo)
			if not s.test_mode then
				local unit = if catalog.is_air(gk) then s.air_units[pos] else s.units[pos]
				local function allocate(u: any)
					local prior = discounted(subtotal)
					subtotal += core.recruit_cost(u)
					u.paid_recruit_cost = discounted(subtotal) - prior
				end
				allocate(unit)
				for _, passenger in unit.passengers do
					allocate(passenger)
				end
				if exhausted then
					unit.actions_left = 0
					record_unit_state(s, team, label, gk, pos, false, true, nil)
				end
			end
			table.insert(labels, label)
		end
	end
	if not s.test_mode then
		s.recruit_points[team] = points - total
		if s.deploying then
			if s.deployed_platoons == nil then
				s.deployed_platoons = {}
			end
			table.insert(s.deployed_platoons, cells)
		end
	end
	core.elog(s, string.format("%s %s @%s（%d 点）",
		keypoints.team_cn(team), platoon_label(p, faction), hex_label(anchor), total))
	return labels, nil
end

-- ---------------------------------------------------------------------------
-- 部署/招募/增援（deployment.rs）
-- ---------------------------------------------------------------------------

function deployment.deploy_unit(s: any, team: string, kind: any, pos: string): (string?, string?)
	return deployment.deploy_unit_with_cargo(s, team, kind, pos, {})
end

function deployment.deploy_unit_with_cargo(s: any, team: string, kind: any, pos: string, cargo: { any }): (string?, string?)
	if not s.deploying then
		return nil, "当前不在部署阶段"
	end
	if s.platoon_recruitment then
		return place_platoon(s, team, kind, pos, cargo)
	end
	local faction = core.faction_for(s, team)
	local total, err = deployment.loaded_recruit_cost_for(kind, faction, cargo)
	if err ~= nil then
		return nil, err
	end
	local pts = s.recruit_points[team] or 0
	if total > pts then
		return nil, string.format("招募点数不足（%s 需要 %d 点，剩余 %d）",
			core.name_for(kind, core.faction_for(s, team)), total, pts)
	end
	if core.unit_at(s, pos) ~= nil then
		return nil, "该格已有单位"
	end
	if not map_contains(s, pos) then
		return nil, "超出地图"
	end
	if not deployment.in_deploy_zone(s, team, pos) then
		return nil, "只能在己方出发区域部署"
	end
	err = deployment.check_recruit_terrain(s, kind, pos)
	if err ~= nil then
		return nil, err
	end
	s.recruit_points[team] = pts - total
	local label = core.next_label(s, team)
	core.spawn_with_cargo(s, kind, team, pos, label, cargo)
	core.elog(s, string.format("部署 %s %s %s @%s%s（%d 点）",
		keypoints.team_cn(team), label, core.name_for(kind, core.faction_for(s, team)),
		hex_label(pos), cargo_suffix(cargo), total))
	return label, nil
end

local function reinforce_unit_impl(s: any, team: string, kind: any, pos: string, require_deploying: boolean, cargo: { any }): (string?, string?)
	if not s.sustain then
		return nil, "当前未启用可持续部署模式"
	end
	if require_deploying and not s.sustain_deploying then
		return nil, "当前不在追加部署阶段（对局中按 d 进入）"
	end
	if s.platoon_recruitment then
		return place_platoon(s, team, kind, pos, cargo)
	end
	local faction = core.faction_for(s, team)
	local total, err = deployment.loaded_recruit_cost_for(kind, faction, cargo)
	if err ~= nil then
		return nil, err
	end
	local pts = s.recruit_points[team] or 0
	if total > pts then
		return nil, string.format("部署点数不足（%s 需要 %d 点，剩余 %d）",
			core.name_for(kind, core.faction_for(s, team)), total, pts)
	end
	if core.unit_at(s, pos) ~= nil then
		return nil, "该格已有单位"
	end
	if not map_contains(s, pos) then
		return nil, "超出地图"
	end
	if is_campaign(s) then
		if not deployment.in_deploy_zone(s, team, pos) then
			return nil, "只能部署在本方当前可用的可部署区域（连接大本营的区域长期可用；不连接大本营的孤立区域仅第 1 回合可用）"
		end
	else
		local hq = supply.hq_pos(s, team)
		if hq == nil then
			return nil, "本方指挥部不存在"
		end
		if dist(hq, pos) > 2 then
			return nil, string.format("只能部署在指挥部（%s）周围 2 格范围内（目标距离 %d 格）",
				hex_label(hq), dist(hq, pos))
		end
	end
	if deployment.zone_occupied(s, team, pos) then
		return nil, string.format("%s 距敌方地面单位 ≤5 格，不可部署", hex_label(pos))
	end
	err = deployment.check_recruit_terrain(s, kind, pos)
	if err ~= nil then
		return nil, err
	end
	s.recruit_points[team] = pts - total
	local label = core.next_label(s, team)
	core.spawn_with_cargo(s, kind, team, pos, label, cargo)
	-- 追加部署的单位本回合不可行动（到下回合才可行动）
	local u = core.unit_at(s, pos)
	if u ~= nil then
		u.actions_left = 0
	end
	core.elog(s, string.format("🛠 增援部署 %s %s %s @%s%s（本回合不可行动，%d 点）",
		keypoints.team_cn(team), label, core.name_for(kind, faction),
		hex_label(pos), cargo_suffix(cargo), total))
	record_unit_state(s, team, label, kind, pos, false, true, nil)
	return label, nil
end

function deployment.reinforce_unit(s: any, team: string, kind: any, pos: string): (string?, string?)
	return reinforce_unit_impl(s, team, kind, pos, true, {})
end

function deployment.reinforce_unit_with_cargo(s: any, team: string, kind: any, pos: string, cargo: { any }): (string?, string?)
	return reinforce_unit_impl(s, team, kind, pos, true, cargo)
end

function deployment.reinforce_unit_now(s: any, team: string, kind: any, pos: string): (string?, string?)
	return reinforce_unit_impl(s, team, kind, pos, false, {})
end

function deployment.reinforce_unit_now_with_cargo(s: any, team: string, kind: any, pos: string, cargo: { any }): (string?, string?)
	return reinforce_unit_impl(s, team, kind, pos, false, cargo)
end

-- 出发区域招募（首个招募回合 / 没有大本营时使用）
local function recruit_in_deploy_zone(s: any, team: string, kind: any, pos: string, cargo: { any }): (string?, string?)
	local faction = core.faction_for(s, team)
	local total, err = deployment.loaded_recruit_cost_for(kind, faction, cargo)
	if err ~= nil then
		return nil, err
	end
	local pts = s.recruit_points[team] or 0
	if total > pts then
		return nil, string.format("招募点数不足（%s 需要 %d 点，剩余 %d）",
			core.name_for(kind, core.faction_for(s, team)), total, pts)
	end
	if core.unit_at(s, pos) ~= nil then
		return nil, "该格已有单位"
	end
	if not map_contains(s, pos) then
		return nil, "超出地图"
	end
	if not deployment.in_deploy_zone(s, team, pos) then
		if is_campaign(s) then
			return nil, "只能在本方当前可用的可部署区域招募（连接大本营的区域长期可用；不连接大本营的孤立区域仅第 1 回合可用）"
		end
		local cols = {}
		for _, c in deployment.deploy_zone(s, team) do
			table.insert(cols, tostring(c + 1))
		end
		return nil, string.format("只能在本方出发区域招募（其他地图为 %s 列）", table.concat(cols, ","))
	end
	if is_campaign(s) and deployment.zone_occupied(s, team, pos) then
		return nil, string.format("%s 距敌方地面单位 ≤5 格，不可部署", hex_label(pos))
	end
	err = deployment.check_recruit_terrain(s, kind, pos)
	if err ~= nil then
		return nil, err
	end
	s.recruit_points[team] = pts - total
	local label = core.next_label(s, team)
	core.spawn_with_cargo(s, kind, team, pos, label, cargo)
	core.elog(s, string.format("🛠 招募 %s %s %s @%s%s（%d 点）",
		keypoints.team_cn(team), label, core.name_for(kind, faction),
		hex_label(pos), cargo_suffix(cargo), total))
	return label, nil
end

function deployment.recruit_unit(s: any, team: string, kind: any, pos: string): (string?, string?)
	return deployment.recruit_unit_with_cargo(s, team, kind, pos, {})
end

function deployment.recruit_unit_with_cargo(s: any, team: string, kind: any, pos: string, cargo: { any }): (string?, string?)
	if s.recruit_zone_turn <= 0 then
		return nil, "当前对局未启用招募模式（本局为预置部队开局）"
	end
	if s.platoon_recruitment then
		if s.turn > s.recruit_zone_turn and supply.hq_pos(s, team) ~= nil and not s.sustain then
			return nil, "当前未启用可持续部署模式"
		end
		return place_platoon(s, team, kind, pos, cargo)
	end
	if s.turn <= s.recruit_zone_turn then
		return recruit_in_deploy_zone(s, team, kind, pos, cargo)
	end
	if supply.hq_pos(s, team) ~= nil then
		return deployment.reinforce_unit_now_with_cargo(s, team, kind, pos, cargo)
	end
	return recruit_in_deploy_zone(s, team, kind, pos, cargo)
end

function deployment.undeploy_unit(s: any, team: string, pos: string): (number?, string?)
	if not s.deploying then
		return nil, "当前不在部署阶段"
	end
	local u = core.unit_at(s, pos)
	if u == nil then
		return nil, "该格没有单位"
	end
	if u.team ~= team then
		return nil, "不能撤销对方单位"
	end
	local name = core.name_with_label(u)
	-- 整排撤销：swap_remove 保持旧 Vec 顺序语义
	local cells = { pos }
	for i, group in s.deployed_platoons or {} do
		local found = false
		for _, h in group do
			if h == pos then
				found = true
				break
			end
		end
		if found then
			cells = group
			local n = #s.deployed_platoons
			s.deployed_platoons[i] = s.deployed_platoons[n]
			s.deployed_platoons[n] = nil
			break
		end
	end
	local refund = 0
	for _, h in cells do
		local member = core.unit_at(s, h)
		if member ~= nil then
			refund += member.paid_recruit_cost or core.recruit_cost(member)
			for _, p in member.passengers do
				refund += p.paid_recruit_cost or core.recruit_cost(p)
			end
			events.remove_unit_inner(s, h, catalog.is_air(core.kind_of(member)), false)
		end
	end
	local pts = s.recruit_points[team] or 0
	s.recruit_points[team] = pts + refund
	core.elog(s, string.format("撤销部署 %s %s @%s（返还 %d 点）",
		keypoints.team_cn(team), name, hex_label(pos), refund))
	return refund, nil
end

function deployment.retreat_unit(s: any, team: string, pos: string): (number?, string?)
	local u = core.unit_at(s, pos)
	if u == nil then
		return nil, "该格没有单位"
	end
	if u.team ~= team then
		return nil, "不能撤退对方单位"
	end
	local k = core.kind_of(u)
	if catalog.rules(k).headquarters then
		return nil, "大本营不可撤退"
	end
	if not deployment.in_deploy_zone(s, team, pos) then
		return nil, "只有位于本方出发区域内的单位才能撤退"
	end
	local refund = deployment.retreat_refund(u)
	local label, upos = u.label, u.pos
	events.remove_unit_inner(s, pos, catalog.is_air(k), false)
	record_unit_state(s, team, label, k, upos, true, false, nil)
	local pts = s.recruit_points[team] or 0
	s.recruit_points[team] = pts + refund
	core.elog(s, string.format("🏳 %s %s 从 %s 撤退（按血量返还 %d 点招募点）",
		keypoints.team_cn(team), core.name_with_label(u), hex_label(pos), refund))
	return refund, nil
end

-- ---------------------------------------------------------------------------
-- 征途模式 BTG（deployment.rs btg_deploy 系列）
-- ---------------------------------------------------------------------------

function deployment.btg_deploy(s: any, team: string, kind: any, pos: string, mid_battle: boolean): (any?, string?)
	local r, err = deployment.btg_deploy_with_cargo(s, team, kind, pos, mid_battle, {})
	if err ~= nil then
		return nil, err
	end
	return r[1], nil
end

function deployment.btg_deploy_with_cargo(s: any, team: string, kind: any, pos: string, mid_battle: boolean, cargo: { any }): (any?, string?)
	local faction = core.faction_for(s, team)
	local full = {}
	for i, c in cargo do
		full[i] = { c, catalog.max_hp(c, faction) }
	end
	return deployment.btg_deploy_full(s, team, kind, pos, mid_battle, full, nil)
end

-- cargo: {(兵种, 血量)}；hp = nil 载具满血
function deployment.btg_deploy_full(s: any, team: string, kind: any, pos: string, mid_battle: boolean, cargo: { any }, hp: number?): (any?, string?)
	if catalog.rules(kind).headquarters then
		return nil, "指挥部不可部署"
	end
	local faction = core.faction_for(s, team)
	if #cargo > 0 then
		local capacity = catalog.stats(kind, faction).capacity
		if capacity == 0 then
			return nil, core.name_for(kind, faction) .. " 不是运输单位，不能携带初始搭载"
		end
		local used = 0
		for _, pair in cargo do
			local c = pair[1]
			if not core.can_load_cargo(kind, c) then
				return nil, core.name_for(kind, faction) .. " 不能搭载 " .. core.name_for(c, faction)
			end
			used += catalog.stats(c, "Us").cargo_weight
		end
		if used > capacity then
			return nil, string.format("%s 初始搭载超出载重（%d > %d）",
				core.name_for(kind, faction), used, capacity)
		end
	end
	if core.unit_at(s, pos) ~= nil then
		return nil, "该格已有单位"
	end
	if not map_contains(s, pos) then
		return nil, "超出地图"
	end
	if not deployment.in_deploy_zone(s, team, pos) then
		return nil, "只能部署在本方当前可用的可部署区域（连接大本营的区域长期可用；不连接大本营的孤立区域仅第 1 回合可用）"
	end
	if deployment.zone_occupied(s, team, pos) then
		return nil, string.format("%s 距敌方地面单位 ≤5 格，不可部署", hex_label(pos))
	end
	local err = deployment.check_recruit_terrain(s, kind, pos)
	if err ~= nil then
		return nil, err
	end
	local label = core.next_label(s, team)
	core.spawn_with_cargo_hp(s, kind, team, pos, label, cargo, hp)
	local cargo_labels = {}
	local carrier = core.unit_at(s, pos)
	if carrier ~= nil then
		for _, p in carrier.passengers do
			table.insert(cargo_labels, p.label)
		end
	end
	if mid_battle then
		local u = core.unit_at(s, pos)
		if u ~= nil then
			u.actions_left = 0
			for _, p in u.passengers do
				p.actions_left = 0
			end
		end
	end
	core.elog(s, string.format("🎖 征途投入 %s %s %s @%s%s（%s）",
		keypoints.team_cn(team), label, core.name_for(kind, core.faction_for(s, team)),
		hex_label(pos),
		if #cargo_labels == 0 then "" else string.format("，载 %d 个步兵单位", #cargo_labels),
		if mid_battle then "本回合不可行动" else "可立即行动"))
	return { label, cargo_labels }, nil
end

-- ---------------------------------------------------------------------------
-- 试验模式（deployment.rs）
-- ---------------------------------------------------------------------------

function deployment.test_place(s: any, team: string, kind: any, pos: string, placement: string): ({ string }?, string?)
	if not s.test_mode then
		return nil, "当前未开启试验模式"
	end
	if placement == "Platoon" then
		local index = formation_index(s, team, kind)
		if index == nil then
			return nil, "该兵种没有独立的排编制"
		end
		return deployment.buy_platoon(s, team, index, pos)
	end
	local err = deployment.check_test_cell(s, kind, pos)
	if err ~= nil then
		return nil, err
	end
	local label = core.next_label(s, team)
	core.spawn_with_cargo(s, kind, team, pos, label, {})
	core.elog(s, string.format("试验放置 %s %s @%s",
		keypoints.team_cn(team), core.name_for(kind, core.faction_for(s, team)), hex_label(pos)))
	return { label }, nil
end

function deployment.test_place_unit(s: any, team: string, kind: any, pos: string): (string?, string?)
	local labels, err = deployment.test_place(s, team, kind, pos, "Single")
	if err ~= nil then
		return nil, err
	end
	return labels[1], nil
end

function deployment.test_remove_unit(s: any, team: string, pos: string): (string?, string?)
	if not s.test_mode then
		return nil, "当前未开启试验模式"
	end
	local u = core.unit_at(s, pos)
	if u == nil then
		return nil, "该格没有单位"
	end
	if u.team ~= team then
		return nil, "不能移除对方阵营的单位"
	end
	local label, name = u.label, core.name_with_label(u)
	events.remove_unit_inner(s, pos, catalog.is_air(core.kind_of(u)), false)
	core.elog(s, string.format("🧪 试验移除 %s %s @%s",
		keypoints.team_cn(team), name, hex_label(pos)))
	return label, nil
end

function deployment.enter_test_mode(s: any)
	s.test_mode = true
	s.test_support_free = true
	s.test_placing = true
	s.platoon_recruitment = false
	s.deployed_platoons = {}
	s.deploying = false
	s.deploy_done.Player = true
	s.deploy_done.Ai = true
	s.sustain = false
	s.sustain_deploying = false
	s.sustain_per_turn = {}
	s.keypoints = {}
	s.hq_seen = {}
	-- 清掉可能存在的指挥部棋子
	for _, layer in { "units", "air_units" } do
		for h, u in s[layer] do
			if catalog.rules(core.kind_of(u)).headquarters then
				s[layer][h] = nil
			end
		end
	end
	core.elog(s, "🧪 进入试验模式：大本营已清空，可自由放置双方棋子")
end

-- 切换装备体系并刷新现有单位（含乘客）数值（set_equipment_scheme + Unit::set_faction）
local function set_faction(u: any, faction: string)
	if u.faction == faction then
		return
	end
	local k = core.kind_of(u)
	local old_max = math.max(catalog.max_hp(k, u.faction), 1)
	-- 旧版 f32 运算：ratio = (hp as f32 / old_max as f32).clamp(0,1)
	local ratio = math.max(0.0, math.min(f32(u.hp / old_max), 1.0))
	u.faction = faction
	local new_max = math.max(catalog.max_hp(k, faction), 1)
	u.hp = math.max(1, math.min(math.ceil(f32(ratio * new_max)), new_max))
	u.ammo = catalog.max_ammo(k, faction)
	u.missile_ammo = catalog.max_missile_ammo(k, faction)
	u.aa_ammo = catalog.max_aa_ammo(k, faction)
end

function deployment.set_equipment_scheme(s: any, player: string, ai: string)
	s.equipment.Player = player
	s.equipment.Ai = ai
	for _, u in core.board_units(s) do
		local faction = if u.team == "Player" then player else ai
		set_faction(u, faction)
		for _, p in u.passengers do
			set_faction(p, faction)
		end
	end
end

-- ---------------------------------------------------------------------------
-- 据点/持续部署/战役（spawn_keypoints + scenario.rs + turn.rs）
-- ---------------------------------------------------------------------------

-- 开局随机据点：1 大本营 + 2 关键据点（RNG 调用序列逐字，见文件头）
function deployment.spawn_keypoints(s: any, team: string)
	local zone = deployment.deploy_zone(s, team)
	local m = s.map
	local obs, water = set_of(m.obstacles), set_of(m.water)
	local cands = {}
	for _, col in zone do
		for row = 0, m.rows - 1 do
			local h = maps.axial_key(col, row)
			if not obs[h] and not water[h] then
				table.insert(cands, h)
			end
		end
	end
	if #cands == 0 then
		return
	end
	local idx = ops.rng.range_usize(s.rng, 0, #cands)
	local center = cands[idx + 1]
	-- 半径 2 枚举：中心 6 邻 + 每个 6 邻的外围格（首次出现序去重）
	local seen = {}
	local seenset = {}
	local cq, cr = parse(center)
	for _, n in ops.hex.neighbors(cq, cr) do
		local nq, nr = parse(n)
		for _, h in ops.hex.neighbors(nq, nr) do
			if h ~= center and map_contains(s, h) and not obs[h] and not water[h] and not seenset[h] then
				table.insert(seen, h)
				seenset[h] = true
			end
		end
	end
	local chosen = {}
	if #seen > 0 then
		local n = #seen
		local i1 = ops.rng.range_usize(s.rng, 0, n)
		table.insert(chosen, seen[i1 + 1])
		if n >= 2 then
			local i2 = ops.rng.range_usize(s.rng, 0, n - 1)
			local j = i2
			if j >= i1 then
				j += 1
			end
			table.insert(chosen, seen[j + 1])
		end
	end
	s.keypoints[center] = { owner = team, controller = team, center = true }
	for _, h in chosen do
		s.keypoints[h] = { owner = team, controller = team, center = false }
	end
	local names = { hex_label(center) }
	for _, h in chosen do
		table.insert(names, hex_label(h))
	end
	core.elog(s, string.format("🏛 %s 的大本营设于 %s，关键据点：%s",
		keypoints.team_cn(team), hex_label(center), table.concat(names, " / ")))
end

-- 多人持续部署开局（turn.rs start_sustain_multiplayer）
function deployment.start_sustain_multiplayer(s: any, player_per_turn: number, ai_per_turn: number, player_points: number, ai_points: number)
	supply.enable_sustain(s, player_per_turn, ai_per_turn)
	local pp = math.max(player_points, 0)
	local ap = math.max(ai_points, 0)
	s.recruit_points.Player = pp
	s.recruit_points.Ai = ap
	s.initial_points.Player = pp
	s.initial_points.Ai = ap
	if next(s.keypoints) == nil then
		deployment.spawn_keypoints(s, "Player")
		deployment.spawn_keypoints(s, "Ai")
	end
	core.elog(s, string.format("♾ 可持续部署：每回合 +%d（蓝）/ +%d（红）点 · 初始点数 %d / %d · 大本营已设立",
		math.max(player_per_turn, 0), math.max(ai_per_turn, 0), pp, ap))
end

-- 战役地图：按六边形连通区重建可部署区域（scenario.rs rebuild_deploy_regions）
function deployment.rebuild_deploy_regions(s: any)
	s.deploy_regions = {}
	local c = s.custom
	if c == nil or c.campaign ~= true then
		return
	end
	for _, team in { "Player", "Ai" } do
		local cells = {}
		local raw = if team == "Player" then c.player_cells else c.ai_cells
		for _, p in raw or {} do
			table.insert(cells, maps.axial_key(p[1], p[2]))
		end
		if #cells == 0 then
			continue
		end
		local cellset = set_of(cells)
		-- 本方大本营（keypoints BTreeMap Hex 序）
		local hqs = {}
		for _, h in maps.sorted_hex_keys(s.keypoints) do
			local kp = s.keypoints[h]
			if kp.owner == team and kp.center then
				table.insert(hqs, h)
			end
		end
		local visited = {}
		for _, start in maps.sorted_hex_keys(cellset) do
			if visited[start] then
				continue
			end
			local comp = {}
			local q = { start }
			local head = 1
			visited[start] = true
			while head <= #q do
				local h = q[head]
				head += 1
				table.insert(comp, h)
				local hq_, hr_ = parse(h)
				for _, n in ops.hex.neighbors(hq_, hr_) do
					if cellset[n] and not visited[n] then
						visited[n] = true
						table.insert(q, n)
					end
				end
			end
			local hq = nil
			for _, hh in hqs do
				local found = false
				for _, cc in comp do
					if cc == hh or dist(cc, hh) == 1 then
						found = true
						break
					end
				end
				if found then
					hq = hh
					break
				end
			end
			local regions = s.deploy_regions[team]
			if regions == nil then
				regions = {}
				s.deploy_regions[team] = regions
			end
			table.insert(regions, { hq = hq, cells = comp })
		end
	end
end

-- VictoryRule 中文名（mapdef.rs label）
local function victory_label(rule: any): string
	if rule.mode == "capture_all_before_turn" then
		return string.format("A 占领即胜（第 %d 回合结束前占领全部）", rule.turn)
	elseif rule.mode == "hold_all_at_turn" then
		return string.format("B 坚守（第 %d 回合结束时仍控制全部）", rule.turn)
	elseif rule.mode == "hold_any_at_end" then
		return "C 坚守（已废弃）"
	end
	return "占领全部即胜（无限期，仅常规图）"
end

-- 战役地图：预置棋子与据点放入对局（scenario.rs apply_campaign_setup）
function deployment.apply_campaign_setup(s: any)
	local c = s.custom
	if c == nil then
		return
	end
	for _, kp in c.keypoints or {} do
		local h = maps.axial_key(kp.col, kp.row)
		s.keypoints[h] = { owner = kp.team, controller = kp.team, center = kp.center }
	end
	deployment.rebuild_deploy_regions(s)
	for _, pu in c.units or {} do
		local h = maps.axial_key(pu.col, pu.row)
		if not map_contains(s, h) then
			continue
		end
		local k = catalog.parse_kind(pu.kind)
		local occupied = if catalog.is_air(k) then s.air_units[h] ~= nil else s.units[h] ~= nil
		if occupied then
			continue
		end
		local label = core.next_label(s, pu.team)
		core.spawn_with_cargo(s, k, pu.team, h, label, parse_kinds(pu.passengers))
	end
	local mine, foe, hqs, objs = 0, 0, 0, 0
	for _, u in c.units or {} do
		if u.team == "Player" then
			mine += 1
		else
			foe += 1
		end
	end
	for _, kp in c.keypoints or {} do
		if kp.center then
			hqs += 1
		else
			objs += 1
		end
	end
	core.elog(s, string.format(
		"🏛 战役地图「%s」：预置 %d 蓝方 / %d 红方棋子，%d 座大本营、%d 个关键据点；胜利条件 蓝=%s（蓝方未达成则由红方获胜）",
		c.name, mine, foe, hqs, objs,
		victory_label(c.player_victory or { mode = "capture_all_immediate" })))
end

-- 完成部署（deployment.rs finish_deploy）。
-- TODO(R3b): begin_turn/resolve_support 由 rules.turn 提供；模块存在时自动接线。
-- TODO(AI): 旧 ai_plugin::ai_deploy 需 AI 动态库；未选择 AI 模块时返回固定提示（与旧版一致）。
function deployment.finish_deploy(s: any): ({ string }?, string?)
	if not s.deploying then
		return nil, "当前不在部署阶段"
	end
	local log = {}
	if s.deploy_done.Ai ~= true then
		table.insert(log, "[AI] 未选择 AI 模块，跳过自动部署")
	end
	s.deployed_platoons = {}
	s.deploying = false
	s.winner = nil
	s.deploy_done.Player = true
	s.deploy_done.Ai = true
	core.elog(s, "—— 部署完成，战斗开始 ——")
	if s.sustain then
		deployment.spawn_keypoints(s, "Player")
		deployment.spawn_keypoints(s, "Ai")
	end
	local ok, turn = pcall(require, "rules.turn")
	if ok and type(turn) == "table" and turn.begin_turn ~= nil then
		turn.begin_turn(s, "Player")
	end
	s.turn = 0
	return log, nil
end

return deployment
