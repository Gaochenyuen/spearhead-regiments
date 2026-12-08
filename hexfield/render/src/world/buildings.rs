//! 连片建筑共用平面屋顶纹理，只为露在外面的边生成墙面。
//!
//! 建筑外观键为字符串（MapView.building_types），纹理绑定来自
//! assets/style.json；未标注的格默认 "residential"。
use crate::material::{repeating_texture, Surface};
use super::terrain::{build_corner_heights, corner_key, ELEV_STEP, H_BUILDING};
use crate::hexmap::{self, HEX_RADIUS};
use crate::view::{Hex, MapView, ELEV_MAX, ELEV_MIN};
use bevy::prelude::*;
use std::collections::BTreeMap;

pub(super) use super::building_style as art;

/// 默认建筑外观键。
pub const DEFAULT_KIND: &str = "residential";

pub(super) fn materials(
    world: &mut World,
    root: &std::path::Path,
    style: &art::Style,
) -> BTreeMap<String, [Handle<StandardMaterial>; 4]> {
    world.init_resource::<Assets<Image>>();
    style
        .buildings
        .iter()
        .map(|(kind, paths)| {
            let materials = paths.each_ref().map(|path| {
                let texture = world.resource_mut::<Assets<Image>>().add(repeating_texture(&root.join(path)));
                world
                    .resource_mut::<Assets<StandardMaterial>>()
                    .add(StandardMaterial {
                        base_color_texture: Some(texture),
                        perceptual_roughness: 0.92,
                        ..default()
                    })
            });
            (kind.clone(), materials)
        })
        .collect()
}

/// 各类建筑的屋顶高度（米）。未知键按默认居民楼处理。
fn height(kind: &str) -> f32 {
    match kind {
        "residential" => 4.6,
        "hospital" => 4.0,
        "school" => 3.2,
        "government" => 4.4,
        "mall" => 3.8,
        "warehouse" => 2.8,
        _ => 4.6,
    }
}

/// 格子的建筑外观键（缺省 "residential"）。
pub fn building_kind(map: &MapView, h: Hex) -> String {
    map.building_types
        .get(&h)
        .cloned()
        .unwrap_or_else(|| DEFAULT_KIND.to_owned())
}

pub fn roof_y(map: &MapView, h: Hex) -> f32 {
    let kind = building_kind(map, h);
    map.elevation_at(h) as f32 * ELEV_STEP + H_BUILDING + height(&kind)
}

/// 斜视时屋顶可投影到后方格子。从高处向下检查可能的屋顶平面。
pub fn pick_roof(map: &MapView, origin: Vec3, dir: Vec3, ground_y: f32) -> Option<Hex> {
    if map.buildings.is_empty() || dir.y >= 0.0 {
        return None;
    }
    // 候选屋顶平面 = 地图上实际出现过的屋顶高度（去重、从高到低）。
    let mut planes: Vec<f32> = map
        .buildings
        .iter()
        .map(|&h| roof_y(map, h))
        .collect();
    planes.sort_by(|a, b| b.partial_cmp(a).unwrap_or(std::cmp::Ordering::Equal));
    planes.dedup();
    let mut best = None;
    let mut nearest_y = ground_y;
    for y in planes {
        if y <= nearest_y {
            continue;
        }
        if let Some(p) = hexmap::ray_plane_y(origin, dir, y) {
            let h = hexmap::world_to_axial(p.x, p.z);
            if map.buildings.contains(&h) && roof_y(map, h) == y {
                nearest_y = y;
                best = Some(h);
            }
        }
    }
    let _ = (ELEV_MIN, ELEV_MAX);
    best
}

/// 从候选格中取出一片六邻接、同类型的区域。剩余格可继续用于枚举其他建筑。
fn take_building_region(
    remaining: &mut std::collections::BTreeSet<Hex>,
    types: &BTreeMap<Hex, String>,
    start: Hex,
) -> Vec<Hex> {
    if !remaining.remove(&start) {
        return Vec::new();
    }
    let kind = types.get(&start).cloned().unwrap_or_else(|| DEFAULT_KIND.to_owned());
    let mut cells = vec![start];
    let mut i = 0;
    while i < cells.len() {
        for neighbor in cells[i].neighbors() {
            if remaining.contains(&neighbor)
                && types
                    .get(&neighbor)
                    .cloned()
                    .unwrap_or_else(|| DEFAULT_KIND.to_owned())
                    == kind
            {
                remaining.remove(&neighbor);
                cells.push(neighbor);
            }
        }
        i += 1;
    }
    cells
}

type Batch = (i32, i32, String, usize);

fn surfaces(map: &MapView) -> BTreeMap<Batch, Surface> {
    let mut remaining = map.buildings.clone();
    remaining.retain(|h| hexmap::hex_in_map(*h, map.cols, map.rows));
    let mut batches: BTreeMap<Batch, Surface> = BTreeMap::new();
    if remaining.is_empty() {
        return batches;
    }
    let ground = build_corner_heights(map);
    while let Some(&anchor) = remaining.first() {
        let kind = building_kind(map, anchor);
        // 以区域的固定锚点选模板，重绘和读档后保持一致。
        let noise = super::terrain::hash2(anchor.q, anchor.r);
        let style = (noise * 4.0) as usize;
        for h in take_building_region(&mut remaining, &map.building_types, anchor) {
            let (col, row) = hexmap::axial_to_offset(h);
            let batch = |template| {
                (
                    col / super::terrain::DECOR_CHUNK,
                    row / super::terrain::DECOR_CHUNK,
                    kind.clone(),
                    template,
                )
            };
            let center = hexmap::axial_to_world(h);
            let corners = hexmap::hex_corners(center, HEX_RADIUS);
            let top = roof_y(map, h);
            let at = |p: Vec2, y| Vec3::new(p.x, y, p.y);
            let roof_uv = |p: Vec2| p / Vec2::new(12.0, 6.0);
            for i in 0..6 {
                let a = corners[i];
                let b = corners[(i + 1) % 6];
                batches.entry(batch(2 + style / 2)).or_default().triangle(
                    [at(center, top), at(b, top), at(a, top)],
                    [roof_uv(center), roof_uv(b), roof_uv(a)],
                );
                let n = h.neighbors()[5 - i];
                let (base_a, base_b) = if map.buildings.contains(&n) {
                    let next = roof_y(map, n);
                    if next >= top {
                        continue;
                    }
                    (next, next)
                } else {
                    (
                        ground[&corner_key(a)].min(top),
                        ground[&corner_key(b)].min(top),
                    )
                };
                let wall = batches.entry(batch(style % 2)).or_default();
                let lo_a = at(a, base_a);
                let lo_b = at(b, base_b);
                let hi_a = at(a, top);
                let hi_b = at(b, top);
                let height = height(&kind);
                let uv_a = Vec2::new(0.0, (top - base_a) / height);
                let uv_b = Vec2::new(1.0, (top - base_b) / height);
                wall.triangle([lo_a, hi_a, hi_b], [uv_a, Vec2::ZERO, Vec2::X]);
                wall.triangle([lo_a, hi_b, lo_b], [uv_a, Vec2::X, uv_b]);
            }
        }
    }
    batches
}

pub(super) fn spawn(
    commands: &mut Commands,
    parent: Entity,
    map: &MapView,
    assets: &super::assets::WorldAssets,
    meshes: &mut Assets<Mesh>,
) {
    for ((_, _, kind, variant), surface) in surfaces(map) {
        let set = assets
            .building_materials
            .get(&kind)
            .or_else(|| assets.building_materials.get(DEFAULT_KIND));
        let Some(set) = set else { continue };
        commands.spawn((
            Mesh3d(meshes.add(surface.mesh())),
            MeshMaterial3d(set[variant].clone()),
            ChildOf(parent),
        ));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn add_building(map: &mut MapView, col: i32, row: i32) {
        map.buildings.insert(hexmap::offset_to_axial(col, row));
    }

    #[test]
    fn connected_roofs_share_uvs_and_only_exposed_walls_are_drawn() {
        let mut map = MapView { cols: 18, rows: 10, ..default() };
        // 跨网格批次的两格建筑，公共边上应没有墙。
        add_building(&mut map, 7, 2);
        add_building(&mut map, 8, 2);
        let mesh = surfaces(&map);
        let triangles = |mesh: &BTreeMap<Batch, Surface>, roof: bool| {
            mesh.iter()
                .filter(|((_, _, _, v), _)| (*v >= 2) == roof)
                .map(|(_, s)| s.positions.len() / 3)
                .sum::<usize>()
        };
        assert_eq!(triangles(&mesh, false), 10 * 2);
        assert_eq!(triangles(&mesh, true), 2 * 6);
        for ((_, _, _, v), surface) in &mesh {
            if *v >= 2 {
                for ((p, n), uv) in surface
                    .positions
                    .iter()
                    .zip(&surface.normals)
                    .zip(&surface.uvs)
                {
                    assert!(n.y > 0.99);
                    assert_eq!(*uv, Vec2::new(p.x / 12.0, p.z / 6.0));
                }
            }
        }
        map.elevations.insert(hexmap::offset_to_axial(8, 2), 1);
        assert_eq!(triangles(&surfaces(&map), false), 11 * 2);
    }
}