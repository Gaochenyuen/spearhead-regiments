//! 战术支援 · 空中支援使用的攻击机模型（机炮：A-10 / Su-25；制导炸弹：F-16 / Su-34）。
//!
//! `tools/convert_aircraft.py` 把美术交付的飞机 GLB 合并成单个 HVM 网格
//! （`assets/models/aircraft/*.hvm`，+X 机头、+Y 向上、原点在机身中心），
//! 这里在启动时读入一次，按装备体系各缓存两架机型，供呼啸而过的攻击机共用。
//! 文件缺失时回退到程序化喷气机，保证空中支援仍然可见。

use super::vehicle_assets;
use crate::config::{AssetRoot, ModelFaction};
use crate::world::mesh_kit::{rgb, MeshBuilder};
use bevy::prelude::*;
use crate::rules_api::game::SupportKind;
use std::collections::HashMap;
use std::path::Path;

/// 每个装备体系可出动的机型：下标 0 扫射（机炮），下标 1 投弹（制导炸弹）。
#[derive(Default, serde::Deserialize)]
#[serde(default, deny_unknown_fields)]
struct Files {
    us: [Option<String>; 2],
    ru: [Option<String>; 2],
}

fn aircraft_files(dir: &Path) -> impl Iterator<Item = (ModelFaction, usize, String)> {
    let files: Files = super::read_bindings(dir, "bindings.json");
    [(ModelFaction::Us, files.us), (ModelFaction::Ru, files.ru)]
        .into_iter()
        .flat_map(|(faction, slots)| {
            slots
                .into_iter()
                .enumerate()
                .filter_map(move |(i, file)| Some((faction, i, file?)))
        })
}

#[derive(Resource)]
pub struct AircraftAssets {
    models: HashMap<(ModelFaction, usize), Handle<Mesh>>,
    /// 资产缺失时的程序化喷气机。
    fallback: Handle<Mesh>,
}

impl FromWorld for AircraftAssets {
    fn from_world(world: &mut World) -> Self {
        let root = world
            .get_resource::<AssetRoot>()
            .map(|r| r.0.clone())
            .unwrap_or_else(crate::rules_api::datadir::art_root);
        let dir = root.join("models/aircraft");
        let mut meshes = world.resource_mut::<Assets<Mesh>>();
        let mut models: HashMap<(ModelFaction, usize), Handle<Mesh>> = HashMap::new();
        for (faction, slot, file) in aircraft_files(&dir) {
            let Some(template) = vehicle_assets::load_single(&dir.join(&file)) else {
                continue;
            };
            models.insert((faction, slot), meshes.add(template.body));
        }
        let fallback = meshes.add(fallback_jet());
        Self { models, fallback }
    }
}

impl AircraftAssets {
    /// 该装备体系执行某种空中支援的机型：机炮用 A-10 / Su-25，
    /// 制导炸弹用 F-16 / Su-34。没有交付模型时用程序化喷气机。
    pub fn pick(&self, faction: ModelFaction, kind: SupportKind) -> Handle<Mesh> {
        let index = match kind {
            SupportKind::GuidedBomb => 1,
            _ => 0,
        };
        self.models
            .get(&(faction, index))
            .cloned()
            .unwrap_or_else(|| self.fallback.clone())
    }

    pub fn is_fallback(&self) -> bool {
        self.models.is_empty()
    }
}

/// 程序化喷气机回退：机身 + 机鼻 + 三角翼 + 平尾/垂尾 + 座舱（+X 机头，米制）。
fn fallback_jet() -> Mesh {
    let body = rgb(0x6b6f72);
    let dark = rgb(0x3c4145);
    let glass = rgb(0x2a4a60);
    let mut mb = MeshBuilder::new();
    // 机身：沿 +X 的圆台，前端略细。
    mb.cylinder_axis(
        Vec3::new(0.0, 0.0, 0.0),
        1.3,
        1.55,
        14.0,
        12,
        Quat::from_rotation_z(-std::f32::consts::FRAC_PI_2),
        body,
    );
    let seg = 12;
    let ring = |x: f32, radius: f32| -> Vec<Vec3> {
        (0..seg)
            .map(|i| {
                let a = i as f32 / seg as f32 * std::f32::consts::TAU;
                Vec3::new(x, a.cos() * radius, a.sin() * radius)
            })
            .collect()
    };
    // 机鼻（指向 +X）与尾锥（指向 -X）。
    let nose_tip = Vec3::new(11.0, 0.0, 0.0);
    for (i, p) in ring(7.0, 1.3).iter().enumerate() {
        let q = ring(7.0, 1.3)[(i + 1) % seg];
        mb.tri([*p, q, nose_tip], Vec3::X, dark);
    }
    let tail_tip = Vec3::new(-9.0, 0.0, 0.0);
    for (i, p) in ring(-7.0, 1.55).iter().enumerate() {
        let q = ring(-7.0, 1.55)[(i + 1) % seg];
        mb.tri([*p, q, tail_tip], Vec3::NEG_X, dark);
    }
    // 左右镜像的一片薄翼：上下面各一个三角形（厚度 0.25）。
    let mut wing = |a: Vec3, b: Vec3, c: Vec3| {
        let mirror = |p: Vec3| Vec3::new(p.x, p.y, -p.z);
        let lift = |p: Vec3, dy: f32| Vec3::new(p.x, p.y + dy, p.z);
        let (top, bottom) = (0.12, -0.12);
        mb.tri([lift(a, top), lift(b, top), lift(c, top)], Vec3::Y, body);
        mb.tri(
            [lift(b, bottom), lift(a, bottom), lift(c, bottom)],
            Vec3::NEG_Y,
            dark,
        );
        mb.tri(
            [
                lift(mirror(b), top),
                lift(mirror(a), top),
                lift(mirror(c), top),
            ],
            Vec3::Y,
            body,
        );
        mb.tri(
            [
                lift(mirror(a), bottom),
                lift(mirror(b), bottom),
                lift(mirror(c), bottom),
            ],
            Vec3::NEG_Y,
            dark,
        );
    };
    // 三角翼（后掠）与平尾。
    wing(
        Vec3::new(3.4, 0.0, 1.2),
        Vec3::new(-4.2, 0.0, 1.2),
        Vec3::new(-3.6, 0.0, 8.4),
    );
    wing(
        Vec3::new(-5.2, 0.3, 1.2),
        Vec3::new(-8.2, 0.3, 1.2),
        Vec3::new(-8.0, 0.3, 4.0),
    );
    // 垂尾（两侧面）。
    for (z, out) in [(0.16, Vec3::Z), (-0.16, Vec3::NEG_Z)] {
        mb.quad(
            [
                Vec3::new(-3.6, 1.2, z),
                Vec3::new(-7.6, 1.2, z),
                Vec3::new(-8.4, 5.0, z),
                Vec3::new(-6.4, 5.0, z),
            ],
            out,
            dark,
        );
    }
    // 座舱。
    mb.ellipsoid(
        Vec3::new(3.6, 1.2, 0.0),
        Vec3::new(2.4, 0.8, 1.0),
        5,
        10,
        false,
        glass,
    );
    mb.build()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn delivered_aircraft_meshes_load() {
        let dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("../assets/models/aircraft");
        assert_eq!(aircraft_files(&dir).count(), 4);
        for (faction, slot, file) in aircraft_files(&dir) {
            let template = vehicle_assets::load_template(&dir.join(&file))
                .unwrap_or_else(|error| panic!("{error}"));
            let tris = template
                .body
                .indices()
                .map(|i| i.len() / 3)
                .unwrap_or_default();
            assert!(tris > 1_000, "{file} 三角形过少");
            assert!(template.height > 3.0, "{file} 机身高度异常");
            assert!(template.turret.is_none(), "{file} 是整机网格，不应拆出炮塔");
            let _ = (faction, slot);
        }
    }

    #[test]
    fn fallback_jet_has_geometry() {
        let mesh = fallback_jet();
        let positions = mesh
            .attribute(Mesh::ATTRIBUTE_POSITION)
            .and_then(bevy::render::mesh::VertexAttributeValues::as_float3)
            .map(|v| v.len())
            .unwrap_or_default();
        assert!(positions > 50, "回退喷气机应有足够几何");
    }
}
