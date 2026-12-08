//! 通用六角世界视图协议（WorldView）。
//!
//! 引擎只消费本协议，不知道任何具体游戏规则。协议字段与旧版
//! `GameSnapshot` 的视觉子集一一对应（JSON 形状尽量一致：Hex 键为 "q,r"），
//! 但语义全部通用化：
//! - `Team` → `side: u8` + 视图调色板 `sides`；
//! - `UnitKind` → `model: String`（模型键）+ 视觉布尔标志；
//! - 会话播放状态 → 游戏侧按播放步发出 successive WorldView + 特效事件。

use std::collections::{BTreeMap, BTreeSet};

pub use hexfield_ops::hex::Hex;

/// 一方阵营的呈现描述。
#[derive(Clone, Debug, serde::Serialize, serde::Deserialize)]
pub struct SideStyle {
    /// 主色（线性空间 RGB 由引擎转换；此处给 sRGB 0-255）。
    pub color: [u8; 3],
    /// 深色（徽章/描边）。
    pub dark: [u8; 3],
    /// 显示名（UI 用）。
    pub name: String,
}

/// 地形网格视图。字段语义与旧版 GameMap 相同。
#[derive(Clone, Debug, Default, serde::Serialize, serde::Deserialize)]
pub struct MapView {
    pub cols: i32,
    pub rows: i32,
    /// 0 = 白天，1 = 夜晚。
    #[serde(default)]
    pub night: bool,
    #[serde(default)]
    pub obstacles: BTreeSet<Hex>,
    #[serde(default)]
    pub forests: BTreeSet<Hex>,
    #[serde(default)]
    pub buildings: BTreeSet<Hex>,
    /// 建筑外观键（字符串，引擎模型包按键注册；缺省 "default"）。
    #[serde(default)]
    pub building_types: BTreeMap<Hex, String>,
    #[serde(default)]
    pub water: BTreeSet<Hex>,
    #[serde(default)]
    pub roads: BTreeSet<Hex>,
    /// 只保存非零海拔。
    #[serde(default)]
    pub elevations: BTreeMap<Hex, i32>,
}

impl MapView {
    pub fn elevation_at(&self, h: Hex) -> i32 {
        self.elevations.get(&h).copied().unwrap_or(0)
    }
    pub fn contains(&self, h: Hex) -> bool {
        let (col, row) = hexfield_ops::hex::offset_from_axial(h);
        col >= 0 && col < self.cols && row >= 0 && row < self.rows
    }
}

/// 单位视图。`model` 是引擎模型包中的字符串键；游戏内容负责
/// 单位类型 → 模型键映射。视觉标志由游戏解析（引擎不再认识兵种）。
#[derive(Clone, Debug, serde::Serialize, serde::Deserialize)]
pub struct UnitView {
    /// 模型键（旧版 kind.behavior().base() 的名字，如 "Tank"）。
    pub model: String,
    /// 变体名（徽章/标识用，可空）。
    #[serde(default)]
    pub variant: String,
    pub side: u8,
    /// 装备体系索引（模型包用它选美制/苏俄制外观；通用化为 u8）。
    #[serde(default)]
    pub faction: u8,
    pub pos: Hex,
    /// 显示标签（"A"/"1"…）。
    pub label: String,
    pub hp: i32,
    pub max_hp: i32,
    #[serde(default)]
    pub actions_left: i32,
    /// 步兵（徒步步兵模型/徽章）。
    #[serde(default)]
    pub foot: bool,
    /// 空中单位。
    #[serde(default)]
    pub air: bool,
    /// 架设/展开状态（火炮等）。
    #[serde(default)]
    pub deployed: bool,
    /// 屋顶状态（影响视觉高度）。
    #[serde(default)]
    pub rooftop: bool,
    #[serde(default)]
    pub suppressed: bool,
    #[serde(default)]
    pub display_suppression: i32,
    #[serde(default)]
    pub missile_mode: bool,
    #[serde(default)]
    pub aa_mode: bool,
    /// 对当前观察方是否可见（游戏侧解析；迷雾外单位由游戏决定是否下发）。
    #[serde(default = "default_true")]
    pub visible: bool,
    /// 搭载单位。
    #[serde(default)]
    pub passengers: Vec<UnitView>,
    /// 视觉高度偏移（格海拔之外的附加，如飞行高度；引擎默认按 air/rooftop 计算）。
    #[serde(default)]
    pub height: f32,
}

fn default_true() -> bool {
    true
}

/// 关键据点视图。
#[derive(Clone, Debug, serde::Serialize, serde::Deserialize)]
pub struct KeypointView {
    pub hex: Hex,
    /// "hq" | "keypoint"（模型包按键注册外观）。
    pub kind: String,
    /// 控制方 side；None = 中立。
    pub owner: Option<u8>,
    /// 标签（UI 用）。
    #[serde(default)]
    pub label: String,
}

/// 迷雾视图（对当前观察方）。语义与旧版 VisionResult 相同。
#[derive(Clone, Debug, Default, serde::Serialize, serde::Deserialize)]
pub struct FogView {
    /// 己方地形可见格。
    pub terrain: BTreeSet<Hex>,
    /// 可见敌军格。
    pub enemy_units: BTreeSet<Hex>,
    /// 每格到最近己方单位的 BFS 路程与视野值。
    pub dist: BTreeMap<Hex, (i32, i32)>,
    /// 全图可见（试验模式/回放）。
    #[serde(default)]
    pub reveal_all: bool,
}

/// 幽灵标记（最后已知敌方位置）。
#[derive(Clone, Debug, serde::Serialize, serde::Deserialize)]
pub struct GhostView {
    pub hex: Hex,
    pub model: String,
    pub side: u8,
    pub turn: i32,
}

/// 特效事件（游戏 → 引擎，按发生顺序）。键与旧版 UiEvent/VisualEvent
/// 的视觉语义对应；具体事件集在渲染器移植时补全。
#[derive(Clone, Debug, serde::Serialize, serde::Deserialize)]
#[serde(tag = "kind")]
pub enum EffectEvent {
    /// 开火曳光。
    Fire { from: Hex, to: Hex, #[serde(default)] miss: bool },
    /// 爆炸/击毁。
    Blast { hex: Hex, #[serde(default)] big: bool },
    /// 移动（引擎据此做路径动画；缺省用位置差分）。
    Move { label: String, side: u8, path: Vec<Hex> },
    /// 烟雾弹落点。
    Smoke { hex: Hex },
    /// 支援打击。
    Strike { hex: Hex, #[serde(default)] kind: String },
    /// 自定义（模型包/游戏扩展）。
    Custom { name: String, #[serde(default)] payload: serde_json::Value },
}

/// 交互/选择视图（游戏 → 引擎的高亮与相机指令）。
#[derive(Clone, Debug, Default, serde::Serialize, serde::Deserialize)]
pub struct InteractionView {
    /// 当前观察方。
    pub viewer_side: u8,
    /// 选中单位格。
    pub selected: Option<Hex>,
    /// 可达域高亮。
    pub reachable: BTreeSet<Hex>,
    /// 攻击目标高亮。
    pub targets: BTreeSet<Hex>,
    /// 路径预览。
    pub path: Vec<Hex>,
    /// 部署区域高亮。
    pub deploy_cells: BTreeSet<Hex>,
    /// 支援瞄准模式。
    #[serde(default)]
    pub support_aim: Option<String>,
    /// 相机目标（世界坐标由引擎换算）。
    pub camera_focus: Option<Hex>,
}

/// 一帧完整世界视图。宿主仅在 revision 变化时向脚本索取。
#[derive(Clone, Debug, serde::Serialize, serde::Deserialize)]
pub struct WorldView {
    pub revision: u64,
    /// 场景重建版本（换图/读档时 +1，引擎整体重建）。
    pub scene_revision: u64,
    pub map: MapView,
    pub sides: Vec<SideStyle>,
    /// 地面单位（键 = Hex，与旧版 JSON 一致）。
    pub units: BTreeMap<Hex, UnitView>,
    #[serde(default)]
    pub air_units: BTreeMap<Hex, UnitView>,
    #[serde(default)]
    pub smoke: BTreeMap<Hex, i32>,
    #[serde(default)]
    pub keypoints: Vec<KeypointView>,
    #[serde(default)]
    pub fog: FogView,
    #[serde(default)]
    pub ghosts: Vec<GhostView>,
    /// 迷雾开火警告标记。
    #[serde(default)]
    pub fog_fire_marks: BTreeMap<Hex, i32>,
    #[serde(default)]
    pub interaction: InteractionView,
    /// 本视图附带的特效事件（引擎消费后清空）。
    #[serde(default)]
    pub effects: Vec<EffectEvent>,
    /// 试验模式：迷雾外单位暗色显示。
    #[serde(default)]
    pub test_mode: bool,
}