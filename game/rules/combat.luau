-- 武器操作与攻击结算：逐字移植旧版 rules/src/game/combat.rs
-- 与 rules/src/game/decisions.rs 的命中率/压制/校验/攻击者解析段。
-- 语义要点（移植中，骨架先行提交防限流损失）：
--   * RNG 调用点必须与旧版逐字一致（见各函数头注释清单）。
--   * BTreeMap Hex 序遍历：groups（同时攻击按目标分组）等处先排序键。
--   * ui_events 运行时字段（state.ui_events），形状 = 旧 UiEvent::Fire JSON。
-- 错误约定：return nil, err；成功 return 值。Result 包装由 main.luau wrap_result。

local catalog = require("content.catalog")
local core = require("rules.core")
local maps = require("content.maps")
local vision = require("rules.vision")

local combat = {}

-- ---------------------------------------------------------------------------
-- 查询段（TODO 填充）
-- ---------------------------------------------------------------------------

-- TODO: direct_hit_rate（decisions.rs:234）
-- TODO: suppression_rate（decisions.rs:999）
-- TODO: aa_weapons_covering（decisions.rs:355）
-- TODO: aa_shooters_covering（decisions.rs:398）
-- TODO: validate_simul_order（decisions.rs:205）
-- TODO: armor_deflects / armor_deflects_pct（combat.rs:174）
-- TODO: resolve_attacker_target / resolve_area_attacker（decisions.rs:637/694）

-- ---------------------------------------------------------------------------
-- 结算段（TODO 填充）
-- ---------------------------------------------------------------------------

-- TODO: attack / attack_air / attack_inner（combat.rs:159）
-- TODO: area_attack（combat.rs:1185）
-- TODO: simultaneous_attack（combat.rs:561）

return combat