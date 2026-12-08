//! 战场高亮：可达格、攻击目标、不可攻击、间瞄目标、烟幕目标与视野分档；
//! 选中/悬停环与路径预览用真实网格绘制（避免 Gizmos 线伪影）。
//!
//! 全部集合来自 [`crate::view::InteractionView`]（游戏侧规则计算后下发）。

use super::assets::WorldAssets;
use super::mesh_kit::MeshBuilder;
use super::terrain::{tile_center_y, tile_water_y};
use super::units::UnitVisual;
use super::WorldRoot;
use crate::hexmap::{self, HEX_RADIUS};
use crate::view::{Hex, MapView};
use crate::ViewFrame;
use bevy::prelude::*;

/// 视野分档色（与旧版 sight_style 精确一致）。
pub fn sight_color(band: u8) -> Color {
    match band {
        1 => Color::srgb_u8(46, 211, 192),
        2 => Color::srgb_u8(250, 212, 79),
        4 => Color::srgb_u8(255, 131, 66),
        _ => Color::WHITE,
    }
}

/// 高亮/悬停环所用的“地表上方”高度。
///
/// 水域格的地面是水底（H_WATER_BED），如果把高亮放在 `tile_center_y` 上，
/// 它会低于水面，透明水面排序时就会出现闪烁/时隐时现。这里对水域取水面
/// 与地面中较高者，再加一点偏移。
pub fn highlight_surface_y(map: &MapView, h: Hex) -> f32 {
    let center = tile_center_y(map, h);
    if map.buildings.contains(&h) {
        super::buildings::roof_y(map, h)
    } else if map.water.contains(&h) {
        center.max(tile_water_y(map, h))
    } else {
        center
    }
}

#[derive(Default, Resource)]
pub struct HighlightState {
    pub entities: Vec<Entity>,
    pub revision: u64,
    pub scene: u64,
    /// 战术支援高亮的单独缓存：整图目标底色 + 悬停覆盖区预览。
    pub support_entities: Vec<Entity>,
    pub support_key: Option<(u64, u64, Option<Hex>)>,
}

#[derive(Component)]
pub struct SelectionRing;

#[derive(Component)]
pub struct HoverRing;

#[derive(Component)]
pub struct HoverHexOutline;

#[derive(Component)]
pub struct SelectionHexOutline;

/// 路径预览的可视实体（网格化，避免 Gizmos 线伪影）。
#[derive(Resource, Default)]
pub struct PathVisual {
    pub entity: Option<Entity>,
    pub key: u64,
}

/// 高亮网格重建（只在视图版本变化时做，悬停只更新路径/环）。
pub fn sync_highlights(
    mut commands: Commands,
    frame: Option<Res<ViewFrame>>,
    root: Query<Entity, With<WorldRoot>>,
    assets: Res<WorldAssets>,
    mut meshes: ResMut<Assets<Mesh>>,
    mut state: ResMut<HighlightState>,
) {
    let _perf = crate::perf::span("world.highlights.sync_highlights");
    let Some(frame) = frame else {
        return;
    };
    let view = &frame.view;
    let interaction = &view.interaction;
    let Ok(root) = root.single() else {
        return;
    };
    // 战术支援的目标底色/覆盖区预览自带缓存键：必须放在下面的提前返回之前，
    // 否则「只移动鼠标」时（主高亮不变）预览不会跟着悬停格更新。
    sync_support_highlights(
        &mut commands,
        view,
        root,
        &assets,
        &mut meshes,
        &mut state,
    );
    if state.revision == view.revision && state.scene == view.scene_revision {
        return;
    }
    for e in state.entities.drain(..) {
        if let Ok(mut ec) = commands.get_entity(e) {
            ec.despawn();
        }
    }
    state.revision = view.revision;
    state.scene = view.scene_revision;
    let map = &view.map;
    if let Some(sight) = &interaction.unit_sight {
        let cells = sight.iter().map(|(&h, &band)| (h, sight_color(band)));
        let mesh = super::terrain::build_colored_overlay_mesh(map, cells, 0.15);
        let entity = commands
            .spawn((
                Mesh3d(meshes.add(mesh)),
                MeshMaterial3d(assets.overlay_sight.clone()),
                Transform::default(),
                ChildOf(root),
            ))
            .id();
        state.entities.push(entity);
        return;
    }
    let mut add_mesh = |commands: &mut Commands,
                        meshes: &mut Assets<Mesh>,
                        cells: &[Hex],
                        material: Handle<StandardMaterial>,
                        y_bonus: f32| {
        if cells.is_empty() {
            return;
        }
        let mesh = crate::world::terrain::build_overlay_mesh(map, cells, y_bonus);
        let e = commands
            .spawn((
                Mesh3d(meshes.add(mesh)),
                MeshMaterial3d(material),
                Transform::default(),
                ChildOf(root),
            ))
            .id();
        state.entities.push(e);
    };

    let mut reach: Vec<Hex> = interaction.reachable.iter().copied().collect();
    reach.sort_by_key(|h| (hexmap::axial_to_offset(*h).1, hexmap::axial_to_offset(*h).0));
    add_mesh(
        &mut commands,
        &mut meshes,
        &reach,
        assets.overlay_green.clone(),
        0.10,
    );
    let attackable: Vec<Hex> = interaction.attackable.iter().copied().collect();
    add_mesh(
        &mut commands,
        &mut meshes,
        &attackable,
        assets.overlay_red.clone(),
        0.13,
    );
    let blocked: Vec<Hex> = interaction.blocked.iter().copied().collect();
    add_mesh(
        &mut commands,
        &mut meshes,
        &blocked,
        assets.overlay_gray.clone(),
        0.10,
    );
    let artillery: Vec<Hex> = interaction.artillery_targets.iter().copied().collect();
    add_mesh(
        &mut commands,
        &mut meshes,
        &artillery,
        if interaction.smoke_pending {
            assets.overlay_cyan.clone()
        } else {
            assets.overlay_gold.clone()
        },
        0.12,
    );
    let load: Vec<Hex> = interaction.load_targets.iter().copied().collect();
    add_mesh(
        &mut commands,
        &mut meshes,
        &load,
        assets.overlay_cyan.clone(),
        0.14,
    );
    let unload: Vec<Hex> = interaction.unload_targets.iter().copied().collect();
    add_mesh(
        &mut commands,
        &mut meshes,
        &unload,
        assets.overlay_cyan.clone(),
        0.14,
    );
    let supply: Vec<Hex> = interaction.supply_targets.iter().copied().collect();
    add_mesh(
        &mut commands,
        &mut meshes,
        &supply,
        assets.overlay_deploy.clone(),
        0.15,
    );
    let deploy: Vec<Hex> = interaction.deploy_cells.iter().copied().collect();
    add_mesh(
        &mut commands,
        &mut meshes,
        &deploy,
        assets.overlay_deploy.clone(),
        0.15,
    );
}

/// 战术支援目标选择：整张地图铺一层淡色，悬停格显示本次呼叫的火力覆盖区。
///
/// 悬停只改变覆盖区预览，因此与主高亮分开缓存，鼠标移动时不重建其他网格。
#[allow(clippy::too_many_arguments)]
fn sync_support_highlights(
    commands: &mut Commands,
    view: &crate::view::WorldView,
    root: Entity,
    assets: &WorldAssets,
    meshes: &mut Assets<Mesh>,
    state: &mut HighlightState,
) {
    let interaction = &view.interaction;
    let active = interaction.support_aim.is_some() && interaction.unit_sight.is_none();
    let key = active.then_some((view.revision, view.scene_revision, interaction.hover));
    if state.support_key == key {
        return;
    }
    state.support_key = key;
    for e in state.support_entities.drain(..) {
        if let Ok(mut ec) = commands.get_entity(e) {
            ec.despawn();
        }
    }
    let Some(_key) = key else {
        return;
    };
    let map = &view.map;
    let mut add =
        |commands: &mut Commands, cells: &[Hex], material: Handle<StandardMaterial>, y: f32| {
            if cells.is_empty() {
                return;
            }
            let mesh = crate::world::terrain::build_overlay_mesh(map, cells, y);
            state.support_entities.push(
                commands
                    .spawn((
                        Mesh3d(meshes.add(mesh)),
                        MeshMaterial3d(material),
                        Transform::default(),
                        ChildOf(root),
                    ))
                    .id(),
            );
        };
    let targets: Vec<Hex> = interaction.support_targets.iter().copied().collect();
    add(
        commands,
        &targets,
        assets.overlay_support.clone(),
        0.09,
    );
    let blast: Vec<Hex> = interaction.support_blast.iter().copied().collect();
    add(
        commands,
        &blast,
        assets.overlay_support_blast.clone(),
        0.14,
    );
    // 够得着这个落点的敌方防空武器（只标玩家看得见的）：压在覆盖预览之上。
    let aa: Vec<Hex> = interaction.support_aa.iter().copied().collect();
    add(
        commands,
        &aa,
        assets.overlay_support_aa.clone(),
        0.18,
    );
}

/// 选中/悬停环跟随单位/格子。
#[allow(clippy::too_many_arguments)]
pub fn update_rings(
    time: Res<Time>,
    frame: Option<Res<ViewFrame>>,
    local_hover: Res<crate::input::HoverHex>,
    visuals: Query<(&UnitVisual, &Transform), With<UnitVisual>>,
    mut selection: Query<
        (&mut Transform, &mut Visibility),
        (With<SelectionRing>, Without<HoverRing>, Without<UnitVisual>),
    >,
    mut hover: Query<
        (&mut Transform, &mut Visibility),
        (With<HoverRing>, Without<SelectionRing>, Without<UnitVisual>),
    >,
    mut hover_hex: Query<
        (&mut Transform, &mut Visibility),
        (
            With<HoverHexOutline>,
            Without<SelectionRing>,
            Without<HoverRing>,
            Without<SelectionHexOutline>,
            Without<UnitVisual>,
        ),
    >,
    mut selection_hex: Query<
        (&mut Transform, &mut Visibility),
        (
            With<SelectionHexOutline>,
            Without<SelectionRing>,
            Without<HoverRing>,
            Without<HoverHexOutline>,
            Without<UnitVisual>,
        ),
    >,
) {
    let _perf = crate::perf::span("world.highlights.update_rings");
    let Some(frame) = frame else {
        return;
    };
    let view = &frame.view;
    let interaction = &view.interaction;
    let t = time.elapsed_secs();
    let sel_vis = interaction.selected.as_ref();
    let sel_tf = sel_vis.and_then(|s| {
        visuals
            .iter()
            .find(|(v, _)| v.side == s.side && v.label == s.label)
            .map(|(v, _tf)| {
                let c = hexmap::axial_to_world(v.logical);
                let y = highlight_surface_y(&view.map, v.logical) + 0.18;
                (Vec3::new(c.x, y, c.y), v.air)
            })
    });
    for (mut tf, mut vis) in &mut selection {
        if let Some((p, air)) = sel_tf {
            *vis = Visibility::Visible;
            tf.translation = p;
            let s = 1.0 + (t * 2.4).sin() * 0.05;
            tf.scale = Vec3::splat(if air { s * 0.95 } else { s });
        } else {
            *vis = Visibility::Hidden;
        }
    }
    for (mut tf, mut vis) in &mut selection_hex {
        if let Some((p, _air)) = sel_tf {
            *vis = Visibility::Visible;
            tf.translation = p;
            tf.scale = Vec3::splat(1.0);
        } else {
            *vis = Visibility::Hidden;
        }
    }
    // 悬停优先用本地拾取结果（无宿主往返延迟），回退到视图下发值。
    let hover_target = local_hover.0.or(interaction.hover);
    for (mut tf, mut vis) in &mut hover {
        if let Some(h) = hover_target {
            let c = hexmap::axial_to_world(h);
            let y = highlight_surface_y(&view.map, h) + 0.2;
            *vis = Visibility::Visible;
            tf.translation = Vec3::new(c.x, y, c.y);
            // ring_mesh 的半径约为 1，生成时缩放到 4.4；每帧不能重置为 1.0，
            // 否则悬停环会缩成格心一个白色小点（并看似随鼠标漂移）。
            tf.scale = Vec3::splat(4.4);
        } else {
            *vis = Visibility::Hidden;
        }
    }
    for (mut tf, mut vis) in &mut hover_hex {
        if let Some(h) = hover_target {
            let c = hexmap::axial_to_world(h);
            let y = highlight_surface_y(&view.map, h) + 0.32;
            *vis = Visibility::Visible;
            tf.translation = Vec3::new(c.x, y, c.y);
            tf.scale = Vec3::splat(1.0);
        } else {
            *vis = Visibility::Hidden;
        }
    }
}

/// 幽灵标记与测距/LOS 检查器。
pub fn draw_gizmos(
    mut gizmos: Gizmos,
    frame: Option<Res<ViewFrame>>,
) {
    let _perf = crate::perf::span("world.highlights.draw_gizmos");
    let Some(frame) = frame else {
        return;
    };
    let view = &frame.view;
    let interaction = &view.interaction;
    let map = &view.map;
    // 悬停格描边由 HoverHexOutline 网格绘制；Gizmos 线在部分视角会留下白色小线段。
    // 敌方最后已知位置（幽灵）
    for ghost in &view.ghosts {
        if view.fog.enemy_units.contains(&ghost.hex) {
            continue;
        }
        let c = hexmap::axial_to_world(ghost.hex);
        let y = highlight_surface_y(map, ghost.hex) + 0.5;
        gizmos.circle(
            Isometry3d::new(
                Vec3::new(c.x, y, c.y),
                Quat::from_rotation_x(std::f32::consts::FRAC_PI_2),
            ),
            HEX_RADIUS * 0.55,
            Color::srgba(0.7, 0.74, 0.7, 0.35),
        );
    }
    // 测距/LOS 检查器：起点蓝色细柱、终点红色细柱、中间黄色连线。
    if interaction.ranger_mode {
        if let Some(first) = interaction.ranger_first {
            let start = ranger_pillar_pos(map, first);
            gizmos.line(start, start + Vec3::Y * 14.0, Color::srgb_u8(70, 150, 255));
            if let Some(end) = interaction.ranger_last.or(interaction.hover) {
                let end_pos = ranger_pillar_pos(map, end);
                gizmos.line(
                    end_pos,
                    end_pos + Vec3::Y * 14.0,
                    Color::srgb_u8(255, 72, 66),
                );
                gizmos.line(
                    start + Vec3::Y * 10.5,
                    end_pos + Vec3::Y * 10.5,
                    Color::srgb_u8(255, 214, 64),
                );
            }
        }
    }
}

fn ranger_pillar_pos(map: &MapView, h: Hex) -> Vec3 {
    let c = hexmap::axial_to_world(h);
    Vec3::new(c.x, highlight_surface_y(map, h) + 0.05, c.y)
}

/// 路径预览：用真实网格绘制折线和每格圆点，避免 Gizmos 线在部分视角下产生
/// 脱离路径的黄色/蓝色短线段。
pub fn sync_path_visual(
    mut commands: Commands,
    frame: Option<Res<ViewFrame>>,
    root: Query<Entity, With<WorldRoot>>,
    assets: Res<WorldAssets>,
    mut meshes: ResMut<Assets<Mesh>>,
    mut state: ResMut<PathVisual>,
    mut last_key: Local<u64>,
) {
    let _perf = crate::perf::span("world.highlights.sync_path_visual");
    let Some(frame) = frame else {
        return;
    };
    let view = &frame.view;
    let interaction = &view.interaction;
    let Some(selected) = interaction.selected.as_ref() else {
        if let Some(e) = state.entity.take() {
            if let Ok(mut ec) = commands.get_entity(e) {
                ec.despawn();
            }
        }
        return;
    };
    let key = view.revision;
    // 路径为空时必须清掉旧网格，即使 revision 没有变化。
    if interaction.path_preview.len() < 2 || interaction.unit_sight.is_some() {
        if let Some(e) = state.entity.take() {
            if let Ok(mut ec) = commands.get_entity(e) {
                ec.despawn();
            }
        }
        *last_key = key;
        state.key = key;
        return;
    }
    if state.entity.is_some() && *last_key == key && state.key == key {
        return;
    }
    *last_key = key;
    state.key = key;
    if let Some(e) = state.entity.take() {
        if let Ok(mut ec) = commands.get_entity(e) {
            ec.despawn();
        }
    }
    let Ok(root) = root.single() else {
        return;
    };
    let map = &view.map;
    let base_y = highlight_surface_y(map, selected.pos) + 1.2;
    let mut mb = MeshBuilder::new();
    for pair in interaction.path_preview.windows(2) {
        let a = hexmap::axial_to_world(pair[0]);
        let b = hexmap::axial_to_world(pair[1]);
        let d = (b - a).normalize_or_zero();
        let perp = Vec2::new(-d.y, d.x) * 0.18;
        mb.quad(
            [
                Vec3::new(a.x - perp.x, base_y, a.y - perp.y),
                Vec3::new(b.x - perp.x, base_y, b.y - perp.y),
                Vec3::new(b.x + perp.x, base_y, b.y + perp.y),
                Vec3::new(a.x + perp.x, base_y, a.y + perp.y),
            ],
            Vec3::Y,
            Color::WHITE,
        );
    }
    for h in &interaction.path_preview {
        let p = hexmap::axial_to_world(*h);
        mb.hex_face(p, base_y + 0.02, 0.55, Color::WHITE);
    }
    let e = commands
        .spawn((
            Mesh3d(meshes.add(mb.build())),
            MeshMaterial3d(assets.ring_gold.clone()),
            Transform::default(),
            ChildOf(root),
        ))
        .id();
    state.entity = Some(e);
}