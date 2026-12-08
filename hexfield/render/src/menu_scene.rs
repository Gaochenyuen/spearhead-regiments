//! 主菜单 3D 场景。
//! TODO(stage2): 从旧 renderer/menu_scene.rs 移植菜单布景与镜头动画。

use bevy::prelude::*;

#[derive(Component)]
pub struct MenuSceneRoot;

#[derive(Component)]
pub struct MenuCamera;

pub fn ensure_menu_scene() {
    // TODO(stage2): 菜单布景。
}

pub fn animate_menu_camera() {
    // TODO(stage2): 菜单镜头动画。
}

pub fn cleanup(mut commands: Commands, roots: Query<Entity, With<MenuSceneRoot>>) {
    for e in &roots {
        commands.entity(e).despawn();
    }
}
