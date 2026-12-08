# Luau 规则移植规范

本文件约束所有规则移植工作包，保证各模块风格一致、可对拍。

## 1. 模块划分（game/rules/）

| 模块 | 旧版来源（只读 oracle） | 内容 |
|---|---|---|
| `geometry.luau` | content/map.rs 的薄封装 | 把状态里的 map/units 转成 ops 网格输入；调用 ops 批量算子 |
| `vision.luau` | rules/game/decisions.rs（vision/unit_sight/detects_ground/observer_distances/LOS 查询） | 视野、隐蔽、幽灵、迷雾开火标记 |
| `movement.luau` | rules/game/movement.rs | move_unit/board/disembark/heli_*/resupply 移动部分 |
| `combat.luau` | rules/game/combat.rs | attack/attack_air/simultaneous_attack/direct_hit_rate/压制/主动防御 |
| `deployment.luau` | rules/game/deployment.rs | deploy/recruit/reinforce/btg/undeploy/retreat/finish_deploy |
| `support.luau` | rules/game/support.rs | call_support/支援落地/AA 拦截/smoke_shot |
| `turn.luau` | rules/game/turn.rs | begin_turn/回合结算/胜负/僵局/sustain |
| `scenario.luau` | rules/game/scenario.rs | 关卡初始化（内容代理已做数据部分） |
| `events.luau` | rules/game/events.rs + ui_events | 事件日志、battle_events、UI 特效事件 |
| `queries.luau` | decisions.rs 查询部分 | purchase_cost/can_retreat/game_over/supply_range_of 等 |

`game/main.luau` 的 `game.command(op, args)` 按旧版 `rule_methods!`
（rules-protocol/src/operations.rs，82 个操作）同名分发。

## 2. 状态约定

- 状态表字段与旧版 `GameSnapshot` JSON **完全同构**（含 serde 默认值）。
- Hex 一律用 `"q,r"` 字符串键（与旧 JSON 一致）；内部计算可用 {q,r} 表，
  但出入状态必须转换。提供 `state.hex_key(q,r)` / `state.parse_hex(key)`。
- Team 序列化值保持 `"Player"`/`"Ai"`；UnitKind 保持种类名字符串；
  EquipmentFaction 保持 `"Us"`/`"Ru"`。内部可用索引，序列化必须还原。
- BTreeMap/BTreeSet → Luau 对象/数组；快照比较由 harness 递归排序键，
  脚本侧不必维护顺序，但**遍历顺序影响 RNG 调用序列**：凡旧版按
  BTreeMap 顺序遍历处（Hex 的 Ord = (q,r) 字典序），Luau 必须先对键排序。
  这是差分一致性的第一杀手，每个模块移植时逐处核对。

## 3. RNG 纪律

- 一切随机经 `ops.rng`（ChaCha12，与旧版 rand 0.8 流逐位一致）。
- 旧版 `rng.gen_range(a..b)` 的调用顺序、次数、区间必须逐字对应；
  不得合并/重排随机调用。移植每个函数时先列出其 RNG 调用点。
- rng 状态字段 {seed:[32], stream, word_pos} 随快照序列化（ops 提供）。

## 4. 算子调用约定

- 几何/寻路/LOS/视野的重循环一律走 ops 批量接口；Luau 只做规则判定。
- 每回合开始可缓存：vision(team)、可达域等（旧版 vis_cache 语义保留）。
- 算子输入由 geometry.luau 统一构造（ occupancy、smoke、elevation 层），
  避免各模块各自拼装造成语义漂移。

## 5. 差分验证流程（每个模块必做）

1. `tests/harness.py` 驱动旧版 rules cdylib 与新版 lbo headless，
   同 seed 同操作序列，逐操作比较规范化快照。
2. 模块级定向用例：从旧版对应 tests（rules/src/game/tests/*.rs）提取
   场景与期望值，写成 harness 用例。
3. 发现分歧：定位到字段路径 → 核对遍历顺序/RNG 序列/边界条件 → 修复。
4. 模块完成的定义：定向用例 + 随机对拍（≥200 步随机合法操作）全绿。

## 6. 事件与 UI

- `event_log`（中文文本）逐字一致（回放/复盘依赖）。
- `battle_events` 结构化事件与 seq 计数一致。
- `ui_events`（视觉特效）映射为 WorldView.effects；播放编排在 Luau
  （宿主 tick 驱动），引擎只做补间。