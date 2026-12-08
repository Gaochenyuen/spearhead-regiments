//! 视觉特效：曳光/弹道/爆炸/烟幕/残骸。
//! TODO(stage2): 从旧 renderer/world/fx.rs 移植完整演出；
//! 当前保留队列/组件/系统注册点，并把 ViewFrame.effects 收集进队列。

use crate::view::EffectEvent;
use crate::ViewFrame;
use bevy::prelude::*;

/// 待播放的视觉事件队列。
#[derive(Resource, Default)]
pub struct VisualQueue {
    pub items: Vec<EffectEvent>,
}

#[derive(Component)]
pub struct Tracer;
#[derive(Component)]
pub struct Projectile;
#[derive(Component)]
pub struct Explosion;
#[derive(Component)]
pub struct SmokePuff;
#[derive(Component)]
pub struct CellSmoke;
#[derive(Component)]
pub struct LightFade;
#[derive(Component)]
pub struct MuzzleFlash;

pub struct FxPlugin;

impl Plugin for FxPlugin {
    fn build(&self, app: &mut App) {
        app.init_resource::<VisualQueue>();
    }
}

/// 收集本视图附带的特效事件（按 revision 去重）。
pub fn collect_visuals(
    frame: Option<Res<ViewFrame>>,
    mut queue: ResMut<VisualQueue>,
    mut last: Local<u64>,
) {
    let Some(frame) = frame else { return };
    if frame.view.revision == *last {
        return;
    }
    *last = frame.view.revision;
    queue.items.extend(frame.view.effects.iter().cloned());
}

pub fn process_visuals(mut queue: ResMut<VisualQueue>) {
    // TODO(stage2): 把队列事件变成曳光/弹道/爆炸/烟幕实体。
    queue.items.clear();
}

pub fn tick_fx() {
    // TODO(stage2): 特效生命周期。
}

pub fn sync_smoke_field() {
    // TODO(stage2): 按 ViewFrame.smoke 生成持续烟团。
}
