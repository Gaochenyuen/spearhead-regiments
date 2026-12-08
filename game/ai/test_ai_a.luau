-- AI-A 测试钩子（eval module="ai.test_ai_a"）。仿 ai.test_ai_b 范式，但用 legacy。
-- 契约：{state=快照, ops=[{name="take_turn"/"deploy", team}...]} →
--   {results=[{name, logs, events}...], state=最终快照}。
local state = require("state")
local maps = require("content.maps")
local legacy = require("ai.legacy")

local M = {}

local function prepare(s: any): any
	if s.ui_events == nil then s.ui_events = {} end
	if s.deployed_platoons == nil then s.deployed_platoons = {} end
	if s.custom ~= nil then s.custom = maps.normalize(s.custom) end
	for _, layer in { "units", "air_units" } do
		for _, u in s[layer] or {} do
			if u.display_suppression == nil then u.display_suppression = 0 end
			for _, p in u.passengers or {} do
				if p.display_suppression == nil then p.display_suppression = 0 end
			end
		end
	end
	return s
end

function M.run(args: any): any
	local s = prepare(args.state)
	local results = {}
	for i, op in args.ops or {} do
		s.ui_events = {}
		local logs
		if op.name == "take_turn" then
			logs = legacy.take_turn(s, op.team)
		elseif op.name == "deploy" then
			logs = legacy.ai_deploy(s, op.team)
		else
			error("unknown op: " .. tostring(op.name))
		end
		results[i] = { name = op.name, logs = logs, events = s.ui_events }
	end
	return { results = results, state = state.to_snapshot(s) }
end

return M