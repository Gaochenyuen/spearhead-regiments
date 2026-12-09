# LBO 交付报告

## 一、三部分架构

| 部分 | 位置 | 内容 |
|---|---|---|
| 通用算子库 | `hexfield/ops` | 六角几何、Grid、批量 BFS/Dijkstra/A*、LOS、视野传播、ChaCha12 RNG、beam 搜索；**零游戏内容** |
| 通用渲染引擎 | `hexfield/render` | Bevy 0.16 六角世界（地形/建筑/31 模型键/HVM 资产/兵牌/徽章/特效/支援演出/小地图）+ 声明式 UI 套件；消费 `WorldView`/`UiTree` 协议，**不知道规则** |
| 游戏 | `game/**.luau` + `host` | 规则/内容/UI/AI 全部 Luau；宿主嵌入 Luau 并接线引擎与算子 |

两基础设施 crate 已按"六角格回合制战争迷雾策略"整类场景设计，可独立成 git 项目。

## 二、规则/内容一致性（差分证据）

| 测试 | 覆盖 | 结果 |
|---|---|---|
| `tests/oracle`（Rust） | 算子内核 vs 旧实现：200 随机世界逐位 | PASS |
| `tests/test_state.py` | new_custom_deploy 快照 5 种子 | PASS |
| `tests/test_r1.py` | create/视野/幽灵/标签池/spawn（699 项） | PASS |
| `tests/test_r2.py` | 移动/搭载/直升机/屋顶/补给/据点/胜负 | PASS |
| `tests/test_r3a_single.py` | 单发攻击 32 组（含击毁/压制/RNG/事件） | PASS |
| `tests/test_r3a_area.py` | 炮击/M864/齐射 26 组 | PASS |
| `tests/test_r3b.py` | 回合/支援/9 张战役图全量快照（366 项） | PASS |
| `tests/test_r4.py` | 部署/整排/BTG/战役开局（971 项） | PASS |
| `tests/test_persist.py` | 新版 `lbo-save` 存读/续玩 RNG/旧档拒绝 | PASS |
| `tests/test_ai_a.py` | legacy AI 部署+回合 30 种子 | PASS |

旧仓库全程只读未改动。规则移植以"逐字移植 + 同 seed 差分"为准则；关键 quirk
（美制 concealment、标签池、serde 空容器形状、RNG 调用顺序）均逐条复刻。

## 三、视觉一致性

- 同种子(42)开阔地：旧渲染器 vs 新引擎 3D 世界逐项目视一致
  （`docs/shots/old_seed42.png` / `new_seed42.png`）。
- 全部程序化模型/地形/建筑/HVM 资产/兵牌徽章/特效/支援演出参数逐值移植
  （`hexfield/render/PORTING.md`）。
- HUD 复刻旧布局（`docs/shots/hud_seed42.png`、`final_hud_seed42.png`），
  引擎 64 项单元测试 + 实机截图验证。

## 四、存档格式（仅新版）

单一 JSON 文件，存档与日志一体：

```json
{
  "format": "lbo-save",
  "version": 1,
  "meta": { "seed": 42, "turn": 7, "phase": "Player", "winner": null,
            "event_count": 128, "battle_events": 31, "map": "突破防线" },
  "state": { "...完整对局状态，含 event_log / battle_events（日志）..." }
}
```

- 旧版（spearhead-regiments）存档**不再支持**：缺少 `lbo-save` 头或版本不符会明确报错。
- HUD 顶栏「存/读」使用快捷槽 `saves/quick.json`；脚本/无头模式可用
  `save_to_file` / `load_from_file` 指定任意路径。

## 五、运行

```bash
python3 run.py --build          # 构建宿主
python3 run.py                  # 窗口运行（默认 v2 AI，new_seeded）
python3 run.py --headless       # 无头 JSON 行协议
python3 run.py --ai legacy --start new_deploy --seed 7
```

美术/地图/单位数据原样沿用旧仓库（`assets/ maps/ units/`）。

## 六、有意偏离与已知差距

1. **AI v2 回合搜索预算**：旧版用墙钟超时（不可复现），新版改确定性候选预算；
   大军团每回合行动条数可能与旧版不同（见 `docs/AI_PORT.md`）。legacy 完全对齐。
2. **交互层**：实现核心可玩闭环（选择/移动/攻击/热键/结束回合/AI 播放）；
   旧 session 的部分细节（同时攻击确认流、测距器、载员浏览器、回放条）未逐项复刻。
3. **回放**：存档含完整事件日志；输入级回放未实现（设计见 `docs/GAME_FLOW.md`）。
4. AI v2 差分中 2 张战役图因预算差异存在 15 项行动序列差异（其余 453 项全等）。
