//! 新版 Blender 战车/直升机模型（HVM1）的同步加载器。
//!
//! `scripts/vehicle_models/convert_vehicles.py` 把美术交付的 GLB 拆成
//! 「车体 + 炮塔」两块静态网格，烘焙阵营中立的灰绿顶点色，并写入紧凑的
//! `.hvm` 文件。这里在启动时一次性读入，直接生成 Bevy `Mesh` 句柄；
//! 运行时每个单位只挂两个网格（车体 / 炮塔），不再加载 200+ 个 glTF 节点。
//!
//! 二进制格式（小端）：
//! ```text
//! magic "HVM1" | u32 version=2 | f32 height | f32x3 turret_pivot
//! body:   u32 vertex_count, u32 index_count, vertices, indices
//! turret: u32 vertex_count, u32 index_count, vertices, indices
//! vertex:  i16x3 position*POS_SCALE, i8x3 normal*127, u8x3 sRGB
//! index:   u32
//! ```

use super::{RotorAxis, RotorSpec};
use crate::config::ModelFaction;
use crate::world::mesh_kit::MeshBuilder;
use crate::world::model_kit::{finish, rotor_blades, rotor_disc, UNIT_SCALE};
use bevy::prelude::*;
use crate::rules_api::unit::UnitKind;
use std::path::Path;

pub use crate::{hvm::VehicleTemplate, hvm_abi::load as load_template};

fn vehicle_files(dir: &Path) -> Vec<(UnitKind, ModelFaction, String)> {
    let bindings: std::collections::HashMap<String, crate::rules_api::catalog::Models> =
        super::read_bindings(dir, "bindings.json");
    let mut files = Vec::new();
    for (kind, def) in crate::rules_api::catalog::units().entries() {
        let pack = bindings.get(&def.id);
        for (side, file) in [
            (
                ModelFaction::Us,
                def.models.us.as_ref().or_else(|| pack?.us.as_ref()),
            ),
            (
                ModelFaction::Ru,
                def.models.ru.as_ref().or_else(|| pack?.ru.as_ref()),
            ),
        ] {
            if let Some(file) = file {
                files.push((kind, side, file.clone()));
            }
        }
    }
    files
}

/// 读取目录中的全部新版战车。缺失/损坏的文件只警告并跳过，
/// `UnitModelCache` 会回退到原来的程序化模型，保证游戏仍可启动。
pub fn load_all(dir: &Path) -> Vec<((UnitKind, ModelFaction), VehicleTemplate)> {
    let mut out = Vec::new();
    for (kind, faction, file) in vehicle_files(dir) {
        let path = dir.join(file);
        match load_single(&path) {
            Some(template) => out.push(((kind, faction), template)),
            None => continue,
        }
    }
    out
}

/// 读取并解析单个 HVM 文件（车体含近/远景抽稀版）。缺失/损坏时返回 `None` 并告警。
pub(super) fn load_single(path: &Path) -> Option<VehicleTemplate> {
    load_template(path)
        .inspect_err(|error| warn!("Blender 模型不可用 {}：{error}", path.display()))
        .ok()
}

/// 新版直升机使用高模车体，但旋翼仍由程序化网格生成，保证主/尾桨持续旋转，
/// 并让兵牌按真实桨叶数绘制俯视剪影。
#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Rotor {
    offset: (f32, f32, f32),
    radius: f32,
    count: usize,
    speed: f32,
    phase: f32,
    axis: RotorAxis,
    disc: bool,
}
#[derive(Default, serde::Deserialize)]
#[serde(default, deny_unknown_fields)]
pub struct RotorSets {
    us: Vec<Rotor>,
    ru: Vec<Rotor>,
}
pub type Rotors = std::collections::HashMap<String, RotorSets>;

pub fn build_rotors(
    catalog: &Rotors,
    kind: UnitKind,
    faction: ModelFaction,
    meshes: &mut Assets<Mesh>,
) -> Vec<RotorSpec> {
    let Some(sets) = catalog
        .get(kind.variant_name())
        .or_else(|| catalog.get(kind.behavior().variant_name()))
    else {
        return Vec::new();
    };
    let parts = match faction {
        ModelFaction::Us => &sets.us,
        ModelFaction::Ru => &sets.ru,
    };
    parts
        .iter()
        .map(|r| {
            make_rotor(
                meshes, r.offset, r.radius, r.count, r.speed, r.phase, r.axis, r.disc,
            )
        })
        .collect()
}

#[allow(clippy::too_many_arguments)]
fn make_rotor(
    meshes: &mut Assets<Mesh>,
    offset: (f32, f32, f32),
    radius: f32,
    count: usize,
    speed: f32,
    phase: f32,
    axis: RotorAxis,
    has_disc: bool,
) -> RotorSpec {
    let mut builder = MeshBuilder::new();
    rotor_blades(&mut builder, radius, count);
    let blades = meshes.add(finish(builder));
    let disc = if has_disc {
        let mut builder = MeshBuilder::new();
        rotor_disc(&mut builder, radius);
        Some(meshes.add(finish(builder)))
    } else {
        None
    };
    RotorSpec {
        blades,
        disc,
        offset: Vec3::new(offset.0, offset.1, offset.2) * UNIT_SCALE,
        radius: radius * UNIT_SCALE,
        blade_count: count,
        speed,
        phase,
        axis,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_new_vehicle_mesh_loads() {
        let dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("../assets/models/vehicles");
        let loaded = load_all(&dir);
        assert!(!loaded.is_empty());
        assert_eq!(
            loaded.len(),
            vehicle_files(&dir).len(),
            "有 Blender 模型未能读取"
        );
        for ((kind, faction), template) in loaded {
            let body_full_tris = template
                .body_full
                .indices()
                .map(|i| i.len() / 3)
                .unwrap_or_default();
            let body_tris = template
                .body
                .indices()
                .map(|i| i.len() / 3)
                .unwrap_or_default();
            let body_far_tris = template
                .body_far
                .indices()
                .map(|i| i.len() / 3)
                .unwrap_or_default();
            assert!(body_full_tris > 5_000, "{kind:?}/{faction:?} 原版车体过少");
            assert!(body_tris > 300, "{kind:?}/{faction:?} 车体三角形过少");
            assert!(
                body_tris <= body_full_tris,
                "{kind:?}/{faction:?} 抽稀车体不应比原版更密"
            );
            assert!(
                body_tris <= 24_000,
                "{kind:?}/{faction:?} 车体抽稀后仍有 {body_tris} 三角形"
            );
            assert!(body_far_tris > 0, "{kind:?}/{faction:?} 缺少远景车体");
            assert!(
                body_far_tris <= body_tris,
                "{kind:?}/{faction:?} 远景网格不应比近景更密"
            );
            let needs_turret = !matches!(
                kind,
                UnitKind::Truck
                    | UnitKind::AttackHeli
                    | UnitKind::TransportHeli
                    | UnitKind::HeavyTransportHeli
            ) && !(kind == UnitKind::Mortar && faction == ModelFaction::Us);
            if needs_turret {
                let turret = template
                    .turret
                    .as_ref()
                    .unwrap_or_else(|| panic!("{kind:?}/{faction:?} 缺少炮塔"));
                let turret_tris = turret.indices().map(|i| i.len() / 3).unwrap_or_default();
                let turret_far = template
                    .turret_far
                    .as_ref()
                    .unwrap_or_else(|| panic!("{kind:?}/{faction:?} 缺少远景炮塔"));
                let turret_far_tris = turret_far
                    .indices()
                    .map(|i| i.len() / 3)
                    .unwrap_or_default();
                assert!(turret_tris > 100, "{kind:?}/{faction:?} 炮塔三角形过少");
                assert!(
                    turret_tris <= 12_000,
                    "{kind:?}/{faction:?} 炮塔抽稀后仍有 {turret_tris} 三角形"
                );
                assert!(turret_far_tris > 0, "{kind:?}/{faction:?} 缺少远景炮塔");
                assert!(
                    turret_far_tris <= turret_tris,
                    "{kind:?}/{faction:?} 远景炮塔不应比近景更密"
                );
                assert!(
                    template.turret_pivot.y > 0.5,
                    "{kind:?}/{faction:?} 炮塔枢轴高度异常"
                );
            } else {
                assert!(template.turret.is_none(), "{kind:?}/{faction:?} 不应有炮塔");
            }
            assert!(template.height > 2.0, "{kind:?}/{faction:?} 模型高度异常");
        }
    }
    #[test]
    fn helicopters_have_main_and_tail_rotors() {
        let rotors = super::super::read_bindings(
            &Path::new(env!("CARGO_MANIFEST_DIR")).join("../assets/models/vehicles"),
            "rotors.json",
        );
        let mut meshes = Assets::<Mesh>::default();
        for kind in [
            UnitKind::AttackHeli,
            UnitKind::TransportHeli,
            UnitKind::HeavyTransportHeli,
        ] {
            for faction in [ModelFaction::Us, ModelFaction::Ru] {
                let rotors = build_rotors(&rotors, kind, faction, &mut meshes);
                assert_eq!(rotors.len(), 2, "{kind:?}/{faction:?} 应有主/尾两组旋翼");
                assert!(
                    rotors[0].blade_count >= 3,
                    "{kind:?}/{faction:?} 主旋翼桨叶数异常"
                );
                assert!(
                    rotors[0].radius >= rotors[1].radius,
                    "{kind:?}/{faction:?} 主旋翼半径不应小于尾桨"
                );
            }
        }
    }
}
