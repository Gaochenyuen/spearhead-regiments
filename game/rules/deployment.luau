-- 部署/招募/增援/撤离/试验模式/战役预置：逐字移植旧版
--   rules/src/game/deployment.rs（全文 1003 行）
--   rules/src/game/scenario.rs（apply_campaign_setup/rebuild_deploy_regions）
--   rules/src/game/turn.rs（start_sustain_multiplayer；finish_deploy 的 begin_turn 为 TODO 桩）
--   rules-protocol/src/queries.rs（deploy_zone/deploy_cells/in_deploy_zone/reinforce_cells/zone_occupied）
--   rules/src/game/decisions.rs（platoon_cells/formation_cells/check_test_cell/check_recruit_terrain）
--   content/src/platoon.rs（discounted/cost/label/size/with_squad_loadout）
-- RNG 调用点（仅 spawn_keypoints，逐字顺序）：
--   range_usize(0..cands.len) → [seen 非空] range_usize(0..n) → [n>=2] range_usize(0..n-1)
-- 语义纪律：Team.cn=玩家/AI（keypoints.team_cn）；cargo_weight/can_load_cargo/night 等美制 quirk；
--   Hex 遍历一律 BTreeMap 序；错误约定 return nil, err（wire {Ok}/{Err} 由分发/测试钩子包装）。
-- 依赖：rules.events.remove_unit_inner（R3a）、rules.supply.hq_pos/enable_sustain（R2）、
--   rules.keypoints（R2）、rules.core（R1/R3a）。

local catalog = require("content.catalog")
local core = require("rules.core")
local maps = require("content.maps")
local supply = require("rules.supply")
local events = require("rules.events")
local keypoints = require("rules.keypoints")

local deployment = {}

-- ---------------------------------------------------------------------------
-- 区域/地形助手（queries.rs + decisions.rs）
-- ---------------------------------------------------------------------------

function deployment.deploy_zone(s: any, team: string): { number }
	error("TODO: deploy_zone")
end

function deployment.deploy_cells(s: any, team: string): { string }
	error("TODO: deploy_cells")
end

function deployment.in_deploy_zone(s: any, team: string, pos: string): boolean
	error("TODO: in_deploy_zone")
end

function deployment.reinforce_cells(s: any, team: string): { string }
	error("TODO: reinforce_cells")
end

function deployment.zone_occupied(s: any, team: string, h: string): boolean
	error("TODO: zone_occupied")
end

function deployment.check_recruit_terrain(s: any, kind: any, pos: string): string?
	error("TODO: check_recruit_terrain")
end

function deployment.check_test_cell(s: any, kind: any, pos: string): string?
	error("TODO: check_test_cell")
end

function deployment.platoon_cells(s: any, team: string): { string }
	error("TODO: platoon_cells")
end

function deployment.formation_cells(s: any, p: any, anchor: string, zone: any): { string }?
	error("TODO: formation_cells")
end

-- ---------------------------------------------------------------------------
-- 费用（unit.rs loaded_recruit_cost_for / platoon.rs discounted）
-- ---------------------------------------------------------------------------

function deployment.recruit_cost_for(k: any, faction: string): number
	error("TODO: recruit_cost_for")
end

function deployment.loaded_recruit_cost_for(k: any, faction: string, cargo: { any }): (number?, string?)
	error("TODO: loaded_recruit_cost_for")
end

function deployment.retreat_refund(u: any): number
	error("TODO: retreat_refund")
end

-- ---------------------------------------------------------------------------
-- 部署/招募/增援（deployment.rs）
-- ---------------------------------------------------------------------------

function deployment.deploy_unit(s: any, team: string, kind: any, pos: string): (string?, string?)
	error("TODO: deploy_unit")
end

function deployment.deploy_unit_with_cargo(s: any, team: string, kind: any, pos: string, cargo: { any }): (string?, string?)
	error("TODO: deploy_unit_with_cargo")
end

function deployment.reinforce_unit(s: any, team: string, kind: any, pos: string): (string?, string?)
	error("TODO: reinforce_unit")
end

function deployment.reinforce_unit_with_cargo(s: any, team: string, kind: any, pos: string, cargo: { any }): (string?, string?)
	error("TODO: reinforce_unit_with_cargo")
end

function deployment.reinforce_unit_now(s: any, team: string, kind: any, pos: string): (string?, string?)
	error("TODO: reinforce_unit_now")
end

function deployment.reinforce_unit_now_with_cargo(s: any, team: string, kind: any, pos: string, cargo: { any }): (string?, string?)
	error("TODO: reinforce_unit_now_with_cargo")
end

function deployment.recruit_unit(s: any, team: string, kind: any, pos: string): (string?, string?)
	error("TODO: recruit_unit")
end

function deployment.recruit_unit_with_cargo(s: any, team: string, kind: any, pos: string, cargo: { any }): (string?, string?)
	error("TODO: recruit_unit_with_cargo")
end

function deployment.undeploy_unit(s: any, team: string, pos: string): (number?, string?)
	error("TODO: undeploy_unit")
end

function deployment.retreat_unit(s: any, team: string, pos: string): (number?, string?)
	error("TODO: retreat_unit")
end

function deployment.btg_deploy(s: any, team: string, kind: any, pos: string, mid_battle: boolean): (any?, string?)
	error("TODO: btg_deploy")
end

function deployment.btg_deploy_with_cargo(s: any, team: string, kind: any, pos: string, mid_battle: boolean, cargo: { any }): (any?, string?)
	error("TODO: btg_deploy_with_cargo")
end

function deployment.btg_deploy_full(s: any, team: string, kind: any, pos: string, mid_battle: boolean, cargo: { any }, hp: number?): (any?, string?)
	error("TODO: btg_deploy_full")
end

-- ---------------------------------------------------------------------------
-- 整排招募（deployment.rs buy_platoon 系列 + platoon.rs）
-- ---------------------------------------------------------------------------

function deployment.buy_platoon(s: any, team: string, index: number, anchor: string): ({ string }?, string?)
	error("TODO: buy_platoon")
end

function deployment.buy_platoon_with_loadout(s: any, team: string, index: number, anchor: string, loadout: any): ({ string }?, string?)
	error("TODO: buy_platoon_with_loadout")
end

-- ---------------------------------------------------------------------------
-- 试验模式（deployment.rs）
-- ---------------------------------------------------------------------------

function deployment.test_place(s: any, team: string, kind: any, pos: string, placement: string): ({ string }?, string?)
	error("TODO: test_place")
end

function deployment.test_place_unit(s: any, team: string, kind: any, pos: string): (string?, string?)
	error("TODO: test_place_unit")
end

function deployment.test_remove_unit(s: any, team: string, pos: string): (string?, string?)
	error("TODO: test_remove_unit")
end

function deployment.enter_test_mode(s: any)
	error("TODO: enter_test_mode")
end

function deployment.set_equipment_scheme(s: any, player: string, ai: string)
	error("TODO: set_equipment_scheme")
end

-- ---------------------------------------------------------------------------
-- 据点/持续部署/战役（deployment.rs spawn_keypoints + scenario.rs + turn.rs）
-- ---------------------------------------------------------------------------

function deployment.spawn_keypoints(s: any, team: string)
	error("TODO: spawn_keypoints")
end

function deployment.start_sustain_multiplayer(s: any, player_per_turn: number, ai_per_turn: number, player_points: number, ai_points: number)
	error("TODO: start_sustain_multiplayer")
end

function deployment.rebuild_deploy_regions(s: any)
	error("TODO: rebuild_deploy_regions")
end

function deployment.apply_campaign_setup(s: any)
	error("TODO: apply_campaign_setup")
end

-- finish_deploy：begin_turn/resolve_support 依赖 R3b（rules.turn），TODO 桩。
function deployment.finish_deploy(s: any): ({ string }?, string?)
	error("TODO: finish_deploy")
end

return deployment
