//! 战场单位兵牌：剪影/武器徽章 + 顶部血条 + 压制圆点，屏幕投影跟随 3D 单位。
//!
//! 宿主可以提供自己的 `HudRoot`（UI 根节点）；没有时引擎自举一个全屏根。
//! 点击兵牌发出 [`crate::input::EngineInput::MarkerClick`]，由宿主解释。

use crate::config::EngineConfig;
use crate::input::EngineInput;
use crate::presentation::{BadgeRequest, ExternalMarkers, MainCamera, MarkerAnchor};
use crate::view::SideStyle;
use crate::ViewFrame;
use bevy::prelude::*;
use bevy::ui::widget::ImageNode;
use bevy::ui::FocusPolicy;
use bevy::window::PrimaryWindow;
use std::collections::{HashMap, HashSet};

/// 兵牌宽度（像素）。
const MARK_W: f32 = 54.0;
/// 兵牌图标高度。
const PLATE_H: f32 = 34.0;
/// 顶部血条（粗实线）高度。
const HP_LINE_H: f32 = 5.0;
/// 压制圆点行高度。
const PIP_ROW_H: f32 = 8.0;
/// 单个压制圆点直径。
const PIP_DOT: f32 = 5.0;
/// 单个兵牌最多显示的圆点数。
const MAX_PIPS: usize = 10;

/// HUD 根节点（宿主可自带；引擎在没有时自举）。
#[derive(Component)]
pub struct HudRoot;

#[derive(Component)]
pub struct MarkersRoot;

#[derive(Component)]
pub struct UnitMarker {
    pub side: u8,
    pub label: String,
    pub model: String,
    pub faction: u8,
    pub air: bool,
    pub foot: bool,
}

/// 兵牌顶部的血条；单位只在增删/改模型时重建兵牌，血量变化只更新宽度。
#[derive(Component)]
pub struct MarkerHpBar {
    side: u8,
    label: String,
}

/// 兵牌血量条上方的压制圆点。
#[derive(Component)]
pub struct MarkerPip {
    side: u8,
    label: String,
    slot: usize,
    width: f32,
    dot: f32,
}

/// 兵牌点击按钮（发出 MarkerClick 事件）。
#[derive(Component)]
pub struct MarkerButton {
    pub side: u8,
    pub label: String,
}

pub fn attach_roots(mut commands: Commands, roots: Query<Entity, Added<HudRoot>>) {
    for hud_root in &roots {
        spawn_markers_root(&mut commands, hud_root);
    }
}

/// 宿主没有提供 UI 相机时自举一个（与 3D 相机共享渲染目标与 MSAA）。
/// 旧版的 UI 相机由 UI 层创建；引擎独立使用时由此系统补上。
pub fn ensure_ui_camera(
    mut commands: Commands,
    cfg: Res<EngineConfig>,
    target: Res<crate::config::RenderTargetImage>,
    cameras: Query<(), With<Camera2d>>,
    markers: Query<(), With<MarkersRoot>>,
) {
    if !cameras.is_empty() || markers.is_empty() {
        return;
    }
    commands.spawn((
        Camera2d,
        bevy::ui::IsDefaultUiCamera,
        Camera {
            hdr: false,
            order: 1,
            // 不清屏：3D 相机已经画过同一目标。
            clear_color: bevy::render::camera::ClearColorConfig::None,
            target: target
                .0
                .clone()
                .map(|h| bevy::render::camera::RenderTarget::Image(h.into()))
                .unwrap_or_default(),
            ..default()
        },
        crate::config::msaa_setting(cfg.msaa),
    ));
}

/// 宿主没有提供 HudRoot 时自举一个全屏 UI 根。
pub fn ensure_root(mut commands: Commands, huds: Query<(), With<HudRoot>>) {
    if huds.is_empty() {
        commands.spawn((
            HudRoot,
            Node {
                position_type: PositionType::Absolute,
                width: Val::Percent(100.0),
                height: Val::Percent(100.0),
                ..default()
            },
        ));
        // MarkersRoot 由 attach_roots 在下一帧挂上，避免重复生成。
    }
}

fn spawn_markers_root(commands: &mut Commands, hud_root: Entity) {
    let root = commands
        .spawn((
            MarkersRoot,
            Node {
                position_type: PositionType::Absolute,
                width: Val::Percent(100.0),
                height: Val::Percent(100.0),
                ..default()
            },
            GlobalZIndex(-1),
        ))
        .id();
    commands.entity(hud_root).add_child(root);
}

#[allow(clippy::too_many_arguments)]
pub fn sync_markers(
    mut commands: Commands,
    frame: Option<Res<ViewFrame>>,
    cfg: Res<EngineConfig>,
    mut marker_queries: ParamSet<(
        Query<Entity, With<MarkersRoot>>,
        Query<
            (Entity, &UnitMarker, &mut Node, &mut Visibility),
            (Without<MarkerHpBar>, Without<MarkerPip>),
        >,
        Query<(&MarkerHpBar, &mut Node), (Without<UnitMarker>, Without<MarkerPip>)>,
        Query<(&MarkerPip, &mut Node), (Without<UnitMarker>, Without<MarkerHpBar>)>,
    )>,
    external: Option<Res<ExternalMarkers>>,
    visuals: Query<(&MarkerAnchor, &Transform)>,
    camera: Query<(&Camera, &GlobalTransform), With<MainCamera>>,
    windows: Query<&Window, With<PrimaryWindow>>,
    headless: Option<Res<crate::config::HeadlessRender>>,
    mut last: Local<(u64, u8, u16)>,
) {
    let _perf = crate::perf::span("ui.markers.sync_markers");
    let Some(frame) = frame else {
        return;
    };
    let view = &frame.view;
    let Ok(root) = marker_queries.p0().single() else {
        return;
    };
    if !cfg.unit_markers {
        for (_, _, mut node, _) in &mut marker_queries.p1() {
            node.display = Display::None;
        }
        // 重新打开标牌时强制重建，避免一直保持隐藏。
        *last = (u64::MAX, u8::MAX, u16::MAX);
        return;
    }
    let scale = cfg.marker_scale.clamp(0.6, 1.8);
    let mark_w = MARK_W * scale;
    let plate_h = PLATE_H * scale;
    let hp_h = (HP_LINE_H * scale).max(2.0);
    let pip_h = (PIP_ROW_H * scale).max(5.0);
    let pip_dot = (PIP_DOT * scale).max(3.0);
    let mark_h = plate_h + hp_h + pip_h;
    let scale_key = (scale * 100.0).round() as u16;
    // 只有场景、兵模档位或兵牌大小变化时才整体重建。
    let global_key = (view.scene_revision, cfg.model_detail as u8, scale_key);
    let rebuild_all = *last != global_key;
    *last = global_key;

    let mut existing: HashMap<(u8, String), (Entity, String, u8)> = marker_queries
        .p1()
        .iter()
        .map(|(e, m, _, _)| ((m.side, m.label.clone()), (e, m.model.clone(), m.faction)))
        .collect();
    if rebuild_all {
        for (_, (e, _, _)) in existing.drain() {
            commands.entity(e).despawn();
        }
    }

    let mut seen: HashSet<(u8, String)> = HashSet::new();
    for u in view.units.values().chain(view.air_units.values()) {
        let k = (u.side, u.label.clone());
        if !seen.insert(k.clone()) {
            continue;
        }
        if let Some((entity, model, faction)) = existing.remove(&k) {
            if model == u.model && faction == u.faction {
                continue;
            }
            commands.entity(entity).despawn();
        }
        let team_color = crate::badges::side_color(&view.sides, u.side);
        let chip = commands
            .spawn((
                UnitMarker {
                    side: u.side,
                    label: u.label.clone(),
                    model: u.model.clone(),
                    faction: u.faction,
                    air: u.air,
                    foot: u.foot,
                },
                Node {
                    position_type: PositionType::Absolute,
                    flex_direction: FlexDirection::Column,
                    align_items: AlignItems::Center,
                    row_gap: Val::Px(0.0),
                    ..default()
                },
                Visibility::Hidden,
                ChildOf(root),
            ))
            .id();
        commands.entity(chip).with_children(|p| {
            // 压制圆点行：位于血条上方，圆点数量 = display_suppression。
            p.spawn(Node {
                width: Val::Px(mark_w),
                height: Val::Px(pip_h),
                position_type: PositionType::Relative,
                flex_shrink: 0.0,
                ..default()
            })
            .with_children(|p| {
                for slot in 0..MAX_PIPS {
                    p.spawn((
                        MarkerPip {
                            side: u.side,
                            label: u.label.clone(),
                            slot,
                            width: mark_w,
                            dot: pip_dot,
                        },
                        Node {
                            position_type: PositionType::Absolute,
                            display: Display::None,
                            width: Val::Px(pip_dot),
                            height: Val::Px(pip_dot),
                            top: Val::Px((pip_h - pip_dot) * 0.5),
                            ..default()
                        },
                        BackgroundColor(Color::srgb_u8(228, 62, 52)),
                        BorderRadius::all(Val::Px(pip_dot * 0.5)),
                    ));
                }
            });
            // 顶部血条：一条按剩余 HP 比例绘制长度的粗实线。
            let max = u.max_hp.max(1);
            let ratio = (u.hp as f32 / max as f32).clamp(0.0, 1.0);
            p.spawn((
                MarkerHpBar {
                    side: u.side,
                    label: u.label.clone(),
                },
                Node {
                    width: Val::Px(mark_w * ratio),
                    height: Val::Px(hp_h),
                    align_self: AlignSelf::FlexStart,
                    ..default()
                },
                BackgroundColor(team_color),
            ));
            // 剪影/徽章图标牌：点击兵牌本身选取单位。
            let plate_bg = Color::srgba(0.04, 0.055, 0.05, 0.88);
            p.spawn((
                Button,
                Interaction::default(),
                FocusPolicy::Block,
                MarkerButton {
                    side: u.side,
                    label: u.label.clone(),
                },
                Node {
                    width: Val::Px(mark_w),
                    height: Val::Px(plate_h),
                    justify_content: JustifyContent::Center,
                    align_items: AlignItems::Center,
                    border: UiRect::all(Val::Px(1.0)),
                    ..default()
                },
                BackgroundColor(plate_bg),
                BorderRadius::all(Val::Px(5.0 * scale)),
                BorderColor(team_color.with_alpha(0.72)),
                BoxShadow::new(
                    Color::srgba(0.0, 0.0, 0.0, 0.45),
                    Val::Px(0.0),
                    Val::Px(2.0 * scale),
                    Val::Px(0.0),
                    Val::Px(6.0 * scale),
                ),
            ))
            .with_children(|p| {
                if external.is_some() {
                    p.spawn((
                        Text::new(u.label.clone()),
                        TextFont {
                            font_size: plate_h * 0.8,
                            ..default()
                        },
                        TextColor(team_color),
                    ));
                    return;
                }
                p.spawn((
                    ImageNode::default(),
                    BadgeRequest {
                        model: u.model.clone(),
                        side: u.side,
                        faction: u.faction,
                        detail: cfg.model_detail,
                    },
                    Node {
                        width: Val::Px((mark_w - 2.0).max(1.0)),
                        height: Val::Px((plate_h - 2.0).max(1.0)),
                        ..default()
                    },
                ));
            });
        });
    }

    // 视图里消失的单位直接移除兵牌（播放延迟由游戏侧连续视图表达）。
    for (_, (e, _, _)) in existing.drain() {
        commands.entity(e).despawn();
    }

    // 血量变化只改血条宽度，不重建兵牌（使用锚点里的显示血量）。
    let projected;
    let anchors = if let Some(external) = &external {
        &external.0
    } else {
        let Ok((camera, transform)) = camera.single() else {
            return;
        };
        projected = visuals
            .iter()
            .filter_map(|(v, tf)| v.screen_marker(tf.translation, camera, transform, &cfg))
            .collect();
        &projected
    };
    let positions: HashMap<_, _> = anchors
        .iter()
        .map(|m| ((m.side, m.label.clone()), m))
        .collect();
    for (bar, mut node) in &mut marker_queries.p2() {
        if let Some(anchor) = positions.get(&(bar.side, bar.label.clone())) {
            let ratio = (anchor.hp as f32 / anchor.max_hp.max(1) as f32).clamp(0.0, 1.0);
            set_px(&mut node.width, mark_w * ratio);
        }
    }

    // 压制圆点：显示层 suppression（受压制方回合结束时才清除）。
    let suppression: HashMap<(u8, String), i32> = view
        .units
        .values()
        .chain(view.air_units.values())
        .map(|u| ((u.side, u.label.clone()), u.display_suppression))
        .collect();
    for (pip, mut node) in &mut marker_queries.p3() {
        let count = suppression
            .get(&(pip.side, pip.label.clone()))
            .copied()
            .unwrap_or(0)
            .clamp(0, MAX_PIPS as i32) as usize;
        if pip.slot >= count {
            set_display(&mut node, Display::None);
        } else {
            let frac = (pip.slot as f32 + 1.0) / (count as f32 + 1.0);
            set_px(&mut node.left, (pip.width * frac - pip.dot * 0.5).max(0.0));
            set_display(&mut node, Display::Flex);
        }
    }

    // 逐帧投影
    let (view_w, view_h) = if let Ok(window) = windows.single() {
        (window.width(), window.height())
    } else if let Some(h) = headless.as_ref() {
        (h.width as f32, h.height as f32)
    } else {
        return;
    };
    for (_, marker, mut node, mut vis) in &mut marker_queries.p1() {
        let Some(anchor) = positions.get(&(marker.side, marker.label.clone())) else {
            set_display(&mut node, Display::None);
            continue;
        };
        let screen = Vec2::from_array(anchor.screen);
        if screen.x < -80.0
            || screen.y < -40.0
            || screen.x > view_w + 80.0
            || screen.y > view_h + 40.0
        {
            set_display(&mut node, Display::None);
        } else {
            set_display(&mut node, Display::Flex);
            set_visibility(&mut vis, Visibility::Visible);
            let stag = (marker.label.chars().next().map(|c| c as u32).unwrap_or(0) % 4) as f32
                * 9.0
                * cfg.model_scale(marker.air, marker.foot);
            set_px(&mut node.left, screen.x - mark_w * 0.5);
            // 血条 + 剪影图标整体挂在单位上方（不再显示字符序号）。
            set_px(&mut node.top, screen.y - (mark_h + 5.0) - stag);
        }
    }
}

/// 兵牌点击 → 通用输入事件（宿主转发给脚本层）。
pub fn marker_clicks(
    buttons: Query<(&Interaction, &MarkerButton), Changed<Interaction>>,
    mut out: EventWriter<EngineInput>,
) {
    for (interaction, button) in &buttons {
        if *interaction == Interaction::Pressed {
            out.write(EngineInput::MarkerClick {
                side: button.side,
                label: button.label.clone(),
            });
        }
    }
}

/// 只在布局属性真正变化时写入，避免静态画面下每帧触发整棵 UI 重排。
fn set_display(node: &mut Node, value: Display) {
    if node.display != value {
        node.display = value;
    }
}

fn set_visibility(vis: &mut Visibility, value: Visibility) {
    if *vis != value {
        *vis = value;
    }
}

fn set_px(value: &mut Val, px: f32) {
    match *value {
        Val::Px(old) if (old - px).abs() < 0.25 => {}
        _ => *value = Val::Px(px),
    }
}

/// 供测试/宿主使用的调色板辅助。
pub fn marker_color(sides: &[SideStyle], side: u8) -> Color {
    crate::badges::side_color(sides, side)
}