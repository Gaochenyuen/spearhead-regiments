//! 单位兵牌图标（CPU 光栅化剪影）。
//! TODO(stage2): 从旧 renderer/badges.rs 移植 128×80 剪影光栅化；
//! 当前仅保留资源/系统注册点与阵营色辅助。

use crate::view::SideStyle;
use bevy::prelude::*;

/// 兵牌颜色（默认调色板与旧版一致：#5aa2dc / #d46755）。
pub fn side_color(sides: &[SideStyle], side: u8) -> Color {
    let style = sides
        .get(side as usize)
        .or_else(|| sides.first())
        .cloned()
        .unwrap_or_else(|| SideStyle::default_palette().remove(side.min(1) as usize));
    let [r, g, b] = style.color;
    Color::srgb_u8(r, g, b)
}

/// 兵牌图标缓存。
#[derive(Resource, Default)]
pub struct BadgeAssets;

/// 处理 BadgeRequest（stage2 实现）。
pub fn fulfill_requests() {
    // TODO(stage2): 投影车体/炮塔几何生成剪影兵牌。
}
