-- v2 入口：逐字移植 ai/src/v2/mod.rs + ai/src/lib.rs（take_turn 前置 call_support）。
-- 产物 = v2（非 deep-search）：回合内视野缓存；army<=24 启用整队搜索，否则贪心；overkill=true。
local core = require("rules.core")
local vision = require("rules.vision")
local U = require("ai.v2.util")
local plan = require("ai.v2.plan")
local strategic = require("ai.v2.strategic")
local S = require("ai.v2.support_ref")

local M = {}

local FAST_SEARCH_MAX_UNITS = 24

function M.run_ai_turn(s: any, team: string, log: { string })
	-- 视野缓存（回合内固定）
	local visible = vision.vision(s, team).enemy_units
	if s.vis_cache == nil then
		s.vis_cache = {}
	end
	s.vis_cache[team] = { s.turn, visible }
	local army = #core.units_of(s, team)
	local search = army <= FAST_SEARCH_MAX_UNITS
	local overkill = true
	plan.run_turn_mode(s, team, log, search, overkill)
end

function M.take_turn(s: any, team: string): { string }
	local log = {}
	-- 与玩家同一套规则：回合开始先决定是否呼叫战术支援
	local support_log = S.call_support(s, team)
	for _, l in support_log do
		log[#log + 1] = l
	end
	M.run_ai_turn(s, team, log)
	return log
end

function M.deploy(s: any, team: string): { string }
	return strategic.deploy_initial(s, team)
end

return M
