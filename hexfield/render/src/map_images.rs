//! HUD 用缩略图 raster（小地图）。
//!
//! 旧版的场景预览图（build_preview）依赖关卡生成规则，已移除；
//! TODO(stage2): 宿主可用 MapView 自行生成预览。

use crate::view::WorldView;
use bevy::{
    asset::RenderAssetUsages,
    prelude::*,
    render::render_resource::{Extent3d, TextureDimension, TextureFormat},
};

/// 小地图单位点颜色：前两个 side 使用旧版精确亮色，其余用调色板主色。
fn minimap_dot(side: u8, view: &WorldView) -> Color {
    match side {
        0 => Color::srgb_u8(110, 206, 255),
        1 => Color::srgb_u8(255, 112, 88),
        _ => {
            let [r, g, b] = view
                .sides
                .get(side as usize)
                .map(|s| s.color)
                .unwrap_or([200, 200, 200]);
            Color::srgb_u8(r, g, b)
        }
    }
}

/// 282×148 小地图：地形配色 + 单位点 + 选中高亮（与旧版一致）。
pub fn build_minimap_image(view: &WorldView) -> Image {
    let map = &view.map;
    let (min, max) = crate::hexmap::map_bounds(map);
    let span = (max - min).max(Vec2::splat(1.0));
    let w = 282u32;
    let h = 148u32;
    let mut data = vec![0u8; (w * h * 4) as usize];
    for y in 0..h {
        for x in 0..w {
            let wx = min.x + span.x * (x as f32 + 0.5) / w as f32;
            let wz = min.y + span.y * (y as f32 + 0.5) / h as f32;
            let hx = crate::hexmap::world_to_axial(wx, wz);
            let (c, r) = crate::hexmap::offset_from_axial(hx);
            let idx = ((y * w + x) * 4) as usize;
            if c < 0 || r < 0 || c >= map.cols || r >= map.rows {
                data[idx] = 8;
                data[idx + 1] = 12;
                data[idx + 2] = 16;
                data[idx + 3] = 255;
                continue;
            }
            let color = if map.water.contains(&hx) {
                Color::srgb_u8(36, 68, 86)
            } else if map.obstacles.contains(&hx) {
                Color::srgb_u8(92, 88, 82)
            } else if map.forests.contains(&hx) {
                Color::srgb_u8(46, 72, 42)
            } else if map.buildings.contains(&hx) {
                Color::srgb_u8(132, 122, 100)
            } else if map.roads.contains(&hx) {
                Color::srgb_u8(78, 78, 76)
            } else {
                Color::srgb_u8(66, 82, 50)
            };
            let s = color.to_srgba();
            data[idx] = (s.red * 255.0) as u8;
            data[idx + 1] = (s.green * 255.0) as u8;
            data[idx + 2] = (s.blue * 255.0) as u8;
            data[idx + 3] = 255;
        }
    }
    // 单位点直接烘焙进缩略图，避免 UI 层级/剔除问题。
    let mut put = |wx: f32, wz: f32, color: Color, size: i32| {
        let u = ((wx - min.x) / span.x).clamp(0.0, 1.0);
        let v = ((wz - min.y) / span.y).clamp(0.0, 1.0);
        let px = (u * w as f32) as i32;
        let py = (v * h as f32) as i32;
        let s = color.to_srgba();
        for dy in -size..=size {
            for dx in -size..=size {
                let x = px + dx;
                let y = py + dy;
                if x < 0 || y < 0 || x >= w as i32 || y >= h as i32 {
                    continue;
                }
                let idx = ((y as u32 * w + x as u32) * 4) as usize;
                data[idx] = (s.red * 255.0) as u8;
                data[idx + 1] = (s.green * 255.0) as u8;
                data[idx + 2] = (s.blue * 255.0) as u8;
                data[idx + 3] = 255;
            }
        }
    };
    let sel = view.interaction.selected.as_ref();
    for u in view.units.values().chain(view.air_units.values()) {
        if !u.visible {
            continue;
        }
        let world = crate::hexmap::axial_to_world(u.pos);
        let selected = sel
            .map(|s| s.side == u.side && s.label == u.label)
            .unwrap_or(false);
        let color = minimap_dot(u.side, view);
        put(
            world.x,
            world.y,
            if selected { Color::WHITE } else { color },
            if selected { 4 } else { 2 },
        );
    }
    Image::new(
        Extent3d {
            width: w,
            height: h,
            depth_or_array_layers: 1,
        },
        TextureDimension::D2,
        data,
        TextureFormat::Rgba8UnormSrgb,
        RenderAssetUsages::default(),
    )
}