-- 补给：逐字移植旧版
--   rules/src/game/turn.rs（resupply_from/auto_resupply/resupply_at_hq/enable_sustain）
--   rules/src/game/decisions.rs（supply_range_of）
--   rules-protocol/src/queries.rs（in_hq_supply_area/hq_pos/hq_positions）
-- 遍历纪律：auto_resupply 的 suppliers/targets 均按 s.units 的 BTreeMap Hex 序；
-- hq_pos 取 keypoints Hex 序第一座 owner==team 的大本营。本模块无 RNG 调用点。
-- 错误约定：return nil, err（main 分发包装为 {Err=...}）；成功 return 值。

local catalog = require("content.catalog")
local core = require("rules.core")
local maps = require("content.maps")

local supply = {}

local function parse(h: string): (number, number)
	local q, r = h:match("^(-?%d+),(-?%d+)$")
	return tonumber(q), tonumber(r)
end

local function dist(a: string, b: string): number
	local q1, r1 = parse(a)
	local q2, r2 = parse(b)
	return ops.hex.distance(q1, r1, q2, r2)
end

local function is_supplier(u: any): boolean
	return catalog.rules(core.kind_of(u)).supplies
end

-- 本方全部大本营格（keypoints Hex 序；owner 判定，不看 controller）
function supply.hq_positions(s: any, team: string): { string }
	local out = {}
	for _, h in maps.sorted_hex_keys(s.keypoints or {}) do
		local kp = s.keypoints[h]
		if kp.owner == team and kp.center then
			table.insert(out, h)
		end
	end
	return out
end

-- 本方一处大本营（多座取第一座）
function supply.hq_pos(s: any, team: string): string?
	local all = supply.hq_positions(s, team)
	return all[1]
end

-- unit_h 是否处于本方大本营据点半径 2 格内
function supply.in_hq_supply_area(s: any, team: string, unit_h: string): boolean
	local hq = supply.hq_pos(s, team)
	if hq == nil then
		return false
	end
	return dist(hq, unit_h) <= 2
end

-- 某补给单位的补给范围（含自身格，半径 2；BTreeSet → 排序数组）
function supply.supply_range_of(s: any, supplier_h: string): { string }
	local u = core.unit_at(s, supplier_h)
	if u == nil or not is_supplier(u) then
		return {}
	end
	local set = { [supplier_h] = true }
	local q, r = parse(supplier_h)
	for _, n1 in ops.hex.neighbors(q, r) do
		set[n1] = true
		local q1, r1 = parse(n1)
		for _, n2 in ops.hex.neighbors(q1, r1) do
			set[n2] = true
		end
	end
	-- 限地图内（offset 边界）
	local m = s.map
	local out = {}
	for _, h in maps.sorted_hex_keys(set) do
		local qh, rh = parse(h)
		local c, row = ops.hex.to_offset(qh, rh)
		if c >= 0 and c < m.cols and row >= 0 and row < m.rows then
			table.insert(out, h)
		end
	end
	return out
end

-- 补给单位 → 半径 2 格内友军（双方各耗 1 行动；补给单位耗 1 弹药）
function supply.resupply_from(s: any, supplier_h: string, target_h: string): (string?, string?)
	local su = core.unit_at(s, supplier_h)
	if su == nil then
		return nil, "补给单位不存在"
	end
	local s_kind = core.kind_of(su)
	if not catalog.rules(s_kind).supplies then
		return nil, "只有补给单位可以提供补给"
	end
	if su.ammo < 1 then
		return nil, "补给单位弹药耗尽（共携带 5 点）"
	end
	if su.actions_left < 1 then
		return nil, "补给单位行动次数不足"
	end
	if dist(supplier_h, target_h) > 2 then
		return nil, "目标不在补给范围内（半径 2 格）"
	end
	local tu = core.unit_at(s, target_h)
	if tu == nil then
		return nil, "目标格没有单位"
	end
	if tu.team ~= su.team then
		return nil, "只能补给友军单位"
	end
	local t_kind = core.kind_of(tu)
	if catalog.rules(t_kind).supplies then
		return nil, "补给单位自身无需补给"
	end
	if tu.actions_left < 1 then
		return nil, string.format("%s %s 行动次数不足，无法接受补给", tu.label, core.name_for(t_kind))
	end
	su.actions_left -= 1
	su.ammo -= 1
	local left = su.ammo
	tu.actions_left -= 1
	tu.ammo = core.max_ammo(tu)
	tu.missile_ammo = core.max_missile_ammo(tu)
	tu.aa_ammo = core.max_aa_ammo(tu)
	local msg = string.format(
		"补给单位消耗 1 行动/1 弹药，为 %s %s 补满全部弹药（其消耗 1 行动；剩余补给弹药 %d）",
		tu.label, core.name_for(t_kind), left)
	core.elog(s, "📦 " .. msg)
	return msg
end

-- 大本营补给：半径 2 格内己方棋子耗 1 行动补满全部弹药
function supply.resupply_at_hq(s: any, team: string, unit_h: string): (string?, string?)
	local u = core.unit_at(s, unit_h)
	if u == nil then
		return nil, "该格没有单位"
	end
	if u.team ~= team then
		return nil, "只能补给己方棋子"
	end
	if not supply.in_hq_supply_area(s, team, unit_h) then
		return nil, "目标不在本方大本营据点半径 2 格内"
	end
	if u.actions_left < 1 then
		return nil, "行动次数不足"
	end
	u.actions_left -= 1
	u.ammo = core.max_ammo(u)
	u.missile_ammo = core.max_missile_ammo(u)
	u.aa_ammo = core.max_aa_ammo(u)
	local msg = string.format("%s %s 在大本营据点补满全部弹药（消耗 1 行动）",
		u.label, core.name_for(core.kind_of(u)))
	core.elog(s, "🏛 " .. msg)
	return msg
end

-- AI/自动补给：先补给单位配对（Hex 序首个可行对），再大本营自行补给。
-- 只遍历地面层 s.units（旧 self.units.values()）。
function supply.auto_resupply(s: any, team: string): { string }
	local out = {}
	while true do
		local suppliers = {}
		for _, h in maps.sorted_hex_keys(s.units) do
			local u = s.units[h]
			if u.team == team and is_supplier(u) and u.actions_left >= 1 and u.ammo >= 1 then
				table.insert(suppliers, u.pos)
			end
		end
		local chosen = nil
		for _, sh in suppliers do
			for _, th in maps.sorted_hex_keys(s.units) do
				local t = s.units[th]
				if t.team == team
					and not is_supplier(t)
					and core.max_ammo(t) > 0
					and t.ammo == 0
					and t.actions_left >= 1
					and dist(sh, t.pos) <= 2
				then
					chosen = { sh, t.pos }
					break
				end
			end
			if chosen ~= nil then
				break
			end
		end
		if chosen == nil then
			break
		end
		local m, err = supply.resupply_from(s, chosen[1], chosen[2])
		if err ~= nil then
			break
		end
		table.insert(out, "[补给] " .. m)
	end
	-- 大本营补给
	while true do
		local target = nil
		for _, h in maps.sorted_hex_keys(s.units) do
			local u = s.units[h]
			if u.team == team
				and core.max_ammo(u) > 0
				and u.ammo == 0
				and u.actions_left >= 1
				and supply.in_hq_supply_area(s, team, u.pos)
			then
				target = u.pos
				break
			end
		end
		if target == nil then
			break
		end
		local m, err = supply.resupply_at_hq(s, team, target)
		if err ~= nil then
			break
		end
		table.insert(out, "[大本营] " .. m)
	end
	return out
end

-- 开启可持续部署模式（旧 enable_sustain）
function supply.enable_sustain(s: any, player_per_turn: number, ai_per_turn: number)
	s.sustain = true
	if s.sustain_per_turn == nil then
		s.sustain_per_turn = {}
	end
	s.sustain_per_turn.Player = math.max(player_per_turn, 0)
	s.sustain_per_turn.Ai = math.max(ai_per_turn, 0)
end

return supply