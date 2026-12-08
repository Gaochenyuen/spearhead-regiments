# game/ui — 声明式战斗 HUD（阶段 2c）

`hud.luau` 是纯函数组合器：`build(state, ui_state) -> UiTree`，把游戏状态 +
交互状态组合成引擎 `UiTree`（`hexfield/render/src/ui.rs` 协议）。引擎只负责
实例化、按 id diff、动作回传；本目录不改游戏状态、不写规则。

- `hud.luau`：HUD 组合（复刻旧 `ui/src/interface/ui/hud.rs` 布局）。
- `test_hud.luau`：eval 自测钩子。`lbo headless` 发
  `{"op":"command","name":"eval","args":{"module":"ui.test_hud","dump":true}}`
  返回 `{view, ui, ui_selected}`，供 `hexfield-render --example hud_shot` 叠加截图。

## ui_state 契约（flow 模块填充；`hud.default_ui_state()` 给空缺省）

| 字段 | 类型 | 说明 |
| --- | --- | --- |
| selected | {team,label,air}\|nil | 选中单位 |
| cargo_inspect | label\|nil | 正在查看的载员（只读详情） |
| mode | string | normal/artillery/load/unload/… |
| smoke_pending / simul_mode / supply_mode / ranger_mode / unit_sight | bool | 交互模式标志 |
| support_mode | string\|nil | 支援瞄准键 |
| in_hq_supply / can_retreat | bool | 可用性标志（rules 计算） |
| recruiting / deploying | bool | 招募按钮可用 / 部署阶段 |
| log_open | bool | 日志面板显隐 |
| logs | {{turn,text,kind}} | kind: good/warn/bad/combat/system/info |
| toasts | {{text,kind}} | 顶部浮层 |
| visible_enemies | {hex:true} | 视野内敌军格（决定敌军列表） |
| fps / mode_text | string\|nil | 顶栏附加文本 |
| stats | table\|nil | 覆盖单位属性 {movement,vision,range,attack,armor,hit,weapon} |
| map_label | string\|nil | 覆盖地图名 |

## 动作词汇（UiActionSpec.kind / payload.command）

沿用旧 `game/data/ui.json` 的 UiAction 名 + GameCommand 名：

- 顶栏：`TogglePause` / `Save` / `LoadQuick` / `ToggleLog` / `ToggleHelp`
- `Game{command=...}`：`EndTurn` / `FinishDeploy` / `ToggleRecruit` /
  `ToggleSupportPanel` / `SelectUnit{team,label,air}` / `InspectCargo{label}` /
  `UnloadCargo` / `CycleCarrierCargo` / `ClearCargoInspect` / `SetMode{mode}` /
  `ToggleSmoke` / `Deploy` / `ToggleSupplyMode` / `HqResupply` / `ToggleMissile` /
  `ToggleAa` / `BoardCargo` / `FocusSelected` / `Retreat`

宿主 drains `UiAction{id,kind,payload}` 后按 kind/payload.command 分发给 rules。

## 与旧布局的差异

1. 小地图增加 `fog.terrain` 迷雾压暗（旧小地图全亮；3D 世界才有迷雾）。
   据点金色、支援落点橙色为新增/保留。
2. 顶栏底边框：旧为单边 bottom 1px；引擎 border 仅支持四边统一，故省略（背景已分隔）。
3. 标题阴影：旧 `title_label` 带 TextShadow；引擎协议暂无阴影字段，省略。
4. 移动/攻击/登顶等是地图热键（见底部键位条），旧版亦非面板按钮；面板按钮集合
   与旧 `build_unit_panel` 一致（炮击/烟幕/架设/补给/副武器/防空/装载/聚焦/撤退）。
5. AI 难度显示中文名（新兵/常规/老兵/精英），与旧 `AiDifficulty::name()` 一致。

## 视觉验证

`docs/shots/hud_seed42.png`（未选中）与 `hud_selected_seed42.png`（选中+日志+toasts）
对照 `old_seed42.png`，布局逐项目视一致。