//! 战术支援演出（炮兵齐射/攻击机/防空）。
//! TODO(stage2): 从旧 renderer/world/support.rs 移植；
//! 当前保留组件/资源/系统注册点。

use bevy::prelude::*;

#[derive(Component)]
pub struct StrikeShell;
#[derive(Component)]
pub struct Jet;
#[derive(Component)]
pub struct AaMissile;
#[derive(Component)]
pub struct Bomb;
#[derive(Component)]
pub struct SupportMarker;
#[derive(Component)]
pub struct SupportMarkerRing;

#[derive(Resource, Default)]
pub struct SupportMarkerState;

pub fn tick_support() {
    // TODO(stage2): 支援演出生命周期。
}

pub fn sync_support_markers() {
    // TODO(stage2): 待抵达落点标记。
}

pub fn animate_support_markers() {
    // TODO(stage2): 落点脉冲环动画。
}
