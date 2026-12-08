-- R2 定向自检钩子（eval op="eval" args={"module":"rules.test_r2", ...}）。
-- 覆盖 wire 操作暂时无法直接触达的内部函数：
--   keypoints.check_turn_victory（旧版仅由 begin_turn 调用，回合批次未移植）
--   keypoints.capture_keypoint / controls_all_keypoints / player_victory_rule
--   supply.in_hq_supply_area
-- 这些 action 在传入的快照副本上直接调用规则函数，返回受影响字段，
-- 供 tests/test_r2.py 做定向期望值自检（非差分；差分经 move_unit/resupply_at_hq 间接触达）。

local keypoints = require("rules.keypoints")
local supply = require("rules.supply")

local M = {}

function M.run(args: any): any
	local action = args.action
	if action == "check_turn_victory" then
		local s = args.state
		keypoints.check_turn_victory(s)
		return { winner = s.winner, log = s.event_log, events = s.battle_events }
	end
	if action == "capture" then
		local s = args.state
		keypoints.capture_keypoint(s, args.u, args.to)
		return { winner = s.winner, keypoints = s.keypoints, log = s.event_log, events = s.battle_events }
	end
	if action == "controls_all" then
		return keypoints.controls_all_keypoints(args.state, args.team)
	end
	if action == "victory_rule" then
		return keypoints.player_victory_rule(args.state)
	end
	if action == "in_hq_area" then
		return supply.in_hq_supply_area(args.state, args.team, args.unit_h)
	end
	error("unknown action: " .. tostring(action))
end

return M