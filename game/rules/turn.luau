-- 回合推进：逐字移植 rules/src/game/turn.rs
--   begin_turn（回合标记/烟雾衰减/接触清空/sustain 收入/check_turn_victory/notices/
--   display_suppression 清理/grant_support_income/resolve_support/压制结算+行动刷新/refresh_ghosts）
--   apply_difficulty_start/set_difficulty_live
-- re-export：enable_sustain（supply）、prune_fog_fire_marks（vision）、
--   declare_winner/check_turn_victory（keypoints）、start_sustain_multiplayer（deployment）。
-- 查询段（decisions.rs）：game_over/is_draw/can_retreat/defense_triggered/
--   sustain_assault_ready/purchase_cost/formation_anchors/test_placement_anchors。
-- 本模块无 RNG 调用点（支援落地的 RNG 在 rules.support）。
local catalog = require("content.catalog")
local core = require("rules.core")
local maps = require("content.maps")
local supply = require("rules.supply")
local vision = require("rules.vision")
local keypoints = require("rules.keypoints")
local support = require("rules.support")
local deployment = require("rules.deployment")
local events = require("rules.events")

local turn = {}

local function dist(a: string, b: string): number
	local q1, r1 = a:match("^(-?%d+),(-?%d+)$")
	local q2, r2 = b:match("^(-?%d+),(-?%d+)$")
	return ops.hex.distance(tonumber(q1), tonumber(r1), tonumber(q2), tonumber(r2))
end

-- ---------------------------------------------------------------------------
-- begin_turn（turn.rs 346-445，逐字顺序）
-- ---------------------------------------------------------------------------

function turn.begin_turn(s: any, team: string)
	local previous_team = s.phase
	-- 已有事件时打回合标记
	if #s.event_log > 0 then
		local t = if team == "Player" then s.turn + 1 else s.turn
		core.elog(s, string.format("== 第 %d 回合 · %s 行动 ==", t, core.team_cn(team)))
	end
	-- 每回合（玩家阶段）烟雾衰减 1 回合、清除接触发现
	if team == "Player" then
		for h, r in pairs(s.smoke or {}) do
			r -= 1
			if r > 0 then
				s.smoke[h] = r
			else
				s.smoke[h] = nil
			end
		end
		s.revealed_by_contact = {}
	end
	s.phase = team
	if team == "Player" then
		s.turn += 1
		-- 可持续部署：双方获得部署点数
		if s.sustain then
			for _, t2 in { "Player", "Ai" } do
				local per = (s.sustain_per_turn or {})[t2] or 0
				local cur = s.recruit_points[t2] or 0
				s.recruit_points[t2] = cur + per
				core.elog(s, string.format("🛠 %s 获得 %d 部署点数（当前累计 %d）",
					core.team_cn(t2), per, cur + per))
			end
		end
		keypoints.check_turn_victory(s)
	end
	-- 本回合提示先清空
	s.notices[team] = nil
	-- UI 压制圆点：上一方回合结束时清除其圆点
	if previous_team ~= team then
		for _, u in core.board_units(s) do
			if u.team == previous_team then
				u.display_suppression = 0
				for _, p in u.passengers do
					p.display_suppression = 0
				end
			end
		end
	end
	-- 战术支援：先发放点数，再让上一回合呼叫的支援落地
	if not s.test_support_free then
		support.grant_support_income(s, team)
	end
	support.resolve_support(s, team)
	-- 压制生效：新回合行动次数 -压制层数（最低 0；持续 1 回合后清除）
	local suppressed_note = {}
	for _, u in core.board_units(s) do
		if u.team == team then
			u.actions_left = catalog.action_count(core.kind_of(u))
			local stacks = math.max(u.suppression_stacks or 0, 0)
			u.display_suppression = stacks
			if stacks > 0 then
				u.actions_left = math.max(u.actions_left - stacks, 0)
				u.suppression_stacks = 0
				u.suppressed = false
				table.insert(suppressed_note, string.format("%s（-%d）", core.name_with_label(u), stacks))
			end
			for _, p in u.passengers do
				p.actions_left = catalog.action_count(core.kind_of(p))
				local ps = math.max(p.suppression_stacks or 0, 0)
				p.display_suppression = ps
				if ps > 0 then
					p.actions_left = math.max(p.actions_left - ps, 0)
					p.suppression_stacks = 0
					p.suppressed = false
					table.insert(suppressed_note, string.format("%s（-%d）", core.name_with_label(p), ps))
				end
			end
		end
	end
	if #suppressed_note > 0 then
		local line = "💥 压制生效：" .. table.concat(suppressed_note, "、") .. " 本回合行动次数减少"
		core.elog(s, line)
		if s.notices[team] == nil then
			s.notices[team] = {}
		end
		table.insert(s.notices[team], line)
	end
	-- 刷新"最后已知敌方位置"
	vision.refresh_ghosts(s, team)
end

-- ---------------------------------------------------------------------------
-- 难度经济（turn.rs apply_difficulty_start/set_difficulty_live）
-- ---------------------------------------------------------------------------

function turn.apply_difficulty_start(s: any, difficulty: string)
	local eco = support.difficulty_economy(s, difficulty)
	for _, row in {
		{ "Player", eco.player_points, eco.player_income },
		{ "Ai", eco.ai_points, eco.ai_income },
	} do
		local team, points, income = row[1], row[2], row[3]
		local old_start = s.initial_points[team] or 0
		local cur = s.recruit_points[team] or 0
		local earned = math.max(cur - old_start, 0)
		local start = math.max(points, 0)
		s.recruit_points[team] = math.max(start + earned, 0)
		s.initial_points[team] = start
		if s.sustain then
			s.sustain_per_turn[team] = math.max(income, 0)
		end
	end
	s.ai_difficulty = difficulty
end

function turn.set_difficulty_live(s: any, difficulty: string)
	s.ai_difficulty = difficulty
	if s.sustain then
		local eco = support.difficulty_economy(s, difficulty)
		s.sustain_per_turn.Player = math.max(eco.player_income, 0)
		s.sustain_per_turn.Ai = math.max(eco.ai_income, 0)
	end
end

-- ---------------------------------------------------------------------------
-- re-export
-- ---------------------------------------------------------------------------

turn.enable_sustain = supply.enable_sustain
turn.prune_fog_fire_marks = vision.prune_fog_fire_marks
turn.declare_winner = keypoints.declare_winner
turn.check_turn_victory = keypoints.check_turn_victory
turn.start_sustain_multiplayer = deployment.start_sustain_multiplayer

-- ---------------------------------------------------------------------------
-- 查询（decisions.rs；R5 queries 批次可 re-export）
-- ---------------------------------------------------------------------------

function turn.game_over(s: any): boolean
	if s.deploying then
		return false
	end
	if s.test_mode then
		return s.winner ~= nil
	end
	if s.winner ~= nil then
		return true
	end
	if not s.sustain then
		return not events.team_alive(s, "Player") or not events.team_alive(s, "Ai")
	end
	return s.winner ~= nil
end

function turn.is_draw(s: any): boolean
	if s.test_mode then
		return false
	end
	local has_objectives = false
	for _, kp in s.keypoints or {} do
		if not kp.center then
			has_objectives = true
			break
		end
	end
	if has_objectives and keypoints.has_deadline(keypoints.player_victory_rule(s)) then
		return false
	end
	return s.turn >= 20 and s.turn - s.last_kill_turn >= 20
end

function turn.can_retreat(s: any, team: string, pos: string): boolean
	local u = core.unit_at(s, pos)
	if u == nil then
		return false
	end
	return u.team == team
		and not catalog.rules(core.kind_of(u)).headquarters
		and deployment.in_deploy_zone(s, team, pos)
end

function turn.defense_triggered(s: any, team: string): boolean
	if not s.sustain then
		return false
	end
	local cfg = (s.ai_configs or {})[team]
	local radius = if cfg ~= nil then cfg.defend_radius else 8
	local hq = supply.hq_pos(s, team)
	if hq == nil then
		return false
	end
	for _, e in core.units_of(s, core.opponent(team)) do
		if vision.is_unit_visible(s, team, e.pos) and dist(e.pos, hq) <= radius then
			return true
		end
	end
	return false
end

function turn.sustain_assault_ready(s: any, team: string): boolean
	if not s.sustain then
		return false
	end
	local cfg = (s.ai_configs or {})[team]
	local gap = if cfg ~= nil then cfg.assault_gap else 10
	local opp = core.opponent(team)
	local init = s.initial_points[opp] or 0
	local lost = s.killed_value[opp] or 0
	return lost >= math.max(init - gap, 0)
end

-- ---------------------------------------------------------------------------
-- 整排查询助手（deployment.luau 的 formations/formation_index 为局部函数，
-- 此处按同一语义实现；platoon.rs discounted/cost）
-- ---------------------------------------------------------------------------

local function formations(s: any, team: string): { any }
	local f = core.faction_for(s, team)
	return (s.platoons or {})[if f == "Ru" then "ru" else "us"] or {}
end

local function formation_index(s: any, team: string, kind: any): number?
	for i, p in formations(s, team) do
		local g = p.groups[1]
		if g ~= nil and catalog.parse_kind(g.kind).id == kind.id then
			return i - 1
		end
	end
	return nil
end

local function discounted(total: number): number
	return (total * 7 + 9) // 10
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

-- purchase_cost（decisions.rs 853-869）
function turn.purchase_cost(s: any, team: string, kind: any, cargo: { any }): (number?, string?)
	if s.platoon_recruitment then
		local index = formation_index(s, team, kind)
		if index == nil then
			return nil, "该兵种没有独立的排编制"
		end
		if #cargo > 0 then
			return nil, "整排使用编制内的载员"
		end
		return platoon_cost(formations(s, team)[index + 1], core.faction_for(s, team)), nil
	end
	return deployment.loaded_recruit_cost_for(kind, core.faction_for(s, team), cargo)
end

-- formation_anchors（decisions.rs 17-32）
function turn.formation_anchors(s: any, team: string, index: number): { string }
	local p = formations(s, team)[index + 1]
	if p == nil then
		return {}
	end
	local out = {}
	if s.test_mode then
		for row = 0, s.map.rows - 1 do
			for col = 0, s.map.cols - 1 do
				local h = maps.axial_key(col, row)
				if deployment.formation_cells(s, p, h, nil) ~= nil then
					table.insert(out, h)
				end
			end
		end
		return out
	end
	local zone = deployment.platoon_cells(s, team)
	local zoneset = {}
	for _, h in zone do
		zoneset[h] = true
	end
	for _, h in zone do
		if deployment.formation_cells(s, p, h, zoneset) ~= nil then
			table.insert(out, h)
		end
	end
	return out
end

-- test_placement_anchors（decisions.rs 35-57）
function turn.test_placement_anchors(s: any, team: string, kind: any, placement: string): { string }
	local out = {}
	if not s.test_mode then
		return out
	end
	if placement == "Platoon" then
		local index = formation_index(s, team, kind)
		if index == nil then
			return {}
		end
		return turn.formation_anchors(s, team, index)
	end
	for row = 0, s.map.rows - 1 do
		for col = 0, s.map.cols - 1 do
			local h = maps.axial_key(col, row)
			if deployment.check_test_cell(s, kind, h) == nil then
				table.insert(out, h)
			end
		end
	end
	return out
end

return turn
