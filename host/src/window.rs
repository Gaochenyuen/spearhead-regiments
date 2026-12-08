//! 窗口模式：Bevy 引擎 ↔ Luau 游戏帧桥接。
//!
//! 每帧：drain 引擎输入/UI 动作 → game.on_input(events, dt) + game.tick(dt)
//! → 脚本返回 {view?, ui?, screen?, exit?} → 更新 ViewFrame/UiFrame/状态。
//! 空闲帧（无输入、无 tick 产出）不产生视图更新，引擎按 revision 缓存。

use bevy::prelude::*;
use hexfield_render::{
    app,
    config::{AppState, EngineConfig},
    input::EngineInput,
    ui::{UiAction, UiFrame, UiTree},
    view::WorldView,
    ViewFrame,
};
use mlua::{LuaSerdeExt, Table, Value};
use std::path::Path;
use std::sync::Mutex;

#[derive(Resource)]
pub struct LuaBridge(pub Mutex<crate::lua::GameVm>);

pub fn run(game_dir: &Path, assets: &Path) {
    let vm = match crate::lua::GameVm::new(game_dir) {
        Ok(vm) => vm,
        Err(e) => {
            eprintln!("加载游戏失败: {e}");
            std::process::exit(1);
        }
    };
    let cfg = EngineConfig { width: 1600, height: 900, ..default() };
    let mut app = app::window(cfg, Some(assets.to_path_buf()), default());
    let empty: WorldView = serde_json::from_value(serde_json::json!({
        "revision": 0, "scene_revision": 0,
        "map": {"cols": 0, "rows": 0}, "sides": [], "units": {}
    })).expect("空 WorldView");
    app.insert_resource(ViewFrame::new(empty))
        .insert_resource(LuaBridge(Mutex::new(vm)))
        .add_systems(Startup, initial_frames)
        .add_systems(Update, bridge);
    app.run();
}

/// 调用脚本可选函数；不存在返回 None。
fn call_opt(vm: &crate::lua::GameVm, name: &str, args: &[Value]) -> Option<Value> {
    let f: mlua::Function = vm.game.get(name).ok()?;
    match f.call::<Value>(mlua::MultiValue::from_vec(args.to_vec())) {
        Ok(v) => Some(v),
        Err(e) => {
            eprintln!("[game.{name}] {e}");
            None
        }
    }
}

fn apply_response(vm: &crate::lua::GameVm, resp: Value, view: &mut ViewFrame, ui: &mut UiFrame, screen: &mut NextState<AppState>, exit: &mut EventWriter<AppExit>) {
    let Value::Table(t) = resp else { return };
    if let Ok(Some(v)) = t.get::<Option<Value>>("view") {
        match vm.lua.from_value::<WorldView>(v) {
            Ok(w) => view.view = w,
            Err(e) => eprintln!("[view 转换] {e}"),
        }
    }
    if let Ok(Some(v)) = t.get::<Option<Value>>("ui") {
        match vm.lua.from_value::<UiTree>(v) {
            Ok(tree) => {
                ui.tree = Some(tree);
                ui.revision += 1;
            }
            Err(e) => eprintln!("[ui 转换] {e}"),
        }
    }
    if let Ok(Some(s)) = t.get::<Option<String>>("screen") {
        match s.as_str() {
            "battle" => screen.set(AppState::InGame),
            "menu" => screen.set(AppState::MainMenu),
            _ => {}
        }
    }
    if t.get::<Option<bool>>("exit").ok().flatten().unwrap_or(false) {
        exit.write(AppExit::Success);
    }
}

fn initial_frames(bridge: Res<LuaBridge>, mut view: ResMut<ViewFrame>, mut ui: ResMut<UiFrame>, mut screen: ResMut<NextState<AppState>>, mut exit: EventWriter<AppExit>) {
    let vm = bridge.0.lock().unwrap();
    if let Some(v) = call_opt(&vm, "get_view", &[]) {
        if let Ok(w) = vm.lua.from_value::<WorldView>(v) {
            view.view = w;
        }
    }
    if let Some(v) = call_opt(&vm, "get_ui", &[]) {
        if let Ok(tree) = vm.lua.from_value::<UiTree>(v) {
            ui.tree = Some(tree);
            ui.revision += 1;
        }
    }
    if let Some(resp) = call_opt(&vm, "init", &[]) {
        apply_response(&vm, resp, &mut view, &mut ui, &mut screen, &mut exit);
    }
}

fn bridge(
    bridge: Res<LuaBridge>,
    mut inputs: EventReader<EngineInput>,
    mut actions: EventReader<UiAction>,
    time: Res<Time>,
    mut view: ResMut<ViewFrame>,
    mut ui: ResMut<UiFrame>,
    mut screen: ResMut<NextState<AppState>>,
    mut exit: EventWriter<AppExit>,
) {
    let mut events: Vec<serde_json::Value> = Vec::new();
    for ev in inputs.read() {
        let j = match ev {
            EngineInput::Hover { hex } => serde_json::json!({"type":"hover","hex":hex}),
            EngineInput::Click { hex } => serde_json::json!({"type":"click","hex":hex}),
            EngineInput::Key { code } => serde_json::json!({"type":"key","code":format!("{code:?}")}),
            EngineInput::Wheel { x, y } => serde_json::json!({"type":"wheel","x":x,"y":y}),
            EngineInput::MarkerClick { side, label } => serde_json::json!({"type":"marker_click","side":side,"label":label}),
        };
        events.push(j);
    }
    for a in actions.read() {
        events.push(serde_json::json!({"type":"ui_action","id":a.id,"kind":a.kind,"payload":a.payload}));
    }
    let dt = time.delta_secs();
    let vm = bridge.0.lock().unwrap();
    if !events.is_empty() {
        let ev = vm.lua.to_value(&events).unwrap_or(Value::Nil);
        if let Some(resp) = call_opt(&vm, "on_input", &[ev, vm.lua.to_value(&dt).unwrap_or(Value::Nil)]) {
            apply_response(&vm, resp, &mut view, &mut ui, &mut screen, &mut exit);
        }
    }
    // 播放/定时器推进（脚本无 tick 时零开销）
    if let Some(resp) = call_opt(&vm, "tick", &[vm.lua.to_value(&dt).unwrap_or(Value::Nil)]) {
        apply_response(&vm, resp, &mut view, &mut ui, &mut screen, &mut exit);
    }
}