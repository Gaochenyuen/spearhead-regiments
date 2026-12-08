# hexfield-render 移植报告（阶段 1）

来源：`/home/qiruigao/spearhead-regiments/studio-render/src`（只读参考）。
验证：`cargo check -p hexfield-render`（default 与 `--no-default-features`）均通过；
`cargo test -p hexfield-render --lib` 27 项全过；无头 gallery 实际渲染成功
（本机 NVIDIA RTX 3090 / Vulkan；软件环境可试 `WGPU_BACKEND=gl` + lavapipe）。

## 已移植文件（hexfield/render/src/）

| 新文件 | 旧来源 | 说明 |
| --- | --- | --- |
| view.rs | （既有契约，本人扩展） | WorldView 协议 |
| hexmap.rs | hexmap.rs + rules/session/hexmap.rs | 几何/拾取数学逐值保留 |
| mesh_kit.rs / material.rs | 同名 | 逐字移植 |
| hvm.rs + hvm/cooked.rs | 同名 | HVM1 解码/抽稀/blake3 缓存；env 改 `HEXFIELD_GEOMETRY_CACHE` |
| config.rs | config.rs + rules/session/config.rs | 仅视觉/性能子集 → `EngineConfig` |
| device.rs | device.rs | Intel 核显间接绘制规避；`HEXFIELD_NO_INDIRECT` |
| perf.rs | perf.rs（精简） | span/event_with/PerfDebugPlugin 注册点保留；完整仪表盘 TODO(stage2) |
| registry.rs | world/models/mod.rs 的缓存部分 | 字符串 ModelRegistry + ModelCache + 通用 InfantryState |
| camera.rs | renderer/camera.rs | 轨道镜头行为逐值保留 |
| input.rs | renderer/input.rs | 游戏命令 → 通用 EngineInput 事件 |
| presentation.rs | renderer/presentation.rs | MarkerAnchor/ScreenMarker/MainCamera/ExternalMarkers |
| map_images.rs | map_images.rs | 小地图（精确旧配色）；场景预览依赖关卡规则，移除 |
| app.rs | app.rs | EnginePlugin + window() + 核显自动画质/帧率上限 |
| headless.rs | headless.rs | scene/gallery 截图机制；对局演示驱动移除 |
| badges.rs / menu_scene.rs | renderer 同名（桩） | TODO(stage2) |
| world/mod.rs | renderer/world/mod.rs | WorldPlugin/ensure_world 读 ViewFrame |
| world/assets.rs | 同名 | side 索引材质数组 + sync_side_palette |
| world/terrain.rs | 同名 | MapView 版；bridge_hexes 纯几何移入 |
| world/buildings.rs + building_style.rs | 同名 + content/building_style.rs | 字符串建筑类型 |
| world/model_kit.rs | 同名 | Team→u8（涂装本就双方同色） |
| world/units.rs | 同名 | UnitView 差分同步 + 位置差分补间 |
| world/models/** | 同名（全部） | 内置军事模型包，feature `military-models` |
| world/{fx,highlights,support}.rs | 同名（桩） | TODO(stage2)，组件/资源/系统注册点保留 |
| examples/gallery.rs | 新写 | 演示 WorldView + 陈列馆 → PNG |

## view.rs 协议扩展

- `ELEV_MIN/ELEV_MAX`（-2..=5）协议常量。
- `SideStyle::default_palette()`：精确旧色（主色 90,162,220 / 212,103,85；
  旗帜深色 58,132,206 / 206,78,62）。
- `UnitView` 新增：`hover`（空中悬浮高度；旧 AttackHeli 7.7 / TransportHeli 8.4 /
  HeavyTransportHeli 9.2 / Drone 9.8 由游戏下发，0=引擎默认 7.0）、
  `squad_weapon`（"gpmg"/"under"/空，替代规则层 squad_loadout）。
- `InteractionView` 全量重写：hover、selected(SelectedView{side,label,air,pos})、
  mode(字符串键)、reachable、attackable、blocked、artillery_targets、load_targets、
  unload_targets、supply_targets、support_aim、support_targets、support_blast、
  support_aa、unit_sight(BTreeMap<Hex,u8> 视野 band)、path_preview、smoke_pending、
  simul_mode、supply_mode、ranger_mode、ranger_first/last、deploy_cells、camera_focus。
- `EffectEvent::Strike.kind` 序列化重命名为 `strike_kind`（避免与 serde tag "kind" 冲突）。

## 宿主接线 API

- 资源：`ViewFrame{view: WorldView}`（必须，宿主更新）；`EngineConfig`、`AssetRoot`、
  `PointerState`、`ModalState`、`InputBlocked`（可选，EnginePlugin 自动 init）。
- 插件：`EnginePlugin` = CameraPlugin + WorldPlugin + InputPlugin
  +（feature 开启时）`MilitaryModelsPlugin`。快速起窗口：`app::window(cfg, assets, overrides)`。
- 状态：`AppState::{MainMenu, InGame}`；InGame 下按 `scene_revision` 重建世界。
- 事件：引擎→宿主 `EngineInput::{Hover,Click,Key,Wheel}`（宿主 drains 转发 Luau）；
  宿主→引擎 `CameraFocus{target,zoom}` / `CameraShake{strength}`。
  `ViewFrame.interaction.camera_focus` 变化也会自动产生 CameraFocus。
- 模型扩展：`ModelRegistry::register(name, foot, builder)`；
  `ModelCache::insert_templates(name, faction, TemplateSet{full,near,far})`。
- 兵牌：`MarkerAnchor`（PostUpdate 自动挂到单位实体）→ `screen_marker()` 投影；
  `ExternalMarkers` 供外部 UI 回写。

## 保留的视觉参数（逐值）

- HEX_RADIUS=6、SQRT3、尖顶奇数列偏移、世界→轴向立方体取整拾取 + 一次高度校正 + 屋顶拾取。
- 地形：H_PLAIN/FOREST/BUILDING/ROCK/SLOPE_CAP/WATER/WATER_BED/ROAD、ELEV_STEP=2.6、
  TOP_FLAT_RATIO=0.72、TOP_EDGE_SCALE=1.003、裙边 -2.2、共享棱高平均、DECOR_CHUNK=8、
  树/石确定性散布（hash2/jitter 原式）、style.json 地形调色板。
- 建筑：各类高度 4.6/4.0/3.2/4.4/3.8/2.8、屋顶 UV /12×6、墙面 UV、连片区域锚点模板。
- 灯光/相机：昼夜 ClearColor/AmbientLight/DirectionalLight 全部原值；
  Exposure ev100=10.7、AcesFitted、DistanceFog 300..780；
  镜头 pitch 1.12 开局、home=(span*0.82).clamp(170,340)、部署区聚焦 105、
  缩放 clamp(55,360)、拖动阈值 6px、旋转 0.0055/0.0045、pitch clamp(0.28,1.38)。
- 模型：UNIT_SCALE=1.3、全部顶点数学/尺寸/颜色、炮塔枢轴、旋翼参数、
  步兵人数公式与姿态、HVM 三级 LOD 抽稀预算（12k/4k、3k/1.2k）。
- 单位动画：出生缩放 0.28s、朝向平滑 9.0、炮塔 6.0、悬浮 bob、
  移动补间 dur=(0.12*段数+0.16).clamp(0.2,1.6)、残骸下沉 0.18/s。
- 材质：WorldAssets 全部 overlay/ring/rotor_disc/烟/曳光/爆炸颜色原值；
  据点/旗帜双阵营精确色，额外 side 按调色板推导。
- 小地图：282×148、地形/单位点精确旧色（110,206,255 / 255,112,88）。

## 剥离的逻辑（报告要求注明）

- `session.ai_display_hp / ai_display_deployed / ai_is_pending_spawn /
  is_ai_pending_death / ai_is_pending_removal / ai_pending_move_start /
  ai_move_finished / ai_unit_visibility`：全部移除。单位可见性直接用
  `UnitView.visible`；移动补间改为视图位置差分自动触发；
  “击毁后留到弹着点再消失”的播放延迟改由游戏侧连续视图表达。
- `finish_ai_playback`（AI 播放结束判定/回合交还）：移除；宿主可用
  `InputBlocked` + `ModalState` 自行门控输入。
- `GameCommand` 热键语义（EndTurn/Deploy/ToggleSmoke…）：移除；
  引擎只发原始 `EngineInput::Key`，语义由宿主脚本解释。
  镜头快捷键（WASD/QE/F/Home/拖动/滚轮）仍由 CameraPlugin 内部消费。
- headless 的 demo_driver / support_demo / 菜单脚本驱动：移除。
- `hvm_abi.rs`（C ABI 动态几何库互操作）：未移植；直接用 `hvm::load_template`
  （`STUDIO_GEOMETRY_LIBRARY` 外部解码器路径不再支持）。
- map_images 的场景预览（依赖关卡生成）：移除。
- perf 完整诊断仪表盘：精简为计时/事件输出，TODO(stage2)。

## Stage 2 桩（TODO(stage2)，注册点已保留）

badges.rs（BadgeAssets/fulfill_requests/side_color）、menu_scene.rs、
world/fx.rs（VisualQueue 已收集 ViewFrame.effects；Tracer/Projectile/Explosion/
SmokePuff/CellSmoke/LightFade/MuzzleFlash 组件）、world/highlights.rs
（SelectionRing/HoverRing/HoverHexOutline/SelectionHexOutline 已在 ensure_world
生成；HighlightState/PathVisual；highlight_surface_y 已实现）、
world/support.rs（StrikeShell/Jet/Bomb/AaMissile/SupportMarker 组件）。
WorldPlugin 系统链中各桩系统的位置与旧版一致，stage2 直接填肉即可。

## 运行无头 gallery

```bash
cd /home/qiruigao/spearhead-regiments-lbo
cargo run -p hexfield-render --example gallery -- --out-dir /tmp/hexfield
# 输出 gallery.png（3200×1800 全模型键陈列）+ scene.png（1600×900 演示战场）
# 可选：--width/--height/--scene-only
# 软件渲染：WGPU_BACKEND=gl（lavapipe 已安装：/usr/share/vulkan/icd.d/lvp_icd.json）
```

产物截图：`hexfield/render/shots/{gallery,scene}.png`。