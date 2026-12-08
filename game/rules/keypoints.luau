-- 据点占领与胜负判定：逐字移植旧版
--   rules/src/game/turn.rs（capture_keypoint/check_turn_victory/declare_winner）
--   rules-protocol/src/queries.rs（controls_all_keypoints/player_victory_rule）
-- VictoryRule JSON：{"mode":"capture_all_immediate"} /
--   {"mode":"capture_all_before_turn","turn":N} / {"mode":"hold_all_at_turn","turn":N} /
--   {"mode":"hold_any_at_end"}（serde tag="mode" rename_all="snake_case"）。
-- Keypoint JSON：{owner, controller, center}。
-- 本模块无 RNG 调用点。

local catalog = require("content.catalog")
local core = require("rules.core")

local keypoints = {}

-- Team.cn()（content/src/unit.rs）：Player="玩家" / Ai="AI"
function keypoints.team_cn(team: string): string
	if team == "Player" then
		return "玩家"
	end
	return "AI"
end

local function hex_label(h: string): string
	local q, r = h:match("^(-?%d+),(-?%d+)$")
	return ops.hex.label(tonumber(q), tonumber(r))
end

-- 蓝方胜利条件（非战役地图缺省 = 占领全部即胜；旧 player_victory_rule）
function keypoints.player_victory_rule(s: any): any
	local c = s.custom
	if c ~= nil and c.player_victory ~= nil then
		return c.player_victory
	end
	return { mode = "capture_all_immediate" }
end

-- 是否带回合期限（A/B 类；旧 VictoryRule::has_deadline）
function keypoints.has_deadline(rule: any): boolean
	return rule.mode == "capture_all_before_turn" or rule.mode == "hold_all_at_turn"
end

-- 某方是否控制全部关键据点（不含大本营；无关键据点时恒 false）
function keypoints.controls_all_keypoints(s: any, team: string): boolean
	local n = 0
	for _, kp in s.keypoints or {} do
		if not kp.center then
			n += 1
			if kp.controller ~= team then
				return false
			end
		end
	end
	return n > 0
end

-- 记录胜者并写入日志/战报（幂等；旧 declare_winner）
function keypoints.declare_winner(s: any, team: string, reason: string)
	if s.winner ~= nil then
		return
	end
	s.winner = team
	core.elog(s, string.format("🏆 %s %s，游戏胜利！", keypoints.team_cn(team), reason))
	core.push_battle_event(s, { Victory = { winner = team, reason = reason } })
end

-- 回合推进后的胜利检查（旧 check_turn_victory；由 begin_turn 调用，回合批次接线）
function keypoints.check_turn_victory(s: any)
	if s.winner ~= nil then
		return
	end
	-- 地图上没有任何关键据点（非大本营）时无从判定，不能把蓝方判负
	local any_objective = false
	for _, kp in s.keypoints or {} do
		if not kp.center then
			any_objective = true
			break
		end
	end
	if not any_objective then
		return
	end
	local t = s.turn
	local rule = keypoints.player_victory_rule(s)
	if rule.mode == "hold_all_at_turn" then
		local turn = rule.turn
		if turn > 0 and t == turn + 1 then
			if keypoints.controls_all_keypoints(s, "Player") then
				keypoints.declare_winner(s, "Player",
					string.format("第 %d 回合结束时仍控制全部关键据点", turn))
			else
				keypoints.declare_winner(s, "Ai",
					string.format("蓝方在第 %d 回合结束时未能控制全部关键据点", turn))
			end
		end
	elseif rule.mode == "capture_all_before_turn" then
		local turn = rule.turn
		if turn > 0 and t == turn + 1 then
			if keypoints.controls_all_keypoints(s, "Player") then
				keypoints.declare_winner(s, "Player",
					string.format("第 %d 回合结束时控制全部关键据点", turn))
			else
				keypoints.declare_winner(s, "Ai",
					string.format("蓝方未能在第 %d 回合结束前占领全部关键据点", turn))
			end
		end
	end
end

-- 检查并执行据点占领（旧 capture_keypoint；move_unit 到达后调用）。
-- 陆军踏入敌方控制的据点/大本营格即占领；空中单位不能占领。
function keypoints.capture_keypoint(s: any, u: any, to: string)
	local k = core.kind_of(u)
	if catalog.is_air(k) then
		return
	end
	local kp = (s.keypoints or {})[to]
	if kp == nil then
		return
	end
	if kp.controller == u.team then
		return
	end
	local old = kp.controller
	kp.controller = u.team
	local center = kp.center
	local what = if center then "大本营" else "关键据点"
	core.elog(s, string.format("⚑ %s 的%s 占领了%s的%s %s",
		keypoints.team_cn(u.team), core.name_with_label(u),
		keypoints.team_cn(old), what, hex_label(to)))
	core.push_battle_event(s, { Keypoint = {
		hex = to,
		center = center,
		from = old,
		to = u.team,
		by_label = u.label,
		by_kind = catalog.kind_json(k),
	} })
	if center or not keypoints.controls_all_keypoints(s, u.team) then
		return
	end
	-- 某方已控制全部关键据点
	if u.team == "Ai" then
		-- 只有无回合期限的胜利条件才在这里立即判负（A/B 类到期结算交给 check_turn_victory）
		if not keypoints.has_deadline(keypoints.player_victory_rule(s)) then
			keypoints.declare_winner(s, "Ai", "红方控制全部关键据点，蓝方已无法达成胜利条件")
		end
		return
	end
	local rule = keypoints.player_victory_rule(s)
	if rule.mode == "capture_all_immediate" or rule.mode == "hold_any_at_end" then
		local total = 0
		for _, kp2 in s.keypoints or {} do
			if not kp2.center then
				total += 1
			end
		end
		keypoints.declare_winner(s, u.team, string.format("同时控制全部 %d 个关键据点", total))
	elseif rule.mode == "capture_all_before_turn" then
		local turn = rule.turn
		if turn <= 0 or s.turn <= turn then
			keypoints.declare_winner(s, u.team,
				string.format("第 %d 回合前占领全部关键据点", math.max(turn, s.turn)))
		end
	end
	-- hold_all_at_turn：留待回合检查
end

return keypoints