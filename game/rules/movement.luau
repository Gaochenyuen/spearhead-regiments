-- 单位移动、载具搭载与下车：逐字移植旧版 rules/src/game/movement.rs。
-- 语义要点：
--   * move_unit 先从图层移除单位，校验失败 put_unit 放回（u.pos）；
--     空路径时单位直接丢失（旧版 `path.last().ok_or?` 在 put_unit 之前，原样保留）。
--   * 行动力以半点计（森林 4 / 车辆沿道路 1 / 其余 2），向上取整进入最后一格。
--   * 烟雾遭遇：停在敌方前格、revealed_by_contact 记录、部分移动 + 占领 + 只播放前段路径；
--     该分支不 refresh_ghosts（旧版如此）。
--   * 海拔落差每步 ±1（空中不受限）；空中同层不重叠、可飞越己方地面。
--   * movement/capacity 按单位 faction；cargo_weight/can_load_cargo 一律美制 rules/stats。
--   * ui_events 运行时字段（state.ui_events），形状 = 旧 UiEvent JSON（外部标签）。
-- 本模块无 RNG 调用点。错误约定：return nil, err；成功 return 值（可为 nil）。

local catalog = require("content.catalog")
local core = require("rules.core")
local maps = require("content.maps")
local keypoints = require("rules.keypoints")
local vision = require("rules.vision")

local movement = {}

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

local function hex_distance(a: string, b: string): number
	local q1, r1 = parse(a)
	local q2, r2 = parse(b)
	return ops.hex.distance(q1, r1, q2, r2)
end

-- 地形集合快照（map.rs 的 contains/elevation_at/move_cost_half/elevation_step_ok
-- 都是稀疏集合上的 O(1) 判定，这里直接建查找表，避免逐格序列化整张网格）
local function terrain_of(s: any): any
	local m = s.map
	local t = { cols = m.cols, rows = m.rows, elev = m.elevations or {} }
	for _, name in { "obstacles", "forests", "buildings", "water", "roads" } do
		local set = {}
		for _, k in m[name] or {} do
			set[k] = true
		end
		t[name] = set
	end
	return t
end

local function map_contains(t: any, h: string): boolean
	local q, r = parse(h)
	local c, row = ops.hex.to_offset(q, r)
	return c >= 0 and c < t.cols and row >= 0 and row < t.rows
end

local function elevation_at(t: any, h: string): number
	return t.elev[h] or 0
end

local function move_cost_half(t: any, h: string, vehicle: boolean): number
	if t.forests[h] then
		return 4
	elseif vehicle and t.roads[h] then
		return 1
	end
	return 2
end

-- 旧 UnitKind::can_deploy：主武器或任一副/第三武器需架设
local function can_deploy(k: any): boolean
	local r = catalog.rules(k)
	if r.primary.needs_setup then
		return true
	end
	if r.secondary ~= nil and r.secondary.needs_setup then
		return true
	end
	if r.tertiary ~= nil and r.tertiary.needs_setup then
		return true
	end
	return false
end

-- 旧 put_unit：按兵种放入对应图层
local function put_unit(s: any, u: any)
	if catalog.is_air(core.kind_of(u)) then
		s.air_units[u.pos] = u
	else
		s.units[u.pos] = u
	end
end

local function ui_push(s: any, ev: any)
	if s.ui_events == nil then
		s.ui_events = {}
	end
	table.insert(s.ui_events, ev)
end

-- 旧 record_move：路径至少含起点+终点才有效
local function record_move(s: any, u: any, path: { string }, air: boolean)
	if #path >= 2 then
		ui_push(s, { Move = {
			team = u.team,
			label = u.label,
			kind = catalog.kind_json(core.kind_of(u)),
			path = path,
			air = air,
		} })
	end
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

-- BTreeSet<Hex> 插入（revealed_by_contact）：去重 + 保持 (q,r) 序
local function contact_insert(s: any, team: string, h: string)
	local rbc = s.revealed_by_contact
	if rbc == nil then
		rbc = {}
		s.revealed_by_contact = rbc
	end
	local arr = rbc[team]
	if arr == nil then
		arr = {}
		rbc[team] = arr
	end
	for _, k in arr do
		if k == h then
			return
		end
	end
	local set = { [h] = true }
	for _, k in arr do
		set[k] = true
	end
	rbc[team] = maps.sorted_hex_keys(set)
end

-- 旧 Unit::used_weight / occupies_weight（cargo_weight 一律美制）
local function occupies_weight(u: any): number
	return catalog.stats(core.kind_of(u), "Us").cargo_weight
end

local function used_weight(u: any): number
	local w = 0
	for _, p in u.passengers do
		w += occupies_weight(p)
	end
	return w
end

local function capacity_of(u: any): number
	return catalog.stats(core.kind_of(u), u.faction or "Us").capacity
end

-- 旧 Unit::can_carry：类别允许且单件重量不超载重上限
local function can_carry(vehicle: any, cargo_kind: any): boolean
	return core.can_load_cargo(core.kind_of(vehicle), cargo_kind)
		and catalog.stats(cargo_kind, "Us").cargo_weight <= capacity_of(vehicle)
end

local function has_space(vehicle: any): boolean
	local cap = capacity_of(vehicle)
	return cap > 0 and used_weight(vehicle) < cap
end

-- ---------------------------------------------------------------------------
-- 屋顶
-- ---------------------------------------------------------------------------

function movement.toggle_rooftop(s: any, h: string): (boolean?, string?)
	local t = terrain_of(s)
	if not t.buildings[h] then
		return nil, "只有楼房中的步兵才能登上屋顶"
	end
	local u = s.units[h]
	if u == nil then
		return nil, "该格没有地面单位"
	end
	if not catalog.is_infantry(core.kind_of(u)) then
		return nil, string.format("%s 不是步兵，不能登顶", core.name_with_label(u))
	end
	if u.actions_left < 1 then
		return nil, string.format("%s 行动次数不足，无法%s", core.name_with_label(u),
			if u.rooftop then "回到屋中" else "登上屋顶")
	end
	u.rooftop = not u.rooftop
	u.actions_left -= 1
	return u.rooftop
end

-- ---------------------------------------------------------------------------
-- 移动
-- ---------------------------------------------------------------------------

function movement.move_unit(s: any, from: string, path: { string }, air: boolean): (string?, string?)
	local layer = if air then s.air_units else s.units
	local u = layer[from]
	if u == nil then
		return nil, if air then "空中单位不存在" else "地面单位不存在"
	end
	layer[from] = nil
	if #path == 0 then
		-- 旧版此处直接 ? 返回，单位已被移除且未放回（原样保留）
		return nil, "路径为空"
	end
	local to = path[#path]
	if path[1] ~= from then
		put_unit(s, u)
		return nil, "路径起点与单位位置不符"
	end
	if to == from then
		put_unit(s, u)
		return nil, "该方向无路可走"
	end
	if u.actions_left < 1 then
		put_unit(s, u)
		return nil, "行动次数不足"
	end
	local k = core.kind_of(u)
	local is_air = catalog.is_air(k)
	local vehicle = catalog.is_vehicle(k)
	local rem = catalog.movement_for(k, u.faction or "Us") * 2
	local t = terrain_of(s)
	local reached: string? = nil
	local contact_enemy: string? = nil
	for i = 2, #path do
		local w = path[i]
		local prev = path[i - 1]
		if not map_contains(t, w) then
			put_unit(s, u)
			return nil, "路径超出地图"
		end
		if hex_distance(prev, w) ~= 1 then
			put_unit(s, u)
			return nil, "非法路径"
		end
		if not is_air then
			local dz = elevation_at(t, w) - elevation_at(t, prev)
			if math.abs(dz) > 1 then
				put_unit(s, u)
				return nil, string.format("路径被海拔落差阻挡（%s → %s，落差 %+d；每步最多 ±1）",
					hex_label(prev), hex_label(w), dz)
			end
			if t.obstacles[w] then
				put_unit(s, u)
				return nil, string.format("路径被岩石阻挡（%s）", hex_label(w))
			end
			if t.water[w] then
				put_unit(s, u)
				return nil, string.format("路径被水域阻挡（%s）", hex_label(w))
			end
			if t.buildings[w] and not catalog.is_foot(k) then
				local name = core.name_with_label(u)
				put_unit(s, u)
				return nil, string.format("%s 不能进入楼房（只有步兵可以进入）", name)
			end
			local cost = move_cost_half(t, w, vehicle)
			if rem >= cost then
				rem -= cost
			elseif rem >= 1 then
				rem = 0 -- 向上取整：进入最后一格
			else
				put_unit(s, u)
				return nil, "行动力不足（森林每格 2 点；车辆沿道路每格 0.5 点）"
			end
		end
		if is_air and s.air_units[w] ~= nil then
			put_unit(s, u)
			return nil, string.format("路径被空中单位阻挡（%s）", hex_label(w))
		end
		local occ = s.units[w]
		if occ ~= nil then
			if occ.team == u.team then
				if is_air then
					continue -- 直升机飞越己方地面单位（不更新 reached）
				end
				put_unit(s, u)
				return nil, "路径被己方单位阻挡"
			end
			if (s.smoke or {})[w] ~= nil then
				contact_enemy = w
				contact_insert(s, u.team, w)
				reached = prev
				break
			end
			put_unit(s, u)
			return nil, string.format("路径被敌方单位阻挡（%s）", hex_label(w))
		end
		reached = w
	end
	if contact_enemy ~= nil then
		-- 遭遇：部分移动（可能原地），消耗 1 次行动，发现敌人
		local dest = reached or from
		u.pos = dest
		u.rooftop = false
		if can_deploy(k) and dest ~= from then
			u.deployed = false
		end
		u.actions_left -= 1
		for _, p in u.passengers do
			p.pos = dest
		end
		local enemy = s.units[contact_enemy]
		local e = if enemy ~= nil then core.name_with_label(enemy) else ""
		core.elog(s, string.format("%s 在烟雾中遭遇 %s（被挡在 %s，已发现敌人）",
			core.name_with_label(u), e, hex_label(dest)))
		keypoints.capture_keypoint(s, u, dest)
		-- GUI 动画：只播放实际走过的前段路径
		local walked = {}
		for _, w in path do
			if w == contact_enemy then
				break
			end
			table.insert(walked, w)
		end
		record_move(s, u, walked, is_air)
		put_unit(s, u)
		return dest
	end
	u.pos = to
	u.rooftop = false
	if can_deploy(k) then
		u.deployed = false
	end
	u.actions_left -= 1
	for _, p in u.passengers do
		p.pos = to
	end
	core.elog(s, string.format("%s 移动 %s → %s",
		core.name_with_label(u), hex_label(from), hex_label(to)))
	keypoints.capture_keypoint(s, u, to)
	record_move(s, u, path, is_air)
	local mover_team = u.team
	put_unit(s, u)
	vision.refresh_ghosts(s, mover_team)
	return to
end

-- ---------------------------------------------------------------------------
-- 搭载 / 放下
-- ---------------------------------------------------------------------------

function movement.board(s: any, vehicle_h: string, cargo_h: string): (nil, string?)
	local vehicle = core.unit_at(s, vehicle_h)
	if vehicle == nil then
		return nil, "载具不存在"
	end
	local cargo = s.units[cargo_h]
	if cargo == nil then
		return nil, "该格没有可搭载的单位"
	end
	if capacity_of(vehicle) == 0 then
		return nil, "该单位不能搭载"
	end
	local cargo_kind = core.kind_of(cargo)
	if not can_carry(vehicle, cargo_kind) then
		return nil, string.format("%s 不能搭载 %s",
			core.display_name(vehicle), core.display_name(cargo))
	end
	if used_weight(vehicle) + occupies_weight(cargo) > capacity_of(vehicle) then
		return nil, string.format("载重不足（%d + %d > %d）",
			used_weight(vehicle), occupies_weight(cargo), capacity_of(vehicle))
	end
	if hex_distance(vehicle_h, cargo_h) ~= 1 then
		return nil, "单位必须紧邻载具才能上车"
	end
	if vehicle.team ~= cargo.team then
		return nil, "不能搭载敌方单位"
	end
	if not has_space(vehicle) then
		return nil, string.format("%s 已满载", core.name_with_label(vehicle))
	end
	local t = terrain_of(s)
	if catalog.is_air(core.kind_of(vehicle)) and t.obstacles[vehicle_h] then
		return nil, "运输直升机在岩石上方无法搭载单位"
	end
	if vehicle.actions_left < 1 then
		return nil, "载具行动次数不足"
	end
	vehicle.actions_left -= 1
	cargo.pos = vehicle_h
	cargo.rooftop = false
	cargo.deployed = false
	local cargo_name = core.name_with_label(cargo)
	local veh_name = core.name_with_label(vehicle)
	table.insert(vehicle.passengers, cargo)
	s.units[cargo_h] = nil
	core.elog(s, string.format("%s 搭载 %s", veh_name, cargo_name))
	record_unit_state(s, cargo.team, cargo.label, cargo_kind, vehicle_h, true, false, nil)
	put_unit(s, vehicle)
	return nil
end

function movement.heli_board(s: any, heli_h: string): (nil, string?)
	local heli = s.air_units[heli_h]
	if heli == nil then
		return nil, "直升机不存在"
	end
	local heli_kind = core.kind_of(heli)
	if not catalog.rules(heli_kind).airlift then
		return nil, "只有运输直升机可以从正下方载入单位"
	end
	local cargo = s.units[heli_h]
	if cargo == nil then
		return nil, "直升机正下方没有可载入的单位（运输直升机只能载入同一格的单位，不是紧邻）"
	end
	if cargo.team ~= heli.team then
		return nil, "不能搭载敌方单位"
	end
	local cargo_kind = core.kind_of(cargo)
	if not core.can_load_cargo(heli_kind, cargo_kind) then
		if catalog.rules(cargo_kind).supplies then
			return nil, "补给只能由重型运输直升机载运"
		end
		return nil, string.format("%s 不能搭载 %s",
			core.name_for(heli_kind), core.name_for(cargo_kind))
	end
	if used_weight(heli) + occupies_weight(cargo) > capacity_of(heli) then
		return nil, string.format("直升机载重不足（%d + %d > %d）",
			used_weight(heli), occupies_weight(cargo), capacity_of(heli))
	end
	if heli.actions_left < 1 then
		return nil, "直升机行动次数不足"
	end
	-- 重型运输直升机载运补给时不要求补给有剩余行动
	local accepts_supply = false
	for _, a in catalog.rules(heli_kind).accepts do
		if a == "supply" then
			accepts_supply = true
		end
	end
	local cargo_exception = catalog.rules(cargo_kind).supplies and accepts_supply
	if cargo.actions_left < 1 and not cargo_exception then
		return nil, string.format("%s 行动次数不足，无法登机", core.name_with_label(cargo))
	end
	heli.actions_left -= 1
	cargo.actions_left = 0
	cargo.deployed = false
	cargo.rooftop = false
	cargo.pos = heli_h
	local heli_name = core.name_with_label(heli)
	local cargo_name = core.name_with_label(cargo)
	table.insert(heli.passengers, cargo)
	s.units[heli_h] = nil
	core.elog(s, string.format("%s 载入下方 %s", heli_name, cargo_name))
	record_unit_state(s, cargo.team, cargo.label, cargo_kind, heli_h, true, false, nil)
	s.air_units[heli_h] = heli
	return nil
end

function movement.heli_unload(s: any, heli_h: string): (nil, string?)
	local heli = s.air_units[heli_h]
	local first = if heli ~= nil then heli.passengers[1] else nil
	if first == nil then
		return nil, "直升机没有搭载单位"
	end
	return movement.heli_unload_label(s, heli_h, first.label)
end

function movement.heli_unload_label(s: any, heli_h: string, label: string): (nil, string?)
	local heli = s.air_units[heli_h]
	if heli == nil then
		return nil, "直升机不存在"
	end
	if not catalog.rules(core.kind_of(heli)).airlift then
		return nil, "只有运输直升机可以放下单位"
	end
	if #heli.passengers == 0 then
		return nil, "直升机没有搭载单位"
	end
	local t = terrain_of(s)
	if t.obstacles[heli_h] then
		return nil, "直升机在岩石上方无法放下单位"
	end
	if t.water[heli_h] then
		return nil, "直升机在水域上方无法放下单位"
	end
	if s.units[heli_h] ~= nil then
		return nil, "直升机下方有单位，无法放下单位"
	end
	if heli.actions_left < 1 then
		return nil, "直升机行动次数不足"
	end
	local idx = nil
	for i, p in heli.passengers do
		if p.label == label then
			idx = i
			break
		end
	end
	if idx == nil then
		return nil, "直升机没有搭载该单位"
	end
	if t.buildings[heli_h] and not catalog.is_foot(core.kind_of(heli.passengers[idx])) then
		return nil, "车辆不能卸到楼房内"
	end
	local p = table.remove(heli.passengers, idx)
	heli.actions_left -= 1
	p.rooftop = false
	p.pos = heli_h
	p.actions_left = 0
	core.elog(s, string.format("%s 放下 %s 到正下方 %s",
		core.name_with_label(heli), core.name_with_label(p), hex_label(heli_h)))
	record_unit_state(s, p.team, p.label, core.kind_of(p), heli_h, false, true, nil)
	s.units[heli_h] = p
	s.air_units[heli_h] = heli
	return nil
end

function movement.disembark(s: any, vehicle_h: string, label: string, dest: string): (nil, string?)
	local vehicle = core.unit_at(s, vehicle_h)
	if vehicle == nil then
		return nil, "载具不存在"
	end
	if capacity_of(vehicle) == 0 then
		return nil, "该单位不能搭载"
	end
	local t = terrain_of(s)
	local vehicle_air = catalog.is_air(core.kind_of(vehicle))
	if vehicle_air then
		if dest ~= vehicle_h then
			return nil, "运输直升机只能把单位放到正下方的格子"
		end
		if t.obstacles[vehicle_h] then
			return nil, "运输直升机在岩石上方无法放下单位"
		end
		if t.water[vehicle_h] then
			return nil, "运输直升机在水域上方无法放下单位"
		end
	elseif hex_distance(vehicle_h, dest) ~= 1 then
		return nil, "只能下到紧邻载具的格子"
	end
	local occupied = t.obstacles[dest] or (s.units[dest] ~= nil and dest ~= vehicle_h)
	if occupied then
		return nil, "目标格被岩石或单位占据"
	end
	if t.water[dest] and not vehicle_air then
		return nil, "不能把单位卸到水域上"
	end
	local idx = nil
	for i, p in vehicle.passengers do
		if p.label == label then
			idx = i
			break
		end
	end
	if idx == nil then
		return nil, "车上没有该单位"
	end
	if t.buildings[dest] and not catalog.is_foot(core.kind_of(vehicle.passengers[idx])) then
		return nil, "车辆不能卸到楼房内"
	end
	local p = table.remove(vehicle.passengers, idx)
	-- 卸下不消耗载具行动（装车才耗行动；直升机放下单位除外）
	p.pos = dest
	p.rooftop = false
	local veh_name = core.name_with_label(vehicle)
	local p_name = core.name_with_label(p)
	core.elog(s, string.format("%s 放下 %s 到 %s", veh_name, p_name, hex_label(dest)))
	record_unit_state(s, p.team, p.label, core.kind_of(p), dest, false, true, nil)
	s.units[dest] = p
	put_unit(s, vehicle)
	return nil
end

movement.put_unit = put_unit
movement.record_unit_state = record_unit_state

return movement
