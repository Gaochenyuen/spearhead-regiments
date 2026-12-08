//! 可达/攻击/部署等高亮覆盖层与选中环。
//! TODO(stage2): 从旧 renderer/world/highlights.rs 移植；
//! 当前保留组件/资源/系统注册点与表面高度辅助。

use crate::view::{Hex, MapView};
use bevy::prelude::*;

/// 高亮表面高度（建筑屋顶/水面/地形）。
pub fn highlight_surface_y(map: &MapView, h: Hex) -> f32 {
    if map.buildings.contains(&h) {
        super::buildings::roof_y(map, h)
    } else if map.water.contains(&h) {
        super::terrain::tile_water_y(map, h)
    } else {
        super::terrain::tile_center_y(map, h)
    }
}

#[derive(Resource, Default)]
pub struct HighlightState;

#[derive(Component)]
pub struct SelectionRing;
#[derive(Component)]
pub struct HoverRing;
#[derive(Component)]
pub struct HoverHexOutline;
#[derive(Component)]
pub struct SelectionHexOutline;

#[derive(Resource, Default)]
pub struct PathVisual;

pub fn sync_highlights() {
    // TODO(stage2): 按 InteractionView 生成覆盖层网格。
}

pub fn update_rings() {
    // TODO(stage2): 选中/悬停环跟随与脉冲。
}

pub fn draw_gizmos() {
    // TODO(stage2): 路径/测距 gizmos。
}

pub fn sync_path_visual() {
    // TODO(stage2): 路径预览箭头。
}
