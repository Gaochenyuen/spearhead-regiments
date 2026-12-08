//! 战场输入：屏幕→六角格拾取、点击/悬停/按键/滚轮 → 通用 [`EngineInput`] 事件。
//!
//! 引擎不做任何游戏判定：宿主 drains 这些事件并转发给自己的脚本层
//! （Luau 等），再把结果写回 [`crate::ViewFrame`]。指针落在 UI 上
//! （[`crate::config::PointerState`]）或有模态遮罩时不产生地图事件。

use crate::camera::MainCamera;
use crate::config::{AppState, ModalState, PointerState};
use crate::view::{Hex, MapView};
use crate::ViewFrame;
use bevy::prelude::*;
use bevy::window::PrimaryWindow;

/// 引擎 → 宿主的通用输入事件。
#[derive(Event, Clone, Debug)]
pub enum EngineInput {
    /// 悬停格变化（None = 移出地图）。
    Hover { hex: Option<Hex> },
    /// 左键轻点（位移未超过拖动阈值）；None = 点在地图外。
    Click { hex: Option<Hex> },
    /// 按键按下（宿主自行映射语义；镜头快捷键由 CameraPlugin 内部消费）。
    Key { code: KeyCode },
    /// 滚轮滚动（镜头缩放由 CameraPlugin 内部消费）。
    Wheel { x: f32, y: f32 },
    /// 点击了某个单位的屏幕兵牌。
    MarkerClick { side: u8, label: String },
}

/// 宿主可置位以临时屏蔽地图输入（例如播放演出期间）。
#[derive(Resource, Default)]
pub struct InputBlocked(pub bool);

/// 本地悬停格（引擎拾取结果；stage2 高亮可直接读取，无需宿主往返）。
#[derive(Resource, Default)]
pub struct HoverHex(pub Option<Hex>);

pub struct InputPlugin;

impl Plugin for InputPlugin {
    fn build(&self, app: &mut App) {
        app.add_event::<EngineInput>()
            .init_resource::<InputBlocked>()
            .init_resource::<HoverHex>()
            .add_systems(
                Update,
                (pick_and_click, forward_keys_and_wheel)
                    .chain()
                    .run_if(in_state(AppState::InGame)),
            );
    }
}

#[derive(Default)]
struct ClickState {
    start: Vec2,
    dragging: bool,
}

fn pick_and_click(
    windows: Query<&Window, With<PrimaryWindow>>,
    camera: Query<(&Camera, &GlobalTransform), With<MainCamera>>,
    frame: Option<Res<ViewFrame>>,
    pointer: Res<PointerState>,
    over_ui_res: Res<crate::ui::PointerOverUi>,
    modal: Res<ModalState>,
    blocked: Res<InputBlocked>,
    buttons: Res<ButtonInput<MouseButton>>,
    mut hover_res: ResMut<HoverHex>,
    ui_interactions: Query<&bevy::prelude::Interaction, With<Node>>,
    mut out: EventWriter<EngineInput>,
    mut click: Local<Option<ClickState>>,
    mut last_hover: Local<Option<Hex>>,
) {
    let _perf = crate::perf::span("input.pick_and_click");
    let Some(frame) = frame else {
        return;
    };
    if modal.any() || blocked.0 {
        *click = None;
        return;
    }
    let over_ui = pointer.over_ui
        || over_ui_res.0
        || ui_interactions
            .iter()
            .any(|i| !matches!(i, bevy::prelude::Interaction::None));
    if over_ui {
        *click = None;
        return;
    }
    let Ok(window) = windows.single() else {
        return;
    };
    let Some(cursor) = window.cursor_position() else {
        return;
    };
    let Ok((camera, cam_tf)) = camera.single() else {
        return;
    };
    let Ok(ray) = camera.viewport_to_world(cam_tf, cursor) else {
        return;
    };
    let hover = pick_hex(&frame.view.map, ray.origin, *ray.direction);
    if hover != *last_hover {
        *last_hover = hover;
        hover_res.0 = hover;
        out.write(EngineInput::Hover { hex: hover });
    }

    // 左键按下先记位置；位移超过阈值视为镜头拖动，不再触发选择。
    if buttons.just_pressed(MouseButton::Left) {
        *click = Some(ClickState {
            start: cursor,
            dragging: false,
        });
    }
    if let Some(state) = click.as_mut() {
        if buttons.pressed(MouseButton::Left) {
            state.dragging |= state.start.distance(cursor) > 6.0;
        }
        if buttons.just_released(MouseButton::Left) {
            let was_drag = state.dragging;
            *click = None;
            if !was_drag {
                out.write(EngineInput::Click { hex: hover });
            }
        }
    }
}

/// 把原始按键/滚轮转发给宿主（游戏语义由宿主解释）。
fn forward_keys_and_wheel(
    keys: Res<ButtonInput<KeyCode>>,
    mut wheel: EventReader<bevy::input::mouse::MouseWheel>,
    modal: Res<ModalState>,
    blocked: Res<InputBlocked>,
    mut out: EventWriter<EngineInput>,
) {
    if modal.any() || blocked.0 {
        wheel.clear();
        return;
    }
    for code in keys.get_just_pressed() {
        out.write(EngineInput::Key { code: *code });
    }
    for ev in wheel.read() {
        out.write(EngineInput::Wheel { x: ev.x, y: ev.y });
    }
}

/// 世界坐标 → 地图格（带一次地形高度校正与屋顶拾取）。
pub fn pick_hex(map: &MapView, origin: Vec3, dir: Vec3) -> Option<Hex> {
    // 先与 y=0 平面求交，再用该格高度做一次校正。
    let p0 = crate::hexmap::ray_plane_y(origin, dir, 0.0)?;
    let h0 = crate::hexmap::world_to_axial(p0.x, p0.z);
    let y = crate::world::terrain::tile_center_y(map, h0);
    let p1 = crate::hexmap::ray_plane_y(origin, dir, y).unwrap_or(p0);
    let h = crate::hexmap::world_to_axial(p1.x, p1.z);
    if let Some(roof) = crate::world::buildings::pick_roof(map, origin, dir, y) {
        return Some(roof);
    }
    if crate::hexmap::hex_in_map(h, map.cols, map.rows) {
        Some(h)
    } else {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn vertical_ray_picks_hex_center() {
        let map = MapView { cols: 12, rows: 8, ..default() };
        for row in 0..8 {
            for col in 0..12 {
                let h = crate::hexmap::offset_to_axial(col, row);
                let p = crate::hexmap::axial_to_world(h);
                let origin = Vec3::new(p.x, 120.0, p.y);
                let picked = pick_hex(&map, origin, Vec3::NEG_Y);
                assert_eq!(picked, Some(h), "col={col} row={row}");
            }
        }
    }

    #[test]
    fn ray_outside_map_returns_none() {
        let map = MapView { cols: 4, rows: 4, ..default() };
        let origin = Vec3::new(500.0, 120.0, 500.0);
        assert_eq!(pick_hex(&map, origin, Vec3::NEG_Y), None);
    }

    #[test]
    fn elevated_hex_pick_corrects_height() {
        let mut map = MapView { cols: 8, rows: 8, ..default() };
        let h = crate::hexmap::offset_to_axial(4, 4);
        map.elevations.insert(h, 3);
        let p = crate::hexmap::axial_to_world(h);
        // 从斜上方射向该格中心：高度校正后仍应命中该格。
        let target = Vec3::new(p.x, crate::world::terrain::tile_center_y(&map, h), p.y);
        let origin = target + Vec3::new(30.0, 80.0, 30.0);
        let dir = (target - origin).normalize();
        assert_eq!(pick_hex(&map, origin, dir), Some(h));
    }
}