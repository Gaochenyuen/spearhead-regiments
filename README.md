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
- ✅ 渲染引擎阶段1+2a（全部 3D 呈现层，实机渲染验证）；阶段2b 声明式 UI 套件进行中
- ✅ Luau 内容层（catalog/maps/platoons 与旧版全字段对拍 PASS）
- ✅ 规则 R1（核心/几何/视野/内置关卡，699 项对拍 PASS）；R2 移动/据点/补给进行中
- ⏳ 战斗/支援/部署/回合、AI 策略、Luau UI、窗口接线