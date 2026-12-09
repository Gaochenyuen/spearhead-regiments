# 宿主↔引擎↔脚本 帧桥接设计

## 窗口模式帧循环（host/src/window.rs，待阶段2b 完成后实现）

```
Bevy App
 ├─ EnginePlugin（hexfield-render：相机/世界/输入/特效/UI 套件）
 ├─ 资源：ViewFrame{view}、UiFrame{tree,revision}、EngineConfig、AssetRoot
 ├─ LuaBridge（Mutex<GameVm>，仅主线程 Update 系统访问）
 └─ bridge 系统（Update，引擎输入系统之后）：
     1. drain EngineInput{Hover,Click,Key,Wheel,MarkerClick} + UiAction{id,kind,payload}
        → 打包 JSON 事件数组 → vm.game.on_input(events, dt)
     2. 脚本返回 {view_revision, view?, ui_revision, ui?, exit?}
        - view 变化 → 更新 ViewFrame（引擎按 revision 差分重建/补间）
        - ui 变化 → 更新 UiFrame
     3. 空闲帧（无输入且脚本无定时器到期）不进 Luau：
        vm.game.tick(dt) 仅在脚本声明有活动定时器/播放队列时调用。
```

## Luau 侧游戏流程（game/flow.luau）

旧版 session 的职责重新分配：

| 旧 session 职责 | 新归属 |
|---|---|
| 输入→命令映射（interaction.rs/commands.rs） | flow.luau：交互状态机（选中/模式/悬停）+ rules 调用 |
| AI 回合线程 + 播放编排（run.rs） | flow.luau：ai.take_turn 一次结算 → 行动队列 → tick 驱动逐步播放 |
| 动画错峰/忙碌判定 | 引擎补间 + flow 播放队列（每步发一个 view revision + effects） |
| 存档/回放/书签 | `game/save.luau`：`lbo-save` JSON（状态+事件日志一体；旧版存档不支持）；输入级回放待做 |
| 菜单/战役导航 | flow.luau + ui/ 菜单树 |

### AI 播放等价性

旧版：AI 回合瞬时结算，ui_events 排队，GUI 错峰播放（session 维护 ai_display_hp/
pending spawn/death 等中间态）。新版：`ai.take_turn` 在 Luau 内**逐步**执行行动，
每步产出一个 WorldView（含该步 effects），flow 按旧版节奏定时器（读旧 run.rs 的
播放间隔常量）推进。视觉等价：引擎看到的仍是「视图序列 + 特效事件」，补间/特效
参数与旧版一致。

### 回放

回放 = seed + 输入/命令序列。flow 记录命令日志；回放模式按原时序重放命令，
AI 行动由相同 seed 的确定性 RNG 复现（ops.rng 与旧版逐位一致已验证）。

##  headless 模式

无 Bevy；`lbo headless` JSON 行协议直接驱动 game.command/snapshot（差分测试）。
flow 的播放定时器在 headless 下立即推进（无动画等待）。