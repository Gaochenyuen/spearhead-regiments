//! 地形：整张地图合并为少数网格（地表、水面、道路），配合装饰物与光照。
//!
//! 高度规则与 Web 3D 前端一致：地貌基准高度 + 海拔级差。每格中心是平顶，
//! 外圈用斜边落到共享棱高；岩石在自身格内隆起，水域下沉。相邻格共用同一
//! 组棱高，所以斜边严丝合缝，不会出现竖直断崖或裂缝。

use super::assets::WorldAssets;
use super::mesh_kit::MeshBuilder;
use crate::hexmap::{self, HEX_RADIUS};
use bevy::prelude::*;
use crate::view::{Hex, KeypointView, MapView, ELEV_MAX};
use std::collections::HashMap;

pub const H_PLAIN: f32 = 0.0;
pub const H_FOREST: f32 = 0.34;
pub const H_BUILDING: f32 = 0.12;
pub const H_ROCK: f32 = 2.35;
pub const H_SLOPE_CAP: f32 = 0.5;
pub const H_WATER: f32 = -0.62;
pub const H_WATER_BED: f32 = -1.55;
pub const H_ROAD: f32 = 0.02;
/// 每级海拔的垂直高度（米）。
pub const ELEV_STEP: f32 = 2.6;

/// 平顶半径占外接圆半径的比例；其余部分做成斜边。
///
/// 0.72 能容纳 0.70R 的道路块和 3.7 m 内的树木/岩石，
/// 同时把格间高差摊到约 1.7 m 宽的斜边上，不再出现竖直侧壁。
pub const TOP_FLAT_RATIO: f32 = 0.72;
/// 斜边外沿相对六边形边界的轻微外扩，盖住浮点接缝。
const TOP_EDGE_SCALE: f32 = 1.003;
/// 地图外缘裙边落到的 Y（与暗色底座顶面衔接）。
const MAP_SKIRT_BOTTOM: f32 = -2.2;
/// 静态装饰物合并区块大小（以六边形格为单位）。把逐格生成的树木/岩石/楼房
/// 合并成少量网格，避免大地图产生上千个独立绘制调用。
pub(super) const DECOR_CHUNK: i32 = 8;

pub(super) fn hash2(col: i32, row: i32) -> f32 {
    let mut h = (col.wrapping_mul(73856093)) ^ (row.wrapping_mul(19349663));
    h = (h ^ (h >> 13)).wrapping_mul(1274126177);
    ((h as u32) % 1000) as f32 / 1000.0
}

fn jitter(col: i32, row: i32, salt: i32) -> f32 {
    (hash2(col * 31 + salt * 977, row * 17 + salt * 131) - 0.5) * 2.0
}

fn tile_idx(map: &GameMap, h: Hex) -> Option<i32> {
    let (c, r) = hexmap::axial_to_offset(h);
    if c < 0 || r < 0 || c >= map.cols || r >= map.rows {
        None
    } else {
        Some(r)
    }
}

/// 地貌基准高度（不含海拔）。
fn base_height(map: &GameMap, h: Hex) -> f32 {
    let (c, r) = hexmap::axial_to_offset(h);
    let j = jitter(c, r, 1) * 0.22;
    if map.water.contains(&h) {
        H_WATER_BED
    } else if map.obstacles.contains(&h) {
        H_ROCK + jitter(c * 7 + 1, r * 3 + 5, 2) * 0.45
    } else if map.forests.contains(&h) {
        H_FOREST + j * 0.6
    } else if map.buildings.contains(&h) {
        H_BUILDING + j * 0.3
    } else if map.roads.contains(&h) {
        H_ROAD + j * 0.25
    } else {
        H_PLAIN + j
    }
}

/// 格心高度（含海拔与岩石隆起）；单位落位、拾取、镜头都用它。
pub fn tile_center_y(map: &MapView, h: Hex) -> f32 {
    if tile_idx(map, h).is_none() {
        return H_WATER - 0.3;
    }
    let elev = map.elevation_at(h) as f32 * ELEV_STEP;
    base_height(map, h) + elev
}

/// 水面高度（水域格）。
pub fn tile_water_y(map: &MapView, h: Hex) -> f32 {
    let elev = map.elevation_at(h) as f32 * ELEV_STEP;
    H_WATER + elev
}

/// 供共享棱使用的“视觉高度”：岩山先夹到坡顶上限，海拔照样保留。
///
/// 这样岩石只在自身格心隆起，不会把周围 6 格的棱一起抬高；
/// 海拔是规则数据，按原始级差参与平均，不参与岩石截断。
fn edge_height(map: &MapView, h: Hex) -> f32 {
    let base = base_height(map, h);
    let base = if map.obstacles.contains(&h) {
        base.min(H_SLOPE_CAP)
    } else {
        base
    };
    base + map.elevation_at(h) as f32 * ELEV_STEP
}

type CornerKey = (i32, i32);

/// 以 0.01 m 量化顶点坐标，保证相邻格把同一个棱认成同一个 key。
/// 六边形棱间距在 10 m 量级，0.01 m 的容差不会把不同棱合并。
pub(super) fn corner_key(p: Vec2) -> CornerKey {
    ((p.x * 100.0).round() as i32, (p.y * 100.0).round() as i32)
}

/// 预计算整张地图的共享棱高：每条棱取共用它的 1~3 个格的平均。
///
/// 这是“没有高差断崖”的关键：相邻两格在公共棱上查到的必须是同一个数，
/// 所以不能各自按自己的邻格列表现算，必须先建全局表。
pub(super) fn build_corner_heights(map: &MapView) -> HashMap<CornerKey, f32> {
    let mut acc: HashMap<CornerKey, (f32, u32)> = HashMap::new();
    for row in 0..map.rows {
        for col in 0..map.cols {
            let h = hexmap::axial_from_offset(col, row);
            let center = hexmap::axial_to_world(h);
            let h_edge = edge_height(map, h);
            for corner in hexmap::hex_corners(center, HEX_RADIUS) {
                let entry = acc.entry(corner_key(corner)).or_insert((0.0, 0));
                entry.0 += h_edge;
                entry.1 += 1;
            }
        }
    }
    acc.into_iter()
        .map(|(key, (sum, count))| (key, sum / count.max(1) as f32))
        .collect()
}

/// 地形配色。
fn tile_color(map: &MapView, h: Hex, palette: &super::buildings::art::TerrainPalette) -> Color {
    let (c, r) = hexmap::axial_to_offset(h);
    let j = jitter(c, r, 3);
    let elev = map.elevation_at(h) as f32;
    let [red, green, blue] = if map.water.contains(&h) {
        palette.water
    } else if map.obstacles.contains(&h) {
        palette.rock
    } else if map.forests.contains(&h) {
        palette.forest
    } else if map.buildings.contains(&h) {
        palette.building
    } else if map.roads.contains(&h) {
        palette.road
    } else if j > 0.45 {
        palette.plain_light
    } else if j < -0.35 {
        palette.plain_dry
    } else {
        palette.plain
    };
    let base = Color::srgb_u8(red, green, blue);
    // 海拔提亮/压低，帮助读数。
    let s = base.to_srgba();
    let f = 1.0 + elev * 0.035;
    Color::srgb(
        (s.red * f * (1.0 + j * 0.03)).clamp(0.0, 1.0),
        (s.green * f * (1.0 + j * 0.03)).clamp(0.0, 1.0),
        (s.blue * f * (1.0 + j * 0.03)).clamp(0.0, 1.0),
    )
}

/// 单个六边形的地表：中心平顶 + 一圈斜边，斜边外沿落在共享棱高上。
///
/// 相邻格在公共棱上查 `corner_heights` 得到同一个高度，所以两块斜面正好
/// 接在一起，没有缝也没有竖直断崖。平顶给单位、建筑和道路一块稳定的落脚面。
fn push_hex_surface(
    mb: &mut super::mesh_kit::MeshBuilder,
    map: &MapView,
    h: Hex,
    color: Color,
    y_offset: f32,
    corner_heights: &HashMap<CornerKey, f32>,
) {
    let center = hexmap::axial_to_world(h);
    let y = tile_center_y(map, h) + y_offset;
    let outer_radius = HEX_RADIUS * TOP_EDGE_SCALE;
    let flat_radius = outer_radius * TOP_FLAT_RATIO;
    let outer = hexmap::hex_corners(center, outer_radius);
    let inner = hexmap::hex_corners(center, flat_radius);
    let base_corners = hexmap::hex_corners(center, HEX_RADIUS);

    let run = (outer_radius - flat_radius).max(0.01);
    let mut edge_y = [y; 6];
    let mut normals = [Vec3::Y; 6];
    for k in 0..6 {
        edge_y[k] = corner_heights
            .get(&corner_key(base_corners[k]))
            .copied()
            .unwrap_or(y)
            + y_offset;
        let radial = (base_corners[k] - center).normalize_or_zero();
        let slope = (edge_y[k] - y) / run;
        normals[k] = Vec3::new(-slope * radial.x, 1.0, -slope * radial.y).normalize_or_zero();
    }

    // 平顶
    mb.hex_face(center, y, flat_radius, color);

    // 斜边：内圈在平顶高度，外圈在共享棱高
    for k in 0..6 {
        let j = (k + 1) % 6;
        let p = [
            Vec3::new(inner[k].x, y, inner[k].y),
            Vec3::new(inner[j].x, y, inner[j].y),
            Vec3::new(outer[j].x, edge_y[j], outer[j].y),
            Vec3::new(outer[k].x, edge_y[k], outer[k].y),
        ];
        let n = [normals[k], normals[j], normals[j], normals[k]];
        let outward = (n[0] + n[1] + n[2] + n[3]).normalize_or_zero();
        mb.quad_smooth_outward(p, n, outward, color);
    }
}

/// 地图外缘裙边：从最外圈斜边落到暗色底座，避免地图边缘悬空。
fn push_map_skirt(
    mb: &mut super::mesh_kit::MeshBuilder,
    map: &MapView,
    h: Hex,
    color: Color,
    corner_heights: &HashMap<CornerKey, f32>,
) {
    let center = hexmap::axial_to_world(h);
    let outer_radius = HEX_RADIUS * TOP_EDGE_SCALE;
    let outer = hexmap::hex_corners(center, outer_radius);
    let base_corners = hexmap::hex_corners(center, HEX_RADIUS);
    let y = tile_center_y(map, h);
    let s = color.to_srgba();
    let side = Color::srgb(s.red * 0.46, s.green * 0.46, s.blue * 0.44);

    for k in 0..6 {
        let j = (k + 1) % 6;
        let n = h.neighbors()[(5 + 6 - k) % 6];
        if hexmap::hex_in_map(n, map.cols, map.rows) {
            continue;
        }
        let yk = corner_heights
            .get(&corner_key(base_corners[k]))
            .copied()
            .unwrap_or(y);
        let yj = corner_heights
            .get(&corner_key(base_corners[j]))
            .copied()
            .unwrap_or(y);
        let bottom = MAP_SKIRT_BOTTOM.min(yk.min(yj) - 0.1);
        let p = [
            Vec3::new(outer[k].x, yk, outer[k].y),
            Vec3::new(outer[j].x, yj, outer[j].y),
            Vec3::new(outer[j].x, bottom, outer[j].y),
            Vec3::new(outer[k].x, bottom, outer[k].y),
        ];
        let mid = (outer[k] + outer[j]) * 0.5;
        let outward = (mid - center).normalize_or_zero();
        mb.quad(p, Vec3::new(outward.x, 0.0, outward.y), side);
    }
}

/// 生成整张地形网格：共享棱高 + 格内平顶 + 一圈斜边。
///
/// 与旧的“逐格台地 + 竖直侧壁”相比，格间高差不再由一堵竖墙表现，
/// 而是摊到每格自身约 1.7 m 宽的斜边上；相邻格共用同一组棱高，所以
/// 斜边严丝合缝地接在一起。
fn build_terrain_mesh(map: &MapView, palette: &super::buildings::art::TerrainPalette) -> Mesh {
    let corner_heights = build_corner_heights(map);
    let mut mb = super::mesh_kit::MeshBuilder::new();
    for row in 0..map.rows {
        for col_i in 0..map.cols {
            let h = hexmap::axial_from_offset(col_i, row);
            let base = tile_color(map, h, palette);
            push_hex_surface(&mut mb, map, h, base, 0.0, &corner_heights);
            push_map_skirt(&mut mb, map, h, base, &corner_heights);
        }
    }
    mb.build()
}

/// 构建贴地的整格覆盖层（可达/攻击范围等）。
///
/// 覆盖层必须和地形用同一套平顶 + 斜边，否则在坡地上会一边扎进土里、
/// 一边悬空；水域格仍用水平面，避免覆盖层沉到水底。
pub fn build_overlay_mesh(map: &MapView, cells: &[Hex], y_offset: f32) -> Mesh {
    build_colored_overlay_mesh(map, cells.iter().map(|&h| (h, Color::WHITE)), y_offset)
}

pub fn build_colored_overlay_mesh(
    map: &MapView,
    cells: impl Iterator<Item = (Hex, Color)>,
    y_offset: f32,
) -> Mesh {
    let corner_heights = build_corner_heights(map);
    let mut mb = super::mesh_kit::MeshBuilder::new();
    for (h, color) in cells {
        if map.buildings.contains(&h) {
            mb.hex_face(
                hexmap::axial_to_world(h),
                super::buildings::roof_y(map, h) + y_offset,
                HEX_RADIUS * 0.98,
                color,
            );
        } else if map.water.contains(&h) {
            let center = hexmap::axial_to_world(h);
            let y = tile_water_y(map, h) + y_offset;
            mb.hex_face(center, y, HEX_RADIUS * 0.95, color);
        } else {
            push_hex_surface(&mut mb, map, h, color, y_offset, &corner_heights);
        }
    }
    mb.build()
}

/// 六边形网格线：贴在共享棱上，作为战术棋盘读数。
pub fn build_grid_mesh(map: &MapView) -> Mesh {
    let corner_heights = build_corner_heights(map);
    let mut mb = super::mesh_kit::MeshBuilder::new();
    let color = Color::srgba(0.72, 0.78, 0.58, 0.30);
    let half = 0.16;
    for row in 0..map.rows {
        for col in 0..map.cols {
            let h = hexmap::axial_from_offset(col, row);
            let center = hexmap::axial_to_world(h);
            let corners = hexmap::hex_corners(center, HEX_RADIUS);
            let vy: Vec<f32> = corners
                .iter()
                .map(|c| corner_heights.get(&corner_key(*c)).copied().unwrap_or(0.0) + 0.06)
                .collect();
            for i in 0..6 {
                let j = (i + 1) % 6;
                let a = Vec3::new(corners[i].x, vy[i], corners[i].y);
                let b = Vec3::new(corners[j].x, vy[j], corners[j].y);
                let d = b - a;
                if d.length_squared() < 1e-6 {
                    continue;
                }
                let dir = d.normalize();
                let perp = Vec3::new(-dir.z, 0.0, dir.x) * half;
                mb.quad([a - perp, b - perp, b + perp, a + perp], Vec3::Y, color);
            }
        }
    }
    mb.build()
}

/// 水面：每个水域格一块水平六边形，独立透明材质。
pub fn build_water_mesh(map: &MapView) -> Mesh {
    let mut mb = super::mesh_kit::MeshBuilder::new();
    for row in 0..map.rows {
        for col in 0..map.cols {
            let h = hexmap::axial_from_offset(col, row);
            if !map.water.contains(&h) {
                continue;
            }
            // 桥面格不铺满水，留出桥体。
            let center = hexmap::axial_to_world(h);
            let y = tile_water_y(map, h);
            // 颜色由共享水面材质提供；顶点色保持白色，避免二次相乘过暗。
            let shade = if map.elevation_at(h) < 0 {
                0.82
            } else {
                1.0
            };
            let color = Color::srgb(shade, shade, shade);
            mb.hex_face(center, y, HEX_RADIUS * 0.97, color);
        }
    }
    mb.build()
}

/// 道路/桥梁：略高于地表，车辆在视觉上能看出道路走向。
pub fn build_road_mesh(map: &MapView) -> Mesh {
    let mut mb = super::mesh_kit::MeshBuilder::new();
    let bridges = bridge_hexes(map);
    let bridge_set: std::collections::BTreeSet<Hex> = bridges.iter().copied().collect();
    for row in 0..map.rows {
        for col in 0..map.cols {
            let h = hexmap::axial_from_offset(col, row);
            if !map.roads.contains(&h) {
                continue;
            }
            let center = hexmap::axial_to_world(h);
            let y = if bridge_set.contains(&h) {
                tile_water_y(map, h) + 0.55
            } else {
                tile_center_y(map, h) + 0.06
            };
            let color = if bridge_set.contains(&h) {
                Color::srgb_u8(120, 104, 82)
            } else {
                Color::srgb_u8(74, 72, 70)
            };
            mb.hex_face(center, y, HEX_RADIUS * 0.70, color);
        }
    }
    mb.build()
}

/// 地形装饰物/据点/桥梁栏杆等静态实体。
pub fn spawn_terrain(
    commands: &mut Commands,
    parent: Entity,
    map: &MapView,
    keypoints: &[KeypointView],
    assets: &WorldAssets,
    meshes: &mut Assets<Mesh>,
) {
    // 地表 / 水面 / 道路
    commands.spawn((
        Mesh3d(meshes.add(build_terrain_mesh(map, &assets.terrain_palette))),
        MeshMaterial3d(assets.terrain_material.clone()),
        ChildOf(parent),
    ));
    // 地图底座（裙边之下的暗色岩层）
    let (min, max) = map_bounds(map);
    let center = (min + max) * 0.5;
    let size = (max - min) + Vec2::splat(HEX_RADIUS * 3.0);
    commands.spawn((
        Mesh3d(meshes.add(Cuboid::new(size.x, 10.0, size.y))),
        MeshMaterial3d(assets.base_material.clone()),
        Transform::from_xyz(center.x, -7.0, center.y),
        ChildOf(parent),
    ));
    let grid = build_grid_mesh(map);
    if grid.indices().is_some() {
        commands.spawn((
            Mesh3d(meshes.add(grid)),
            MeshMaterial3d(assets.grid_material.clone()),
            ChildOf(parent),
        ));
    }
    let water = build_water_mesh(map);
    if !water.indices().is_none() {
        commands.spawn((
            Mesh3d(meshes.add(water)),
            MeshMaterial3d(assets.water_material.clone()),
            ChildOf(parent),
        ));
    }
    let road = build_road_mesh(map);
    if road.indices().is_some() {
        commands.spawn((
            Mesh3d(meshes.add(road)),
            MeshMaterial3d(assets.vertex_material.clone()),
            ChildOf(parent),
        ));
    }

    let bridges = bridge_hexes(map);
    for h in &bridges {
        let center = hexmap::axial_to_world(*h);
        let y = tile_water_y(map, *h) + 0.28;
        // 桥面
        commands.spawn((
            Mesh3d(meshes.add(Cuboid::new(HEX_RADIUS * 1.6, 0.32, HEX_RADIUS * 1.15))),
            MeshMaterial3d(assets.bridge_material.clone()),
            Transform::from_xyz(center.x, y, center.y),
            ChildOf(parent),
        ));
        // 两侧护栏
        for side in [-1.0, 1.0] {
            commands.spawn((
                Mesh3d(meshes.add(Cuboid::new(HEX_RADIUS * 1.6, 0.18, 0.14))),
                MeshMaterial3d(assets.metal_material.clone()),
                Transform::from_xyz(center.x, y + 0.55, center.y + side * HEX_RADIUS * 0.55),
                ChildOf(parent),
            ));
        }
    }

    // 森林/岩石/楼房：逐格生成，但先按区块合并到同一个顶点色网格。
    // 之前每个装饰物都是一个独立实体，城市地图会产生 ~1900 个绘制调用；
    // 在核显 + 低 CPU 频率下，这部分前端/提交开销就是帧率掉到 10~20 的主因之一。
    let tree_pine = meshes.get(&assets.tree_pine).cloned();
    let tree_broad = meshes.get(&assets.tree_broad).cloned();
    let rock = meshes.get(&assets.rock).cloned();
    super::buildings::spawn(commands, parent, map, assets, meshes);
    let mut decorations: HashMap<(i32, i32), MeshBuilder> = HashMap::new();

    // 森林：每格 3 棵左右（确定性随机）
    for row in 0..map.rows {
        for col in 0..map.cols {
            let h = hexmap::axial_from_offset(col, row);
            let center = hexmap::axial_to_world(h);
            let y = tile_center_y(map, h);
            let chunk = (col / DECOR_CHUNK, row / DECOR_CHUNK);
            if map.forests.contains(&h) {
                let n = 3 + (hash2(col, row).abs() * 2.0) as i32;
                for k in 0..n {
                    let a = hash2(col + k * 37, row + k * 19) * std::f32::consts::TAU;
                    let rr = 1.4 + hash2(col * 5 + k, row * 7 + 3) * 2.3;
                    let px = center.x + a.cos() * rr;
                    let pz = center.y + a.sin() * rr;
                    let scale = 0.8 + hash2(col + k, row + k * 3) * 0.55;
                    let mesh = if (col + row + k) % 3 == 0 {
                        tree_broad.as_ref()
                    } else {
                        tree_pine.as_ref()
                    };
                    if let Some(mesh) = mesh {
                        let transform = Mat4::from_scale_rotation_translation(
                            Vec3::splat(scale),
                            Quat::from_rotation_y(a * 1.7),
                            Vec3::new(px, y + 0.1, pz),
                        );
                        decorations
                            .entry(chunk)
                            .or_insert_with(|| MeshBuilder::new().without_baked_light())
                            .append_mesh_transformed(mesh, transform);
                    }
                }
            }
            if map.obstacles.contains(&h) {
                for k in 0..2 {
                    let a = hash2(col * 11 + k, row * 13 + k * 5) * std::f32::consts::TAU;
                    let rr = 1.0 + hash2(col + k * 3, row + k) * 2.2;
                    let px = center.x + a.cos() * rr;
                    let pz = center.y + a.sin() * rr;
                    let scale = 0.7 + hash2(col + k, row + 9) * 0.8;
                    if let Some(mesh) = rock.as_ref() {
                        let transform = Mat4::from_scale_rotation_translation(
                            Vec3::new(scale * 1.3, scale, scale * 1.1),
                            Quat::from_rotation_y(a * 2.3),
                            Vec3::new(px, y + 0.2, pz),
                        );
                        decorations
                            .entry(chunk)
                            .or_insert_with(|| MeshBuilder::new().without_baked_light())
                            .append_mesh_transformed(mesh, transform);
                    }
                }
            }
        }
    }
    for ((chunk_col, chunk_row), builder) in decorations {
        if builder.is_empty() {
            continue;
        }
        commands.spawn((
            Name::new(format!("terrain-decor-{chunk_col}-{chunk_row}")),
            Mesh3d(meshes.add(builder.build())),
            MeshMaterial3d(assets.vertex_material.clone()),
            Transform::default(),
            ChildOf(parent),
        ));
    }

    // 关键据点 / 大本营：旗帜 + 阵营色地面标记。
    for kp in keypoints {
        let h = &kp.hex;
        let center = hexmap::axial_to_world(*h);
        // 水面现在是不透明材质；水上据点的旗/环必须抬到水面，否则会被水遮住。
        let y = if map.water.contains(h) {
            tile_water_y(map, *h)
        } else if map.buildings.contains(h) {
            super::buildings::roof_y(map, *h)
        } else {
            tile_center_y(map, *h)
        };
        let side = kp.owner.unwrap_or(0) as usize;
        let is_hq = kp.kind == "hq";
        let flag_material = assets.flag_material(side);
        let marker_material = assets.objective_material(side);
        commands.spawn((
            super::KeypointVisual {
                hex: *h,
                role: super::KeypointVisualRole::Ground,
            },
            Mesh3d(if is_hq {
                assets.hq_rings.clone()
            } else {
                assets.keypoint_outline.clone()
            }),
            MeshMaterial3d(marker_material),
            Transform::from_xyz(center.x, y + if is_hq { 0.20 } else { 0.16 }, center.y),
            ChildOf(parent),
        ));
        commands.spawn((
            Mesh3d(assets.flag_pole.clone()),
            MeshMaterial3d(assets.metal_material.clone()),
            Transform::from_xyz(center.x, y, center.y),
            ChildOf(parent),
        ));
        commands.spawn((
            super::KeypointVisual {
                hex: *h,
                role: super::KeypointVisualRole::Flag,
            },
            Mesh3d(assets.flag_cloth.clone()),
            MeshMaterial3d(flag_material),
            Transform::from_xyz(center.x + 0.9, y + 4.2, center.y),
            ChildOf(parent),
        ));
    }
}

/// 桥梁格（纯几何判定，与旧版地图规则一致）：
/// ① 横向桥：无水域行 + 上下行有水域 + 投影并集窄（宽 ≤ 4）；
/// ② 斜向桥链：陆地格被水域对立两侧夹住，且互为 6 邻成组，组外扩 1 层。
pub fn bridge_hexes(map: &MapView) -> Vec<Hex> {
    use std::collections::BTreeSet;
    let mut bridges: BTreeSet<Hex> = BTreeSet::new();
    let land = |h: Hex| -> bool {
        map.contains(h) && !map.water.contains(&h) && !map.obstacles.contains(&h)
    };
    let row_water_cols = |r: i32| -> Vec<i32> {
        (0..map.cols)
            .filter(|c| map.water.contains(&hexmap::axial_from_offset(*c, r)))
            .collect()
    };
    for r in 0..map.rows {
        if !row_water_cols(r).is_empty() {
            continue;
        }
        let up = if r > 0 { row_water_cols(r - 1) } else { Vec::new() };
        let down = if r + 1 < map.rows { row_water_cols(r + 1) } else { Vec::new() };
        if up.is_empty() && down.is_empty() {
            continue;
        }
        let mut union: Vec<i32> = up;
        union.extend(down);
        union.sort_unstable();
        union.dedup();
        let (cmin, cmax) = (*union.first().unwrap(), *union.last().unwrap());
        if cmax - cmin <= 4 {
            for c in cmin..=cmax {
                let h = hexmap::axial_from_offset(c, r);
                if land(h) {
                    bridges.insert(h);
                }
            }
        }
    }
    let water_at = |h: Hex| -> bool { map.water.contains(&h) };
    let opposite = |h: Hex| -> bool {
        let (c, r) = hexmap::offset_from_axial(h);
        land(h)
            && ((water_at(hexmap::axial_from_offset(c, r - 1))
                && water_at(hexmap::axial_from_offset(c, r + 1)))
                || (water_at(hexmap::axial_from_offset(c + 1, r))
                    && water_at(hexmap::axial_from_offset(c - 1, r))))
    };
    let water_neighbors = |h: Hex| -> usize {
        h.neighbors().iter().filter(|n| map.water.contains(n)).count()
    };
    let mut opp_set: BTreeSet<Hex> = BTreeSet::new();
    for c in 0..map.cols {
        for r in 0..map.rows {
            let h = hexmap::axial_from_offset(c, r);
            if land(h) && opposite(h) && !bridges.contains(&h) {
                opp_set.insert(h);
            }
        }
    }
    let mut chain: BTreeSet<Hex> = BTreeSet::new();
    for &h in &opp_set {
        if h.neighbors().iter().any(|n| opp_set.contains(n)) {
            chain.insert(h);
        }
    }
    let mut extra: BTreeSet<Hex> = BTreeSet::new();
    for &h in &chain {
        for n in h.neighbors() {
            if land(n) && water_neighbors(n) >= 1 && !chain.contains(&n) {
                extra.insert(n);
            }
        }
    }
    for h in chain.into_iter().chain(extra) {
        bridges.insert(h);
    }
    bridges.into_iter().collect()
}

/// 地图在世界坐标中的包围盒（用于镜头限制）。
pub fn map_bounds(map: &MapView) -> (Vec2, Vec2) {
    let mut min = Vec2::splat(f32::INFINITY);
    let mut max = Vec2::splat(f32::NEG_INFINITY);
    for row in 0..map.rows {
        for col in 0..map.cols {
            let h = hexmap::axial_from_offset(col, row);
            let p = hexmap::axial_to_world(h);
            min = min.min(p - Vec2::splat(HEX_RADIUS));
            max = max.max(p + Vec2::splat(HEX_RADIUS));
        }
    }
    if !min.is_finite() {
        (Vec2::splat(-100.0), Vec2::splat(100.0))
    } else {
        (min, max)
    }
}

/// 合理的地图中心。
pub fn map_center(map: &MapView) -> Vec2 {
    let (min, max) = map_bounds(map);
    (min + max) * 0.5
}

/// 调试：确保海拔常量与规则层一致。
pub fn elev_step_ok() -> bool {
    (ELEV_STEP - 2.6).abs() < 1e-3 && ELEV_MAX >= 5
}

#[cfg(test)]
mod tests {
    use super::*;

    fn demo_map(cols: i32, rows: i32) -> MapView {
        let mut map = MapView { cols, rows, ..default() };
        for row in 0..rows {
            for col in 0..cols {
                let h = hexmap::axial_from_offset(col, row);
                if (col * 7 + row * 13) % 11 == 0 {
                    map.forests.insert(h);
                }
                if (col * 5 + row * 3) % 17 == 0 {
                    map.obstacles.insert(h);
                }
            }
        }
        map.elevations.insert(hexmap::axial_from_offset(4, 4), 2);
        map
    }

    #[test]
    fn adjacent_cells_agree_on_shared_corner_key() {
        let map = demo_map(7, 7);
        let h = hexmap::axial_from_offset(5, 5);
        let n = h.neighbors()[0];
        let a = hexmap::hex_corners(hexmap::axial_to_world(h), HEX_RADIUS);
        let b = hexmap::hex_corners(hexmap::axial_to_world(n), HEX_RADIUS);
        let (pa, pb) = a
            .iter()
            .find_map(|p| b.iter().find(|q| p.distance(**q) < 1e-3).map(|q| (*p, *q)))
            .expect("相邻六边形应有公共顶点");
        assert_eq!(corner_key(pa), corner_key(pb));

        let heights = build_corner_heights(&map);
        let y = heights.get(&corner_key(pa)).copied().unwrap_or(f32::NAN);
        assert!(y.is_finite(), "共享棱高必须是有限值");
    }

    #[test]
    fn all_shared_corners_use_same_key() {
        let map = demo_map(13, 13);
        for row in 0..map.rows {
            for col in 0..map.cols {
                let h = hexmap::axial_from_offset(col, row);
                let a = hexmap::hex_corners(hexmap::axial_to_world(h), HEX_RADIUS);
                for n in h.neighbors() {
                    if !hexmap::hex_in_map(n, map.cols, map.rows) {
                        continue;
                    }
                    let b = hexmap::hex_corners(hexmap::axial_to_world(n), HEX_RADIUS);
                    for p in a {
                        if let Some(q) = b.iter().find(|q| p.distance(**q) < 1e-3) {
                            assert_eq!(corner_key(p), corner_key(*q));
                        }
                    }
                }
            }
        }
    }

    #[test]
    fn terrain_and_overlay_meshes_are_built() {
        let map = demo_map(11, 11);
        let style = super::super::buildings::art::Style::load(
            &crate::config::resolve_assets_dir(&None),
        ).unwrap();
        let terrain = build_terrain_mesh(&map, &style.terrain);
        assert!(terrain.count_vertices() > 0);
        assert!(terrain.indices().is_some());

        let h = hexmap::axial_from_offset(4, 4);
        let overlay = build_overlay_mesh(&map, &[h], 0.1);
        assert!(overlay.count_vertices() > 0);
        assert!(overlay.indices().is_some());
    }
}
