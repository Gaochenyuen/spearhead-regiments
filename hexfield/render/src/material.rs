//! Repeating mipmapped textures and triangle batches for authored surfaces.
use bevy::asset::RenderAssetUsages;
use bevy::image::{ImageAddressMode, ImageSampler, ImageSamplerDescriptor};
use bevy::prelude::*;
use bevy::render::mesh::PrimitiveTopology;
// 为远景生成逐级缩小的纹理，防止瓦片和窗框在缩放、平移时闪烁。
pub fn repeating_texture(path: &std::path::Path) -> Image {
    let mut level = image::open(path)
        .unwrap_or_else(|e| panic!("{}: {e}", path.display()))
        .into_rgba8();
    let mut image = Image::from_dynamic(level.clone().into(), true, RenderAssetUsages::default());
    let data = image.data.as_mut().expect("RGBA 像素");
    while level.width() > 1 || level.height() > 1 {
        level = image::imageops::thumbnail(
            &level,
            (level.width() / 2).max(1),
            (level.height() / 2).max(1),
        );
        data.extend_from_slice(level.as_raw());
        image.texture_descriptor.mip_level_count += 1;
    }
    image.sampler = ImageSampler::Descriptor(ImageSamplerDescriptor {
        address_mode_u: ImageAddressMode::Repeat,
        address_mode_v: ImageAddressMode::Repeat,
        ..ImageSamplerDescriptor::linear()
    });
    image
}

#[derive(Default)]
pub struct Surface {
    pub positions: Vec<Vec3>,
    pub normals: Vec<Vec3>,
    pub uvs: Vec<Vec2>,
}

impl Surface {
    pub fn triangle(&mut self, points: [Vec3; 3], uvs: [Vec2; 3]) {
        let normal = (points[1] - points[0])
            .cross(points[2] - points[0])
            .normalize_or_zero();
        self.positions.extend(points);
        self.normals.extend([normal; 3]);
        self.uvs.extend(uvs);
    }

    pub fn mesh(self) -> Mesh {
        Mesh::new(
            PrimitiveTopology::TriangleList,
            RenderAssetUsages::default(),
        )
        .with_inserted_attribute(Mesh::ATTRIBUTE_POSITION, self.positions)
        .with_inserted_attribute(Mesh::ATTRIBUTE_NORMAL, self.normals)
        .with_inserted_attribute(Mesh::ATTRIBUTE_UV_0, self.uvs)
    }
}
