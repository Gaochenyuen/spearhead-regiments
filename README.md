# Spearhead Regiments — LBO

Luau-Bevy-Operators 重构版。规则与内容与原版一致，视觉尽可能一致；
代码分为三部分（详见 [ARCHITECTURE.md](ARCHITECTURE.md)）：

| 部分 | 位置 | 说明 |
|---|---|---|
| 通用算子库 | `hexfield/ops` | 六角格策略类场景的高性能内核：几何、批量寻路、LOS、视野、搜索、确定性 RNG |
| 通用渲染引擎 | `hexfield/render` | Bevy 0.16 六角世界呈现 + 声明式 UI，消费 WorldView 协议，与具体游戏无关 |
| 游戏（Luau） | `game/` + `host/` | 规则、内容、UI 组合、AI 策略全部在 Luau；Rust 宿主嵌入 VM 并接线 |

`hexfield/ops` 与 `hexfield/render` 面向工作室同类游戏（六角格、回合制、
战争迷雾策略）设计，未来各自独立成 git 项目。

## 运行

```bash
python3 run.py --build     # 构建宿主
python3 run.py --headless  # 无头模式（JSON 行协议，测试/模拟）
python3 run.py             # 窗口模式
```

美术/地图/单位数据（`assets/ maps/ units/`）原样沿用原版。

## 一致性验证

原版仓库（`../spearhead-regiments`）作为参照 oracle：

```bash
python3 tests/test_content.py   # 内容加载对拍
python3 tests/harness.py        # 规则差分（同输入序列，逐回合比较快照）
```

## 状态

- ✅ 通用算子库（差分 oracle 200 随机世界逐位一致）
- ✅ 渲染引擎（3D 世界 + 特效/兵牌/支援演出 + 声明式 UI 套件，64 单元测试 + 实机截图）
- ✅ Luau 内容层（catalog/maps/platoons 与旧版全字段对拍）
- ✅ 规则全模块（R1-R4）：core/几何/视野/关卡/移动/据点/补给/战斗(单发+范围+齐射)/
  部署/支援/回合；差分测试 7000+ 项断言全绿（test_r1..r4、r3a、r3b、persist）
- ✅ AI：legacy 全等；v2 部署全等、回合确定性预算（见 docs/AI_PORT.md）
- ✅ 窗口可玩闭环（flow 交互 + HUD + AI 播放），实机运行验证
- ✅ 新版存档（`lbo-save` JSON，存档+日志一体；不兼容旧版存档）