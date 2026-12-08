//! HUD 用缩略图 raster（小地图）。
//!
//! 旧版的场景预览图（build_preview）依赖关卡生成规则，已移除；
//! 小地图（[`build_minimap_image`]）逐值保留旧配色，并叠加：
//! - `fog.terrain` 迷雾压暗（与 3D `overlay_fog` 同色同比例）；
//! - 关键据点金色（旧 preview 配色）；
//! - 已呼叫待抵达支援落点（旧 support_pending 橙色）。
//!
//! 声明式 UI 的 `minimap` widget（[`crate::ui::UiKind::Minimap`]）直接消费本函数。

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

/// 线性插值混色（旧 map_images::blend 逐值）。
fn blend(a: Color, b: Color, t: f32) -> Color {
    let a = a.to_srgba();
    let b = b.to_srgba();
    Color::srgba(
        a.red + (b.red - a.red) * t,
        a.green + (b.green - a.green) * t,
        a.blue + (b.blue - a.blue) * t,
        1.0,
    )
}

/// 迷雾压暗色与比例：与 3D 世界 `overlay_fog`（srgba_u8(2,5,9) α0.62）一致。
const FOG_COLOR: Color = Color::srgb_u8(2, 5, 9);
const FOG_BLEND: f32 = 0.62;

/// 282×148 小地图：地形配色 + 迷雾压暗 + 据点 + 支援落点 + 单位点 + 选中高亮。
pub fn build_minimap_image(view: &WorldView) -> Image {
    let map = &view.map;
    let (min, max) = crate::hexmap::map_bounds(map);
    let span = (max - min).max(Vec2::splat(1.0));
    let w = 282u32;
    let h = 148u32;
    let mut data = vec![0u8; (w * h * 4) as usize];
    let fogged = |hx: crate::view::Hex| -> bool {
        !view.fog.reveal_all && !view.fog.terrain.contains(&hx)
    };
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
            let mut color = if map.water.contains(&hx) {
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
            // 关键据点金色（旧 preview 配色），优先于地形。
            if view.keypoints.iter().any(|k| k.hex == hx) {
                color = Color::srgb_u8(216, 178, 92);
            }
            if fogged(hx) {
                color = blend(color, FOG_COLOR, FOG_BLEND);
            }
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
    // 已呼叫、待抵达的战术支援：橙色落点（旧 support_pending 逐值）。
    for marker in &view.support_markers {
        if marker.side != view.interaction.viewer_side {
            continue;
        }
        let strike = Color::srgb_u8(255, 150, 70);
        for h in &marker.area {
            let p = crate::hexmap::axial_to_world(*h);
            put(p.x, p.y, strike, 1);
        }
        let p = crate::hexmap::axial_to_world(marker.hex);
        put(p.x, p.y, Color::srgb_u8(255, 214, 150), 2);
    }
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

#[cfg(test)]
mod tests {
    use super::*;
    use crate::view::{FogView, KeypointView, MapView, SelectedView, SupportMarkerView, UnitView};

    fn unit(pos: crate::view::Hex, side: u8, label: &str) -> UnitView {
        UnitView {
            model: "Tank".into(),
            variant: String::new(),
            side,
            faction: 0,
            pos,
            label: label.into(),
            hp: 2,
            max_hp: 2,
            actions_left: 2,
            foot: false,
            air: false,
            deployed: false,
            rooftop: false,
            suppressed: false,
            display_suppression: 0,
            missile_mode: false,
            aa_mode: false,
            visible: true,
            passengers: Vec::new(),
            height: 0.0,
            hover: 0.0,
            squad_weapon: String::new(),
        }
    }

    fn base_view() -> WorldView {
        WorldView {
            revision: 1,
            scene_revision: 1,
            map: MapView { cols: 12, rows: 8, ..default() },
            sides: crate::view::SideStyle::default_palette(),
            units: Default::default(),
            air_units: Default::default(),
            smoke: Default::default(),
            keypoints: Vec::new(),
            fog: FogView { reveal_all: true, ..default() },
            ghosts: Vec::new(),
            fog_fire_marks: Default::default(),
            interaction: Default::default(),
            support_markers: Vec::new(),
            effects: Vec::new(),
            test_mode: false,
        }
    }

    fn pixel(img: &Image, x: u32, y: u32) -> [u8; 4] {
        let data = img.data.as_ref().expect("minimap has CPU data");
        let i = ((y * img.texture_descriptor.size.width + x) * 4) as usize;
        [data[i], data[i + 1], data[i + 2], data[i + 3]]
    }

    /// 世界坐标 → 小地图像素（与烘焙公式一致）。
    fn map_pixel(view: &WorldView, h: crate::view::Hex) -> (u32, u32) {
        let (min, max) = crate::hexmap::map_bounds(&view.map);
        let span = (max - min).max(Vec2::splat(1.0));
        let p = crate::hexmap::axial_to_world(h);
        let u = ((p.x - min.x) / span.x).clamp(0.0, 1.0);
        let v = ((p.y - min.y) / span.y).clamp(0.0, 1.0);
        ((u * 282.0) as u32, (v * 148.0) as u32)
    }

    #[test]
    fn terrain_colors_match_legacy() {
        let mut view = base_view();
        let h = crate::hexmap::offset_to_axial(5, 4);
        view.map.water.insert(h);
        let img = build_minimap_image(&view);
        let (x, y) = map_pixel(&view, h);
        assert_eq!(pixel(&img, x, y), [36, 68, 86, 255]);
    }

    #[test]
    fn fog_dims_unseen_terrain() {
        let mut view = base_view();
        let h = crate::hexmap::offset_to_axial(5, 4);
        view.fog.reveal_all = false;
        view.fog.terrain.clear();
        let img = build_minimap_image(&view);
        let (x, y) = map_pixel(&view, h);
        // 平原 (66,82,50) 向 (2,5,9) 混 0.62 → 约 (26,34,25)。
        let p = pixel(&img, x, y);
        assert!(p[0] < 40 && p[1] < 45 && p[2] < 35, "fogged pixel {p:?}");
        // 可见格保持原色。
        view.fog.terrain.insert(h);
        let img2 = build_minimap_image(&view);
        assert_eq!(pixel(&img2, x, y), [66, 82, 50, 255]);
    }

    #[test]
    fn keypoints_gold_and_units_dots() {
        let mut view = base_view();
        let kp = crate::hexmap::offset_to_axial(6, 4);
        view.keypoints.push(KeypointView {
            hex: kp,
            kind: "keypoint".into(),
            owner: Some(0),
            label: "KP".into(),
        });
        let uh = crate::hexmap::offset_to_axial(3, 3);
        view.units.insert(uh, unit(uh, 0, "A"));
        let img = build_minimap_image(&view);
        let (kx, ky) = map_pixel(&view, kp);
        assert_eq!(pixel(&img, kx, ky), [216, 178, 92, 255]);
        let (ux, uy) = map_pixel(&view, uh);
        assert_eq!(pixel(&img, ux, uy), [110, 206, 255, 255]);
    }

    #[test]
    fn selected_unit_white_and_support_marker() {
        let mut view = base_view();
        let uh = crate::hexmap::offset_to_axial(3, 3);
        view.units.insert(uh, unit(uh, 0, "A"));
        view.interaction.selected = Some(SelectedView {
            side: 0,
            label: "A".into(),
            air: false,
            pos: uh,
        });
        let sh = crate::hexmap::offset_to_axial(8, 5);
        view.support_markers.push(SupportMarkerView {
            kind: "artillery".into(),
            hex: sh,
            side: 0,
            area: vec![sh],
        });
        let img = build_minimap_image(&view);
        let (ux, uy) = map_pixel(&view, uh);
        let w = pixel(&img, ux, uy);
        assert!(w[0] >= 250 && w[1] >= 250 && w[2] >= 250, "selected white {w:?}");
        let (sx, sy) = map_pixel(&view, sh);
        assert_eq!(pixel(&img, sx, sy), [255, 214, 150, 255]);
    }
}