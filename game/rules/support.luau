-- 战术支援：逐字移植 rules/src/game/support.rs + rules-protocol/src/support.rs
--   + decisions.rs（validate_support/support_blast/aa_weapons_covering/aa_shooters_covering）
--   + queries.rs（support_points/support_cost/support_surcharge/support_income/difficulty_economy/air_raid_*）
-- RNG 调用点（逐字顺序）：
--   land_artillery：blast 序每地面单位 roll(0..100) + armor_deflects(atk==armor 时)；
--     随后 blast 序每敌方地面 armor<2 单位 suppression_stacks(rem>0 时 roll)。
--   land_air_support：resolve_aa_fire 每射手 roll + armor_deflects(attack==3 时)；
--     strike_targets shuffle；每 picked 目标 roll + armor_deflects；
--     结算序每目标压制 stacks(rem>0 时 roll)。
-- 语义纪律：稳定排序（Rust sort_by_key）用序号装饰实现；f32 运算用 string.pack 模拟；
--   错误约定 return nil, err；wire {Ok}/{Err} 由分发包装。
local catalog = require("content.catalog")
local core = require("rules.core")
local maps = require("content.maps")
local combat = require("rules.combat")
local vision = require("rules.vision")
local events = require("rules.events")

local support = {}

support.SUPPORT_START_POINTS = 3
support.SUPPORT_POINT_CAP = 30
support.SUPPORT_AIRCRAFT_HP = 2
support.SUPPORT_AIRCRAFT_ARMOR = 3
support.SUPPORT_AA_ACCURACY_PCT = 70
support.SUPPORT_SURCHARGE_DAMAGED = 1.5
support.SUPPORT_SURCHARGE_LOST = 2.0
support.SUPPORT_INCOME_PER_TURN = 2

-- ---------------------------------------------------------------------------
-- SupportKind 数据（rules-protocol/src/support.rs）
-- ---------------------------------------------------------------------------

local KINDS = {
	Artillery = {
		name = "师属炮兵火力覆盖", cost = 5, radius = 2, attack = 2, damage = 1,
		fixed_hit_rate = nil, max_targets = math.huge, suppression_pct = 130,
		priority = 0, air = false,
	},
	ArtillerySmoke = {
		name = "师属炮兵·烟幕", cost = 3, radius = 3, attack = 0, damage = 0,
		fixed_hit_rate = nil, max_targets = 0, suppression_pct = 0,
		priority = 0, air = false,
	},
	GunRun = {
		name = "空中支援·机炮", cost = 10, radius = 2, attack = 4, damage = 1,
		fixed_hit_rate = 80, max_targets = 7, suppression_pct = 130,
		priority = 1, air = true,
	},
	GuidedBomb = {
		name = "空中支援·制导炸弹", cost = 15, radius = 3, attack = 5, damage = 2,
		fixed_hit_rate = 95, max_targets = 2, suppression_pct = 100,
		priority = 2, air = true,
	},
}

function support.kind_data(kind: string): any
	local k = KINDS[kind]
	assert(k ~= nil, "unknown SupportKind: " .. tostring(kind))
	return k
end

local function aircraft_of(kind: string, faction: string): string
	if kind == "GunRun" then
		return if faction == "Ru" then "Su-25" else "A-10"
	end
	if kind == "ArtillerySmoke" then
		return "—"
	end
	return if faction == "Ru" then "Su-34" else "F-16"
end

local function maneuver_of(kind: string, faction: string): number
	if kind == "GunRun" then
		return if faction == "Ru" then 0.60 else 0.55
	end
	if kind == "ArtillerySmoke" then
		return 1.0
	end
	return if faction == "Ru" then 0.45 else 0.35
end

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

local function f32(x: number): number
	return (string.unpack("f", string.pack("f", x)))
end

local function armor_of(u: any): number
	return catalog.armor_for(core.kind_of(u), u.faction or "Us")
end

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

-- Unit::add_suppression
local function add_suppression(u: any, stacks: number)
	if stacks <= 0 then
		return
	end
	u.suppression_stacks = (u.suppression_stacks or 0) + stacks
	u.display_suppression = (u.display_suppression or 0) + stacks
	u.suppressed = true
end

-- fold_pct：每被一件防空武器攻击乘 70%（整数逐次取整）
local function fold_pct(pct: number, shots: number): number
	for _ = 1, shots do
		pct = pct * support.SUPPORT_AA_ACCURACY_PCT // 100
	end
	return pct
end

-- ---------------------------------------------------------------------------
-- 经济查询（queries.rs）
-- ---------------------------------------------------------------------------

function support.support_points(s: any, team: string): number
	return (s.support_points or {})[team] or 0
end

function support.support_surcharge(s: any, team: string, kind: string): number
	local m = (s.support_surcharge or {})[team]
	if m == nil then
		return 1.0
	end
	return m[kind] or 1.0
end

function support.support_cost(s: any, team: string, kind: string): number
	if s.test_support_free then
		return 0
	end
	local kd = support.kind_data(kind)
	local multiplier = support.support_surcharge(s, team, kind)
	return math.max(math.ceil(f32(kd.cost * f32(multiplier))), kd.cost)
end

-- 指定难度档位的经济参数（difficulty_economy）
function support.difficulty_economy(s: any, difficulty: string): any
	local c = s.custom
	if c ~= nil then
		local d = (c.difficulty or {})[difficulty]
		if d ~= nil then
			return d
		end
		return {
			player_points = c.player_points, ai_points = c.ai_points,
			player_income = c.player_income or 10, ai_income = c.ai_income or 10,
			support_income = support.SUPPORT_INCOME_PER_TURN,
		}
	end
	-- builtin_economy（snapshot.rs；四档暂定相同）
	if s.level == "VillageDefense" then
		return { player_points = 150, ai_points = 300, player_income = 0, ai_income = 0, support_income = 2 }
	end
	if s.level == "Custom" then
		return { player_points = 100, ai_points = 100, player_income = 10, ai_income = 10, support_income = 2 }
	end
	return { player_points = 100, ai_points = 100, player_income = 0, ai_income = 0, support_income = 2 }
end

function support.support_income(s: any): number
	return math.max(support.difficulty_economy(s, s.ai_difficulty or "Regular").support_income or 0, 0)
end

function support.air_raid_hit_rate(kind: string, shots: number): number
	return fold_pct(support.kind_data(kind).fixed_hit_rate or 100, shots)
end

function support.air_raid_accuracy(shots: number): number
	return fold_pct(100, shots)
end

-- ---------------------------------------------------------------------------
-- 呼叫与校验（support.rs call_support + decisions.rs validate_support）
-- ---------------------------------------------------------------------------

-- 以 center 为中心、radius 为半径的覆盖格（限地图内；BFS  frontier 序）
function support.support_blast(s: any, kind: string, center: string): { string }
	if not map_contains(s, center) then
		return {}
	end
	local cells = { center }
	local frontier = { center }
	local inset = { [center] = true }
	for _ = 1, support.kind_data(kind).radius do
		local nextf = {}
		for _, h in frontier do
			local hq, hr = parse(h)
			for _, n in ops.hex.neighbors(hq, hr) do
				if map_contains(s, n) and not inset[n] then
					inset[n] = true
					table.insert(cells, n)
					table.insert(nextf, n)
				end
			end
		end
		frontier = nextf
	end
	return cells
end

-- 点数倍数说明（正常价时为空；decisions.rs support_surcharge_note）
local function surcharge_note(s: any, team: string, kind: string): string
	local n = support.support_surcharge(s, team, kind)
	if math.abs(n - 1.0) < 1e-6 then
		return ""
	end
	local mult
	if math.abs(n - math.floor(n + 0.5)) < 1e-6 then
		mult = string.format("%d", math.floor(n + 0.5))
	else
		mult = string.format("%.1f", n)
	end
	return string.format("（攻击机%s，点数 ×%s）",
		if n + 1e-6 >= support.SUPPORT_SURCHARGE_LOST then "被击落" else "受损", mult)
end

function support.validate_support(s: any, team: string, kind: string, target: string): string?
	if s.deploying then
		return "部署阶段不能呼叫战术支援"
	end
	if s.winner ~= nil and not s.test_support_free then
		return "对局已结束"
	end
	if not map_contains(s, target) then
		return "支援目标不在地图内"
	end
	local have = support.support_points(s, team)
	local cost = support.support_cost(s, team, kind)
	if have < cost then
		return string.format("支援点数不足：%s 需要 %d 点%s，当前 %d 点",
			support.kind_data(kind).name, cost, surcharge_note(s, team, kind), have)
	end
	return nil
end

function support.call_support(s: any, team: string, kind: string, target: string): (any?, string?)
	local err = support.validate_support(s, team, kind, target)
	if err ~= nil then
		return nil, err
	end
	local cost = support.support_cost(s, team, kind)
	s.support_points[team] = (s.support_points[team] or 0) - cost
	-- 涨价只作用于损失之后的第一次呼叫：叫过之后恢复原价
	if s.support_surcharge[team] == nil then
		s.support_surcharge[team] = {}
	end
	s.support_surcharge[team][kind] = 1.0
	local req = { team = team, kind = kind, target = target, called_turn = s.turn }
	if s.support_pending == nil then
		s.support_pending = {}
	end
	table.insert(s.support_pending, req)
	local cost_note = if s.test_support_free then "试验模式免费"
		else string.format("消耗 %d 支援点数", cost)
	core.elog(s, string.format("📡 %s 呼叫%s @%s（%s，第 %d 回合抵达）",
		core.team_cn(team), support.kind_data(kind).name, hex_label(target),
		cost_note, math.max(req.called_turn + 1, 1)))
	return req, nil
end

-- 己方阶段开始发放支援点数（首发 3，之后每回合收入，上限 30）
function support.grant_support_income(s: any, team: string)
	local first = s.support_points[team] == nil
	local cur = s.support_points[team] or 0
	local give = if first then support.SUPPORT_START_POINTS else support.support_income(s)
	local nextv = math.max(math.min(cur + give, support.SUPPORT_POINT_CAP), cur)
	s.support_points[team] = nextv
	if nextv > cur then
		core.elog(s, string.format("🎯 %s 获得 %d 支援点数（当前 %d）",
			core.team_cn(team), nextv - cur, nextv))
	end
end

-- ---------------------------------------------------------------------------
-- 防空（decisions.rs aa_weapons_covering + unit.rs aa_fire/aa_interception_ready）
-- ---------------------------------------------------------------------------

-- Unit::aa_fire：interception 三元组；intercept_base_stats 用自身射程/命中
local function aa_fire(u: any): { number }?
	local k = core.kind_of(u)
	local r = catalog.rules(k, u.faction or "Us")
	local ic = r.interception
	if ic == nil then
		return nil
	end
	if r.intercept_base_stats then
		return { catalog.range_for(k, u.faction or "Us"), catalog.hit_rate_for(k, u.faction or "Us"), ic[3] }
	end
	return { ic[1], ic[2], ic[3] }
end

-- Unit::aa_interception_ready：上一回合结束时仍满行动力且未被压制
local function aa_interception_ready(u: any): boolean
	local k = core.kind_of(u)
	return catalog.rules(k).interception ~= nil
		and u.actions_left >= catalog.action_count(k)
		and (u.suppression_stacks or 0) <= 0
		and not u.suppressed
end

function support.aa_weapons_covering(s: any, center: string, caller: string, viewer: string?, kind: string): { any }
	local kd = support.kind_data(kind)
	if not kd.air then
		return {}
	end
	local maneuver = f32(maneuver_of(kind, core.faction_for(s, caller)))
	local defender = core.opponent(caller)
	local out = {}
	for _, h in maps.sorted_hex_keys(s.units) do
		local u = s.units[h]
		if u.team == defender then
			local visible = (s.test_mode and viewer == "Player")
				or viewer == nil
				or vision.is_unit_visible(s, viewer, u.pos)
			if visible then
				local f = aa_fire(u)
				if f ~= nil then
					local range, hit_rate, attack = f[1], f[2], f[3]
					if dist(u.pos, center) <= range and hit_rate ~= 0 then
						-- 至少 1%：(hit_rate as f32 * maneuver).round().clamp(1,100)
						local hr = math.max(1, math.min(math.floor(f32(hit_rate * maneuver) + 0.5), 100))
						table.insert(out, {
							pos = u.pos, hit_rate = hr, attack = attack,
							ready = aa_interception_ready(u),
						})
					end
				end
			end
		end
	end
	return out
end

function support.aa_shooters_covering(s: any, center: string, caller: string, viewer: string?, kind: string): { any }
	local out = {}
	for _, sh in support.aa_weapons_covering(s, center, caller, viewer, kind) do
		if sh.ready then
			table.insert(out, sh)
		end
	end
	return out
end

-- AI 评估：攻击机受创/被击落概率（f32 概率分布逐次卷积）
function support.aa_risk(s: any, center: string, caller: string, kind: string): (number, number)
	local d = { 1.0 }
	for _, sh in support.aa_shooters_covering(s, center, caller, caller, kind) do
		local cmp = if sh.attack > support.SUPPORT_AIRCRAFT_ARMOR then 1.0
			elseif sh.attack == support.SUPPORT_AIRCRAFT_ARMOR then 0.5
			else 0.0
		local damage = f32(f32(cmp * sh.hit_rate) / 100.0)
		local nextv = {}
		for i = 1, #d + 1 do
			nextv[i] = 0.0
		end
		for i, p in d do
			nextv[i] = f32(nextv[i] + f32(p * f32(1.0 - damage)))
			nextv[i + 1] = f32(nextv[i + 1] + f32(p * damage))
		end
		d = nextv
	end
	local hp = support.SUPPORT_AIRCRAFT_HP
	local damaged = d[hp] or 0.0 -- 0 基 dist[hp-1]
	local lost = 0.0
	for i = hp + 1, #d do
		lost = f32(lost + d[i])
	end
	return damaged, lost
end

-- ---------------------------------------------------------------------------
-- 打击目标挑选（support.rs strike_targets / sort_strike_targets）
-- ---------------------------------------------------------------------------

function support.strike_targets(s: any, kind: string, center: string, caller: string): { any }
	local targets = {}
	for _, h in support.support_blast(s, kind, center) do
		local g = s.units[h]
		if g ~= nil and g.team ~= caller then
			table.insert(targets, { h = h, u = g })
		end
		local a = s.air_units[h]
		if a ~= nil and a.team ~= caller then
			table.insert(targets, { h = h, u = a })
		end
	end
	-- 先整体洗牌再稳定排序（优先级相同者随机先后）
	ops.rng.shuffle(s.rng, targets)
	local decorated = {}
	for i, t in targets do
		local u = t.u
		local prio, key
		if catalog.is_foot(core.kind_of(u)) then
			prio, key = 1, -u.hp
		else
			prio, key = 0, -core.recruit_cost(u)
		end
		decorated[i] = { prio = prio, key = key, idx = i, t = t }
	end
	table.sort(decorated, function(a, b)
		if a.prio ~= b.prio then
			return a.prio < b.prio
		end
		if a.key ~= b.key then
			return a.key < b.key
		end
		return a.idx < b.idx
	end)
	local out = {}
	local maxt = support.kind_data(kind).max_targets
	for i = 1, math.min(#decorated, maxt) do
		out[i] = decorated[i].t
	end
	return out
end

-- ---------------------------------------------------------------------------
-- 落地结算（support.rs resolve_support/land_*/apply_strike_hit）
-- ---------------------------------------------------------------------------

-- 压制层数：100% = 1 层，余数按概率叠 1 层（RNG：rem>0 时 roll）
local function support_suppression_stacks(s: any, pct: number): number
	local stacks = pct // 100
	local rem = pct % 100
	if rem > 0 and ops.rng.range_i32(s.rng, 0, 100) < rem then
		stacks += 1
	end
	return math.max(stacks, 1)
end

local function raise_support_surcharge(s: any, team: string, kind: string, multiplier: number)
	if s.support_surcharge[team] == nil then
		s.support_surcharge[team] = {}
	end
	local cur = s.support_surcharge[team][kind] or 1.0
	s.support_surcharge[team][kind] = math.max(cur, multiplier)
end

-- 师属炮兵单发命中率（70/55/40 + 森林/楼房/闪避）
function support.artillery_hit_rate(s: any, target: any, at: string, d: number): number
	local rate = if d == 0 then 70 elseif d == 1 then 55 else 40
	local m = s.map
	if set_of(m.forests)[at] then
		rate = rate * 4 // 5
	elseif set_of(m.buildings)[at] and not target.rooftop then
		rate = rate * 3 // 5
	end
	local ev = catalog.stats(core.kind_of(target), "Us").evasion_pct
	if ev ~= 100 then
		rate = rate * ev // 100
	end
	return rate
end

-- 伤害结算：受创/被摧毁/被护甲挡下（apply_strike_hit）
local function apply_strike_hit(s: any, at: string, air: boolean, atk: number, damage: number, hit: boolean, armor_block: boolean, cause: string): any
	if not hit then
		return { t = "Miss" }
	end
	if armor_block then
		return { t = "Deflected" }
	end
	local u = if air then s.air_units[at] else s.units[at]
	if u == nil then
		return { t = "Miss" }
	end
	if atk < armor_of(u) then
		return { t = "TooArmored" }
	end
	local hp_before = u.hp
	u.hp -= damage
	if u.hp > 0 then
		local d = { hex = at, team = u.team, kind = u.kind, label = u.label, hp_before = hp_before }
		put_unit(s, u)
		return { t = "Damaged", d = d }
	end
	local k = { hex = at, team = u.team, kind = u.kind, label = u.label, hp_before = hp_before }
	local pnames = {}
	for _, p in u.passengers do
		table.insert(pnames, core.name_with_label(p))
	end
	events.note_kill(s, u, nil, cause)
	events.remove_unit_in_layer(s, at, air)
	local extra = if #pnames == 0 then ""
		else "，搭载的" .. table.concat(pnames, "、") .. "也随之阵亡"
	return { t = "Destroyed", k = k, extra = extra }
end

local function report_push(rep: any, name: string, roll: number, rate: number, damage: number, outcome: any)
	local text
	if outcome.t == "Miss" then
		text = string.format("%s: 未命中%d/%d", name, roll, rate)
	elseif outcome.t == "Deflected" then
		text = string.format("%s: 命中%d/%d 但被护甲抵挡", name, roll, rate)
	elseif outcome.t == "TooArmored" then
		text = string.format("%s: 命中%d/%d 但被护甲挡下", name, roll, rate)
	elseif outcome.t == "Damaged" then
		text = string.format("%s: 命中%d/%d 受创(剩%d)", name, roll, rate,
			math.max(outcome.d.hp_before - damage, 0))
		table.insert(rep.damaged, outcome.d)
	else
		table.insert(rep.killed, outcome.k)
		text = string.format("%s: 命中%d/%d 被摧毁%s", name, roll, rate, outcome.extra)
	end
	table.insert(rep.parts, text)
end

local function report_text(rep: any, suppressed: { string }): string
	local text = if #rep.parts == 0 then "范围内无目标" else table.concat(rep.parts, "；")
	if #suppressed > 0 then
		text ..= "（压制：" .. table.concat(suppressed, "、") .. "）"
	end
	return text
end

local function new_report(): any
	return { parts = {}, killed = {}, damaged = {} }
end

local function push_strike(s: any, req: any, blast: { string }, targets: { string }, rep: any, aa_shots: { any }, aircraft_lost: boolean, accuracy_pct: number)
	ui_push(s, { Strike = {
		team = req.team,
		kind = req.kind,
		center = req.target,
		blast = blast,
		targets = targets,
		killed_units = rep.killed,
		damaged_units = rep.damaged,
		aa_shots = aa_shots,
		aircraft_lost = aircraft_lost,
		accuracy_pct = accuracy_pct,
	} })
end

-- 烟幕落地：半径 3 烟幕 2 回合；无伤害/压制/防空
local function land_artillery_smoke(s: any, req: any)
	local center = req.target
	local blast = support.support_blast(s, "ArtillerySmoke", center)
	for _, h in blast do
		s.smoke[h] = 2
	end
	core.elog(s, string.format("☁ %s%s @%s（%d 格）：烟幕持续 2 回合",
		core.team_cn(req.team), support.kind_data("ArtillerySmoke").name, hex_label(center), #blast))
	push_strike(s, req, blast, {}, new_report(), {}, false, 100)
end

-- 炮兵火力覆盖：波及所有地面单位（含己方）；压制敌方地面 armor<2
local function land_artillery(s: any, req: any)
	local center = req.target
	local blast = support.support_blast(s, "Artillery", center)
	local atk = support.kind_data("Artillery").attack
	local damage = support.kind_data("Artillery").damage
	-- 先全部掷骰（roll + 护甲抵挡 RNG）
	local rolls = {}
	for _, h in blast do
		local u = s.units[h]
		if u ~= nil then
			local rate = support.artillery_hit_rate(s, u, h, dist(center, h))
			local name = core.name_with_label(u)
			local armor = armor_of(u)
			local roll = ops.rng.range_i32(s.rng, 0, 100)
			local hit = roll < rate
			local armor_block = hit and combat.armor_deflects(s, atk, armor)
			table.insert(rolls, { h = h, name = name, roll = roll, rate = rate, hit = hit, block = armor_block })
		end
	end
	-- 压制（无论是否命中）
	local suppressed_names = {}
	for _, h in blast do
		local u = s.units[h]
		if u ~= nil and u.team ~= req.team and armor_of(u) < 2 then
			local stacks = support_suppression_stacks(s, support.kind_data("Artillery").suppression_pct)
			add_suppression(u, stacks)
			table.insert(suppressed_names, core.name_with_label(u))
		end
	end
	local rep = new_report()
	for _, r in rolls do
		local outcome = apply_strike_hit(s, r.h, false, atk, damage, r.hit, r.block, "Artillery")
		report_push(rep, r.name, r.roll, r.rate, damage, outcome)
	end
	core.elog(s, string.format("💥 %s%s @%s（%d 格）：%s",
		core.team_cn(req.team), support.kind_data("Artillery").name,
		hex_label(center), #blast, report_text(rep, suppressed_names)))
	push_strike(s, req, blast, {}, rep, {}, false, 100)
end

-- 防空判定：每件能开火的武器对攻击机做一次命中判定
local function resolve_aa_fire(s: any, req: any): ({ any }, { string })
	local shooters = support.aa_shooters_covering(s, req.target, req.team, nil, req.kind)
	local shots, parts = {}, {}
	local hp = support.SUPPORT_AIRCRAFT_HP
	for _, sh in shooters do
		local u = s.units[sh.pos]
		if u ~= nil then
			local name = core.name_with_label(u)
			local roll = ops.rng.range_i32(s.rng, 0, 100)
			local hit = roll < sh.hit_rate
			local block = hit and combat.armor_deflects(s, sh.attack, support.SUPPORT_AIRCRAFT_ARMOR)
			local damaged = hit and not block and sh.attack > support.SUPPORT_AIRCRAFT_ARMOR
			local outcome = if damaged then "命中，攻击机受损"
				elseif hit and block then "命中，但被机体装甲抵挡"
				elseif hit then "命中，但未能击穿机体装甲"
				else "未命中"
			table.insert(parts, string.format("%s %d/%d %s", name, roll, sh.hit_rate, outcome))
			table.insert(shots, { shooter = sh.pos, hit = hit, damaged = damaged })
			if damaged then
				hp -= 1
				if hp <= 0 then
					break
				end
			end
		end
	end
	return shots, parts
end

-- 空中支援（机炮/制导炸弹）落地
local function land_air_support(s: any, req: any)
	local kind = req.kind
	local kd = support.kind_data(kind)
	local center = req.target
	local blast = support.support_blast(s, kind, center)
	local atk = kd.attack
	local base_rate = kd.fixed_hit_rate or 100
	local aircraft = aircraft_of(kind, core.faction_for(s, req.team))

	local unready_aa = 0
	for _, sh in support.aa_weapons_covering(s, center, req.team, nil, kind) do
		if not sh.ready then
			unready_aa += 1
		end
	end
	local aa_shots, aa_parts = resolve_aa_fire(s, req)
	local hits = 0
	for _, sh in aa_shots do
		if sh.damaged then
			hits += 1
		end
	end
	local aa_text = ""
	if #aa_parts > 0 then
		aa_text = string.format("遭 %d 件防空武器射击（%s）", #aa_parts, table.concat(aa_parts, "、"))
	end
	if unready_aa > 0 then
		local note = string.format("%d 件防空武器因上一回合行动或被压制未能开火", unready_aa)
		if aa_text == "" then
			aa_text = note
		else
			aa_text ..= "；另有 " .. note
		end
	end

	if hits >= support.SUPPORT_AIRCRAFT_HP then
		-- 击落：没有对地攻击，下次同种呼叫 ×2
		raise_support_surcharge(s, req.team, kind, support.SUPPORT_SURCHARGE_LOST)
		core.elog(s, string.format("✈ %s%s @%s：%s %s，被防空火力击落，未能实施打击；下次呼叫点数 ×%d",
			core.team_cn(req.team), kd.name, hex_label(center), aircraft, aa_text,
			math.floor(support.SUPPORT_SURCHARGE_LOST)))
		push_strike(s, req, blast, {}, new_report(), aa_shots, true, 0)
		return
	end

	local shots = #aa_shots
	local rate = fold_pct(base_rate, shots)
	local accuracy_pct = fold_pct(100, shots)
	local aa_note = ""
	if shots > 0 then
		if hits > 0 then
			raise_support_surcharge(s, req.team, kind, support.SUPPORT_SURCHARGE_DAMAGED)
		end
		aa_note = string.format("%s %s；%s，对地命中率 %d%%→%d%%；",
			aircraft, aa_text, if hits > 0 then "攻击机受损" else "攻击机完好", base_rate, rate)
	elseif unready_aa > 0 then
		aa_note = aa_text .. "；"
	end

	local picked = support.strike_targets(s, kind, center, req.team)
	-- 先全部掷骰
	local rolls = {}
	for _, t in picked do
		local u = t.u
		local air = catalog.is_air(core.kind_of(u))
		local armor = armor_of(u)
		local roll = ops.rng.range_i32(s.rng, 0, 100)
		local hit = roll < rate
		local armor_block = hit and combat.armor_deflects(s, atk, armor)
		table.insert(rolls, { h = t.h, air = air, roll = roll, hit = hit, block = armor_block })
	end
	local rep = new_report()
	local attacked = {}
	local suppressed_names = {}
	for _, r in rolls do
		table.insert(attacked, r.h)
		local u = if r.air then s.air_units[r.h] else s.units[r.h]
		local name = if u ~= nil then core.name_with_label(u) else ""
		local outcome = apply_strike_hit(s, r.h, r.air, atk, kd.damage, r.hit, r.block, "AirStrike")
		report_push(rep, name, r.roll, rate, kd.damage, outcome)
		-- 被攻击的步兵只要还活着，无论是否命中都会被压制
		local su = if r.air then s.air_units[r.h] else s.units[r.h]
		if su ~= nil and catalog.is_foot(core.kind_of(su)) then
			local stacks = support_suppression_stacks(s, kd.suppression_pct)
			add_suppression(su, stacks)
			put_unit(s, su)
			table.insert(suppressed_names, core.name_with_label(su))
		end
	end
	core.elog(s, string.format("✈ %s%s @%s（%d 格）：%s%s",
		core.team_cn(req.team), kd.name, hex_label(center), #blast, aa_note,
		report_text(rep, suppressed_names)))
	push_strike(s, req, blast, attacked, rep, aa_shots, false, accuracy_pct)
end

local function land_support(s: any, req: any)
	if req.kind == "Artillery" then
		land_artillery(s, req)
	elseif req.kind == "ArtillerySmoke" then
		land_artillery_smoke(s, req)
	else
		land_air_support(s, req)
	end
end

-- 让 team 上一回合呼叫的全部支援落地（炮击/烟幕 → 机炮 → 制导炸弹；稳定排序）
function support.resolve_support(s: any, team: string)
	local due = {}
	for _, r in s.support_pending or {} do
		if r.team == team then
			table.insert(due, r)
		end
	end
	local decorated = {}
	for i, r in due do
		decorated[i] = { p = support.kind_data(r.kind).priority, idx = i, r = r }
	end
	table.sort(decorated, function(a, b)
		if a.p ~= b.p then
			return a.p < b.p
		end
		return a.idx < b.idx
	end)
	local keep = {}
	for _, r in s.support_pending or {} do
		if r.team ~= team then
			table.insert(keep, r)
		end
	end
	s.support_pending = keep
	for _, d in decorated do
		land_support(s, d.r)
	end
end

return support
