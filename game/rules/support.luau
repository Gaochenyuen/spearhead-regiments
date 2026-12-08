-- 战术支援：逐字移植 rules/src/game/support.rs + rules-protocol/src/support.rs
--   + decisions.rs（validate_support/support_blast/aa_weapons_covering/aa_shooters_covering）
--   + queries.rs（support_points/support_cost/support_surcharge/support_income/difficulty_economy/air_raid_*）
-- RNG 调用点（逐字顺序）：
--   land_artillery：blast 序每地面单位 roll(0..100) + armor_deflects(atk==armor 时)；
--     随后 blast 序每敌方地面 armor<2 单位 suppression_stacks(rem>0 时 roll)。
--   land_air_support：resolve_aa_fire 每射手 roll + armor_deflects(attack==3 时)；
--     strike_targets shuffle；每 picked 目标 roll + armor_deflects；
--     结算序每目标压制 stacks(rem>0 时 roll)。
-- 错误约定 return nil, err；wire {Ok}/{Err} 由分发包装。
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

function support.kind_data(kind: string): any error("TODO") end
function support.support_points(s: any, team: string): number error("TODO") end
function support.support_surcharge(s: any, team: string, kind: string): number error("TODO") end
function support.support_cost(s: any, team: string, kind: string): number error("TODO") end
function support.difficulty_economy(s: any, difficulty: string): any error("TODO") end
function support.support_income(s: any): number error("TODO") end
function support.air_raid_hit_rate(kind: string, shots: number): number error("TODO") end
function support.air_raid_accuracy(shots: number): number error("TODO") end
function support.support_blast(s: any, kind: string, center: string): { string } error("TODO") end
function support.validate_support(s: any, team: string, kind: string, target: string): string? error("TODO") end
function support.call_support(s: any, team: string, kind: string, target: string): (any?, string?) error("TODO") end
function support.grant_support_income(s: any, team: string) error("TODO") end
function support.artillery_hit_rate(s: any, target: any, at: string, dist: number): number error("TODO") end
function support.aa_weapons_covering(s: any, center: string, caller: string, viewer: string?, kind: string): { any } error("TODO") end
function support.aa_shooters_covering(s: any, center: string, caller: string, viewer: string?, kind: string): { any } error("TODO") end
function support.strike_targets(s: any, kind: string, center: string, caller: string): { any } error("TODO") end
function support.resolve_support(s: any, team: string) error("TODO") end
function support.aa_risk(s: any, center: string, caller: string, kind: string): (number, number) error("TODO") end

return support
