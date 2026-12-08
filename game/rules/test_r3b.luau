-- R3b 定向自检钩子（eval op="eval" args={"module":"rules.test_r3b", ...}）。
-- wire ops 已经 main 分发覆盖；此钩子暴露内部函数供定向期望值自检：
--   resolve_support / grant_support_income / strike_targets / aa_risk /
--   difficulty_economy / support_cost / air_raid_hit_rate。
-- 约定：args.state 为操作前快照副本；返回受影响字段或查询值。

local support = require("rules.support")
local catalog = require("content.catalog")

local M = {}

function M.run(args: any): any
	local action = args.action
	local s = args.state
	if action == "resolve_support" then
		support.resolve_support(s, args.team)
		return {
			pending = s.support_pending,
			smoke = s.smoke,
			log = s.event_log,
			surcharge = s.support_surcharge,
			units = s.units,
			air_units = s.air_units,
			events = s.ui_events,
			killed_hexes = s.killed_hexes,
			battle_events = s.battle_events,
		}
	end
	if action == "grant_support_income" then
		support.grant_support_income(s, args.team)
		return { points = s.support_points, log = s.event_log }
	end
	if action == "strike_targets" then
		local out = {}
		for i, t in support.strike_targets(s, args.kind, args.center, args.caller) do
			out[i] = { h = t.h, label = t.u.label, team = t.u.team }
		end
		return out
	end
	if action == "aa_risk" then
		local damaged, lost = support.aa_risk(s, args.center, args.caller, args.kind)
		return { damaged = damaged, lost = lost }
	end
	if action == "difficulty_economy" then
		return support.difficulty_economy(s, args.difficulty)
	end
	if action == "support_cost" then
		return support.support_cost(s, args.team, args.kind)
	end
	if action == "air_raid_hit_rate" then
		return {
			rate = support.air_raid_hit_rate(args.kind, args.shots),
			accuracy = support.air_raid_accuracy(args.shots),
		}
	end
	error("unknown action: " .. tostring(action))
end

return M
