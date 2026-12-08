-- 回合推进：逐字移植 rules/src/game/turn.rs
--   begin_turn（回合标记/烟雾衰减/接触清空/sustain 收入/check_turn_victory/notices/
--   display_suppression 清理/grant_support_income/resolve_support/压制结算+行动刷新/refresh_ghosts）
--   apply_difficulty_start/set_difficulty_live
-- re-export：enable_sustain（supply）、prune_fog_fire_marks（vision）、
--   declare_winner/check_turn_victory（keypoints）、start_sustain_multiplayer（deployment）。
-- 本模块无 RNG 调用点（RNG 全在 support.resolve_support 与 refresh_ghosts 无关）。
local catalog = require("content.catalog")
local core = require("rules.core")
local maps = require("content.maps")
local supply = require("rules.supply")
local vision = require("rules.vision")
local keypoints = require("rules.keypoints")
local support = require("rules.support")
local deployment = require("rules.deployment")

local turn = {}

function turn.begin_turn(s: any, team: string) error("TODO") end
function turn.apply_difficulty_start(s: any, difficulty: string) error("TODO") end
function turn.set_difficulty_live(s: any, difficulty: string) error("TODO") end

turn.enable_sustain = supply.enable_sustain
turn.prune_fog_fire_marks = vision.prune_fog_fire_marks
turn.declare_winner = keypoints.declare_winner
turn.check_turn_victory = keypoints.check_turn_victory
turn.start_sustain_multiplayer = deployment.start_sustain_multiplayer

-- 查询（decisions.rs；R5 queries 批次可 re-export）
function turn.game_over(s: any): boolean error("TODO") end
function turn.is_draw(s: any): boolean error("TODO") end
function turn.can_retreat(s: any, team: string, pos: string): boolean error("TODO") end
function turn.defense_triggered(s: any, team: string): boolean error("TODO") end
function turn.sustain_assault_ready(s: any, team: string): boolean error("TODO") end
function turn.purchase_cost(s: any, team: string, kind: any, cargo: { any }): (number?, string?) error("TODO") end
function turn.formation_anchors(s: any, team: string, index: number): { string } error("TODO") end
function turn.test_placement_anchors(s: any, team: string, kind: any, placement: string): { string } error("TODO") end

return turn
