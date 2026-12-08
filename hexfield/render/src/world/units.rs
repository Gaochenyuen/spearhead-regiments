//! 单位视图：WorldView → 3D 实体，移动补间、朝向、炮塔/旋翼、悬浮与残骸。
//!
//! 旧版的 AI 播放会话逻辑（pending spawn/death、ai_display_hp 等）已移除：
//! 游戏侧通过连续下发 WorldView + 特效事件驱动播放；引擎只对视图做差分。
//! 位置变化且无进行中补间时，自动从旧格补间到新格。

use super::assets::WorldAssets;
use super::terrain::tile_center_y;
use super::WorldRoot;
use crate::config::{EngineConfig, ModelDetail};
use crate::hexmap;
use crate::registry::{InfantryState, ModelCache, ModelRegistry, Motion, RotorAxis, WeaponMode};
use crate::view::{Hex, MapView, UnitView};
use crate::ViewFrame;
use bevy::prelude::*;
use std::collections::{HashMap, HashSet};

/// 镜头到单位的距离低于该值时使用近景模型；高于退出阈值后回到远景模型。
/// 两个阈值之间留出回差，避免缩放时反复重建网格。
const NEAR_LOD_ENTER: f32 = 110.0;
const NEAR_LOD_EXIT: f32 = 138.0;

/// 单位视图组件（父实体自身就是车体网格）。
#[derive(Component)]
pub struct UnitVisual {
    pub side: u8,
    pub label: String,
    pub model: String,
    pub air: bool,
    pub logical: Hex,
    pub heading: f32,
    pub target_heading: f32,
    pub turret_heading: f32,
    pub target_turret: f32,
    pub bob_phase: f32,
    pub spawn_t: f32,
    /// 当前模型对应的状态（变化时重建几何）。
    pub hp: i32,
    pub max_hp: i32,
    pub deployed: bool,
    pub(super) infantry: InfantryState,
    pub fire_pose_remaining: f32,
    pub fire_mode: WeaponMode,
    pub faction: u8,
    /// 当前兵模档位（变化时重建几何/材质）。
    pub detail: ModelDetail,
    /// 是否使用近景 LOD（仅优化档生效）。
    pub near: bool,
    pub foot: bool,
    /// 含 `UNIT_SCALE` 的模型总高，用于把兵牌放到车顶之上。
    pub height: f32,
    /// 空中悬浮高度（米）。
    pub hover: f32,
    /// 炮塔子实体（无炮塔单位为空）。
    pub turret: Option<Entity>,
    /// 当前是否应在画面上显示（游戏侧迷雾解析后下发）。
    pub visible: bool,
    /// 3D 兵模是否显示（兵牌与锚点不受影响）：楼房内步兵隐藏兵模。
    pub model_visible: bool,
    /// 是否位于屋顶（决定兵模与兵牌的抬升高度）。
    pub rooftop: bool,
    /// 步兵班支援武器外观键。
    pub squad_weapon: String,
    /// 模型模板版本号（预制模板加载/释放时重建）。
    pub template_version: u64,
}

/// 炮塔枢轴标记：子实体局部原点 = 座圈中心。
#[derive(Component)]
pub struct TurretPivot;

/// 路径移动补间。
#[derive(Component)]
pub struct MoveAnim {
    pub points: Vec<Vec3>,
    pub t: f32,
    pub dur: f32,
}

/// 旋翼（子实体）。
#[derive(Component)]
pub struct Rotor {
    pub speed: f32,
    pub phase: f32,
    pub axis: RotorAxis,
}

/// 残骸（临时）。
#[derive(Component)]
pub struct Wreck {
    pub ttl: f32,
}

/// 单位视图同步：增删改（对 ViewFrame 差分）。
#[allow(clippy::too_many_arguments)]
pub fn sync_units(
    mut commands: Commands,
    frame: Option<Res<ViewFrame>>,
    cfg: Res<EngineConfig>,
    root: Query<Entity, With<WorldRoot>>,
    mut meshes: ResMut<Assets<Mesh>>,
    assets: Res<WorldAssets>,
    registry: Res<ModelRegistry>,
    mut model_cache: ResMut<ModelCache>,
    camera: Query<&GlobalTransform, With<crate::camera::MainCamera>>,
    mut visuals: Query<(Entity, &mut UnitVisual, &mut Transform, Option<&MoveAnim>)>,
) {
    let _perf = crate::perf::span("world.units.sync_units");
    let Some(frame) = frame else {
        return;
    };
    let Ok(root) = root.single() else {
        return;
    };
    let camera_pos = camera.single().ok().map(|t| t.translation());
    let view = &frame.view;
    let mut seen: HashSet<(u8, String)> = HashSet::new();
    let mut existing: HashMap<(u8, String), Entity> = visuals
        .iter()
        .map(|(e, v, _, _)| ((v.side, v.label.clone()), e))
        .collect();

    // 地面层 + 空中层
    for (u, air) in view
        .units
        .values()
        .map(|u| (u, false))
        .chain(view.air_units.values().map(|u| (u, true)))
    {
        seen.insert((u.side, u.label.clone()));
        update_or_spawn(
            &mut commands,
            root,
            &mut existing,
            &mut visuals,
            &mut meshes,
            &assets,
            &registry,
            &mut model_cache,
            &cfg,
            &view.map,
            camera_pos,
            u,
            air,
        );
    }
    // 消失的单位直接移除（旧版“待弹着点再消失”的播放延迟由游戏侧
    // 通过连续视图表达：单位保留在视图里直到游戏想让它消失）。
    for (e, v, _, _) in &visuals {
        if !seen.contains(&(v.side, v.label.clone())) {
            commands.entity(e).despawn();
        }
    }
}

/// 生成炮塔 / 旋翼子实体。返回炮塔实体。
fn spawn_model_children(
    commands: &mut Commands,
    parent: Entity,
    model: &crate::registry::UnitModel,
    assets: &WorldAssets,
    material: &Handle<StandardMaterial>,
) -> Option<Entity> {
    let mut turret_entity = None;
    if let Some(turret) = &model.turret {
        let e = commands
            .spawn((
                Mesh3d(turret.clone()),
                MeshMaterial3d(material.clone()),
                Transform::from_translation(model.turret_pivot),
                TurretPivot,
                ChildOf(parent),
            ))
            .id();
        turret_entity = Some(e);
    }
    for rotor in &model.rotors {
        let base = match rotor.axis {
            RotorAxis::Z => Quat::from_rotation_z(std::f32::consts::FRAC_PI_2),
            RotorAxis::X => Quat::from_rotation_x(std::f32::consts::FRAC_PI_2),
            RotorAxis::Y => Quat::IDENTITY,
        };
        let e = commands
            .spawn((
                Mesh3d(rotor.blades.clone()),
                MeshMaterial3d(material.clone()),
                Transform::from_translation(rotor.offset)
                    .with_rotation(base * Quat::from_rotation_y(rotor.phase)),
                Rotor {
                    speed: rotor.speed,
                    phase: rotor.phase,
                    axis: rotor.axis,
                },
                ChildOf(parent),
            ))
            .id();
        if let Some(disc) = &rotor.disc {
            commands.spawn((
                Mesh3d(disc.clone()),
                MeshMaterial3d(assets.rotor_disc.clone()),
                Transform::default(),
                ChildOf(e),
            ));
        }
    }
    turret_entity
}

#[allow(clippy::too_many_arguments)]
fn update_or_spawn(
    commands: &mut Commands,
    root: Entity,
    existing: &mut HashMap<(u8, String), Entity>,
    visuals: &mut Query<(Entity, &mut UnitVisual, &mut Transform, Option<&MoveAnim>)>,
    meshes: &mut Assets<Mesh>,
    assets: &WorldAssets,
    registry: &ModelRegistry,
    cache: &mut ModelCache,
    cfg: &EngineConfig,
    map: &MapView,
    camera_pos: Option<Vec3>,
    u: &UnitView,
    air: bool,
) {
    let key = (u.side, u.label.clone());
    let faction = u.faction;
    let detail = cfg.model_detail;
    let resting = if u.foot {
        InfantryState {
            coarse: false,
            mode: WeaponMode::selected(u.missile_mode, u.aa_mode),
            motion: if u.suppressed {
                Motion::Cover
            } else if u.rooftop {
                Motion::Rooftop
            } else {
                Motion::Ready
            },
        }
    } else {
        InfantryState::default()
    };
    let logical_pos = u.pos;
    // 楼房内的步兵不渲染士兵形象（兵牌仍按锚点正常显示）。
    let inside_building = !air && u.foot && !u.rooftop && map.buildings.contains(&u.pos);
    let show = u.visible;
    let show_model = show && !inside_building;
    let pos = unit_position_at(map, u, logical_pos, air, 0.0);
    let distance = camera_pos.map(|c| c.distance(pos)).unwrap_or(f32::INFINITY);
    let has_lod = detail.is_optimized()
        && crate::config::far_lod_enabled()
        && cache.has_lod(&u.model, faction, registry);
    // 原版/低模保持双面材质；只有优化档启用单位背面剔除。
    let material = if detail.is_optimized() {
        &assets.unit_material
    } else {
        &assets.vertex_material
    };
    let template_version = cache.templates_version();
    if let Some(e) = existing.get(&key).copied() {
        if let Ok((_, mut vis, mut tf, anim)) = visuals.get_mut(e) {
            if vis.model_visible != show_model {
                vis.model_visible = show_model;
                commands.entity(e).insert(if show_model {
                    Visibility::Inherited
                } else {
                    Visibility::Hidden
                });
            }
            // 带回差的距离 LOD：拉近到 ENTER 以内切近景，拉远到 EXIT 以外切远景。
            let near = if has_lod {
                if vis.near {
                    distance < NEAR_LOD_EXIT
                } else {
                    distance < NEAR_LOD_ENTER
                }
            } else {
                true
            };
            let mut infantry = resting;
            if u.foot {
                if let Some(movement) = anim {
                    infantry.motion = if (movement.t * 7.) as u32 % 2 == 0 {
                        Motion::StepLeft
                    } else {
                        Motion::StepRight
                    };
                } else if vis.fire_pose_remaining > 0. {
                    infantry.motion = Motion::Aim;
                    infantry.mode = vis.fire_mode;
                }
            }
            let needs_model = vis.infantry != infantry
                || vis.model != u.model
                || vis.hp != u.hp
                || vis.deployed != u.deployed
                || vis.faction != faction
                || vis.detail != detail
                || vis.near != near
                || vis.squad_weapon != u.squad_weapon
                || vis.template_version != template_version;
            let old_logical = vis.logical;
            vis.logical = logical_pos;
            vis.model = u.model.clone();
            vis.air = air;
            vis.rooftop = u.rooftop;
            vis.near = near;
            vis.visible = show;
            vis.max_hp = u.max_hp.max(1);
            vis.hover = u.hover;
            vis.squad_weapon = u.squad_weapon.clone();
            if needs_model {
                let model = cache.get_lod(
                    registry,
                    &u.model,
                    u.side,
                    u.hp,
                    u.deployed,
                    faction,
                    detail,
                    near,
                    infantry,
                    &u.squad_weapon,
                    meshes,
                );
                commands.entity(e).despawn_related::<Children>();
                commands
                    .entity(e)
                    .insert((Mesh3d(model.body.clone()), MeshMaterial3d(material.clone())));
                let turret = spawn_model_children(commands, e, &model, assets, material);
                vis.infantry = infantry;
                vis.hp = u.hp;
                vis.deployed = u.deployed;
                vis.faction = faction;
                vis.detail = detail;
                vis.foot = model.foot;
                vis.height = model.height;
                vis.turret = turret;
                vis.template_version = template_version;
            }
            if anim.is_none() {
                if old_logical != logical_pos {
                    // 视图位置差分 → 自动补间（替代旧版 VisualEvent::Move 驱动）。
                    start_move(
                        e,
                        &mut vis,
                        &mut tf,
                        map,
                        &[old_logical, logical_pos],
                        air,
                        commands,
                    );
                } else {
                    tf.translation = pos;
                }
            }
            return;
        }
        existing.remove(&key);
    }
    let near = !has_lod || distance < NEAR_LOD_ENTER;
    let model = cache.get_lod(
        registry,
        &u.model,
        u.side,
        u.hp,
        u.deployed,
        faction,
        detail,
        near,
        resting,
        &u.squad_weapon,
        meshes,
    );
    let heading = if u.side == 0 { 0.0 } else { std::f32::consts::PI };
    let bob_phase = u.label.chars().next().map(|c| c as u32 as f32).unwrap_or(0.0) * 0.37;
    let e = commands
        .spawn((
            Mesh3d(model.body.clone()),
            MeshMaterial3d(material.clone()),
            Transform::from_translation(pos)
                .with_rotation(Quat::from_rotation_y(-heading))
                .with_scale(Vec3::splat(0.01)),
            if show_model {
                Visibility::Inherited
            } else {
                Visibility::Hidden
            },
            ChildOf(root),
        ))
        .id();
    let turret = spawn_model_children(commands, e, &model, assets, material);
    commands.entity(e).insert(UnitVisual {
        side: u.side,
        label: u.label.clone(),
        model: u.model.clone(),
        air,
        logical: logical_pos,
        heading,
        target_heading: heading,
        turret_heading: heading,
        target_turret: heading,
        bob_phase,
        spawn_t: 0.0,
        hp: u.hp,
        max_hp: u.max_hp.max(1),
        deployed: u.deployed,
        infantry: resting,
        fire_pose_remaining: 0.,
        fire_mode: resting.mode,
        faction,
        detail,
        near,
        foot: model.foot,
        height: model.height,
        hover: u.hover,
        turret,
        visible: show,
        model_visible: show_model,
        rooftop: u.rooftop,
        squad_weapon: u.squad_weapon.clone(),
        template_version,
    });
    existing.insert(key, e);
}

/// 单位世界坐标（含地形高度/建筑抬升/空中悬浮）。
pub fn unit_position(map: &MapView, u: &UnitView, air: bool, phase: f32) -> Vec3 {
    unit_position_at(map, u, u.pos, air, phase)
}

/// 指定逻辑格的世界坐标。
fn unit_position_at(map: &MapView, u: &UnitView, hex: Hex, air: bool, phase: f32) -> Vec3 {
    let center = hexmap::axial_to_world(hex);
    let ground = tile_center_y(map, hex);
    if air {
        let hover = if u.hover > 0.0 { u.hover } else { 7.0 };
        Vec3::new(center.x, ground + hover + phase.sin() * 0.35, center.y)
    } else {
        let roof = if map.buildings.contains(&hex) && u.rooftop {
            super::buildings::roof_y(map, hex) - ground
        } else {
            0.0
        };
        Vec3::new(center.x, ground + roof + 0.02, center.y)
    }
}

/// 每帧更新悬浮、朝向、炮塔、出生缩放；路径移动补间也在这里。
#[allow(clippy::too_many_arguments)]
pub fn animate_units(
    mut commands: Commands,
    time: Res<Time>,
    cfg: Res<EngineConfig>,
    mut q: Query<(
        Entity,
        &mut UnitVisual,
        &mut Transform,
        Option<&mut MoveAnim>,
    )>,
    mut turrets: Query<&mut Transform, (With<TurretPivot>, Without<UnitVisual>)>,
) {
    let _perf = crate::perf::span("world.units.animate_units");
    let dt = time.delta_secs().min(0.1);
    let t = time.elapsed_secs();
    for (e, mut vis, mut tf, anim) in &mut q {
        vis.fire_pose_remaining = (vis.fire_pose_remaining - dt).max(0.);
        vis.spawn_t = (vis.spawn_t + dt).min(1.0);
        let spawn_scale = (vis.spawn_t / 0.28).clamp(0.01, 1.0);
        let model_scale = cfg.model_scale(vis.air, vis.foot);
        if let Some(mut anim) = anim {
            anim.t += dt;
            let k = (anim.t / anim.dur).clamp(0.0, 1.0);
            let (p, heading) = sample_path(&anim.points, k);
            tf.translation = p + Vec3::Y
                * (if vis.air {
                    (t * 3.0 + vis.bob_phase).sin() * 0.15
                } else {
                    0.0
                });
            vis.heading = heading;
            vis.target_heading = heading;
            vis.target_turret = heading;
            tf.rotation = Quat::from_rotation_y(-heading);
            tf.scale = Vec3::splat(spawn_scale * model_scale);
            if k >= 1.0 {
                commands.entity(e).remove::<MoveAnim>();
            }
        } else {
            // 平滑朝向
            let diff = wrap_angle(vis.target_heading - vis.heading);
            vis.heading += diff * (dt * 9.0).min(1.0);
            tf.rotation = Quat::from_rotation_y(-vis.heading);
            if vis.air {
                let bob = (t * 1.4 + vis.bob_phase).sin() * 0.28;
                tf.translation.y += bob * dt * 2.0;
            }
            tf.scale = Vec3::splat(spawn_scale * model_scale);
        }
        // 炮塔独立瞄准
        let diff2 = wrap_angle(vis.target_turret - vis.turret_heading);
        vis.turret_heading += diff2 * (dt * 6.0).min(1.0);
        if let Some(turret) = vis.turret {
            if let Ok(mut ttf) = turrets.get_mut(turret) {
                ttf.rotation = Quat::from_rotation_y(-(vis.turret_heading - vis.heading));
            }
        }
    }
}

pub fn spin_rotors(time: Res<Time>, mut q: Query<(&mut Transform, &Rotor)>) {
    let _perf = crate::perf::span("world.units.spin_rotors");
    let dt = time.delta_secs();
    for (mut tf, rotor) in &mut q {
        tf.rotate_local_y(rotor.speed * dt);
    }
}

/// 残骸计时与下沉。
pub fn tick_wrecks(
    mut commands: Commands,
    time: Res<Time>,
    mut q: Query<(Entity, &mut Wreck, &mut Transform)>,
) {
    let _perf = crate::perf::span("world.units.tick_wrecks");
    let dt = time.delta_secs();
    for (e, mut w, mut tf) in &mut q {
        w.ttl -= dt;
        if w.ttl < 3.0 {
            tf.translation.y -= dt * 0.18;
            let s = (w.ttl / 3.0).clamp(0.0, 1.0);
            tf.scale = Vec3::splat(s.max(0.01));
        }
        if w.ttl <= 0.0 {
            commands.entity(e).despawn();
        }
    }
}

fn wrap_angle(mut a: f32) -> f32 {
    while a > std::f32::consts::PI {
        a -= std::f32::consts::TAU;
    }
    while a < -std::f32::consts::PI {
        a += std::f32::consts::TAU;
    }
    a
}

/// 在折线路径上按比例采样位置与朝向。
pub fn sample_path(points: &[Vec3], k: f32) -> (Vec3, f32) {
    if points.is_empty() {
        return (Vec3::ZERO, 0.0);
    }
    if points.len() == 1 {
        return (points[0], 0.0);
    }
    let segs = points.len() - 1;
    let f = (k * segs as f32).clamp(0.0, segs as f32 - 1e-4);
    let i = f.floor() as usize;
    let local = f - i as f32;
    let a = points[i];
    let b = points[(i + 1).min(points.len() - 1)];
    let smooth = local * local * (3.0 - 2.0 * local);
    let p = a.lerp(b, smooth);
    let d = b - a;
    let heading = d.z.atan2(d.x);
    (p, heading)
}

/// 开始一次路径移动（视图差分或特效事件驱动）。
pub fn start_move(
    entity: Entity,
    vis: &mut UnitVisual,
    tf: &mut Transform,
    map: &MapView,
    path: &[Hex],
    air: bool,
    commands: &mut Commands,
) {
    if path.len() < 2 {
        return;
    }
    let points: Vec<Vec3> = path
        .iter()
        .map(|h| {
            let center = hexmap::axial_to_world(*h);
            let y = tile_center_y(map, *h)
                + if air {
                    if vis.hover > 0.0 { vis.hover } else { 7.0 }
                } else if map.buildings.contains(h) && vis.rooftop {
                    super::buildings::roof_y(map, *h) - tile_center_y(map, *h) + 0.02
                } else {
                    0.02
                };
            Vec3::new(center.x, y, center.y)
        })
        .collect();
    let dur = (0.12 * (points.len() as f32 - 1.0) + 0.16).clamp(0.2, 1.6);
    tf.translation = points[0];
    commands.entity(entity).insert(MoveAnim {
        points,
        t: 0.0,
        dur,
    });
    vis.air = air;
}

pub(super) fn publish_marker_anchors(
    mut commands: Commands,
    units: Query<(Entity, &UnitVisual), Changed<UnitVisual>>,
) {
    for (entity, unit) in &units {
        commands
            .entity(entity)
            .insert(crate::presentation::MarkerAnchor {
                side: unit.side,
                label: unit.label.clone(),
                hp: unit.hp,
                max_hp: unit.max_hp,
                air: unit.air,
                foot: unit.foot,
                visible: unit.visible,
                height: unit.height,
            });
    }
}