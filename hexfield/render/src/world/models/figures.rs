//! Indexed Blender figures, baked in metres (+X forward, +Y up).
use super::MeshBuilder;
use crate::config::ModelFaction;
use bevy::prelude::*;
use std::{collections::HashMap, path::Path};

struct FigureMesh {
    muzzle: Vec3,
    vertices: Vec<u8>,
    indices: Vec<u8>,
}

pub struct FigureLibrary(HashMap<String, FigureMesh>);

impl FigureLibrary {
    pub fn load(root: &Path) -> Self {
        let path = root.join("models/infantry/figures.meshpack");
        let data = std::fs::read(&path).unwrap_or_else(|e| panic!("{}: {e}", path.display()));
        Self::decode(&data).unwrap_or_else(|e| panic!("{}: {e}", path.display()))
    }

    fn decode(bytes: &[u8]) -> Result<Self, &'static str> {
        let mut data = bytes.strip_prefix(b"FIG1").ok_or("expected FIG1")?;
        let mut figures = HashMap::new();
        while !data.is_empty() {
            let header = data.get(..52).ok_or("truncated figure header")?;
            let name = std::str::from_utf8(&header[..32])
                .map_err(|_| "invalid figure name")?
                .trim_end_matches('\0');
            let word = |i: usize| header[i..i + 4].try_into().unwrap();
            let count = |i| u32::from_le_bytes(word(i)) as usize;
            let vertex_bytes = count(32).checked_mul(12).ok_or("vertex count overflow")?;
            let index_bytes = count(36).checked_mul(2).ok_or("index count overflow")?;
            data = &data[52..];
            let (vertices, rest) = data
                .split_at_checked(vertex_bytes)
                .ok_or("truncated vertices")?;
            let (indices, rest) = rest
                .split_at_checked(index_bytes)
                .ok_or("truncated indices")?;
            let f = |i| f32::from_le_bytes(word(i));
            let mesh = FigureMesh {
                muzzle: Vec3::new(f(40), f(44), f(48)),
                vertices: vertices.to_vec(),
                indices: indices.to_vec(),
            };
            if figures.insert(name.to_owned(), mesh).is_some() {
                return Err("duplicate figure name");
            }
            data = rest;
        }
        Ok(Self(figures))
    }

    pub(super) fn append(
        &self,
        mb: &mut MeshBuilder,
        faction: ModelFaction,
        coarse: bool,
        pose: &str,
        weapon: &str,
        base: Vec3,
        yaw: f32,
    ) -> Vec3 {
        let side = if faction == ModelFaction::Us {
            "us"
        } else {
            "ru"
        };
        let lod = if coarse { "lod_" } else { "" };
        let mesh = &self.0[format!("{lod}{side}_{pose}_{weapon}").as_str()];
        let rotation = Quat::from_rotation_y(yaw);
        let vertices = mesh.vertices.chunks_exact(12).map(|v| {
            let axis = |i: usize| f32::from(i16::from_le_bytes([v[i], v[i + 1]])) / 4096.;
            let normal = Vec3::new(v[6] as i8 as f32, v[7] as i8 as f32, v[8] as i8 as f32)
                .normalize_or_zero();
            (
                base + rotation * Vec3::new(axis(0), axis(2), axis(4)),
                rotation * normal,
                Color::srgb_u8(v[9], v[10], v[11]),
            )
        });
        mb.append_indexed(
            vertices,
            mesh.indices
                .chunks_exact(2)
                .map(|i| u16::from_le_bytes([i[0], i[1]]) as u32),
        );
        base + rotation * mesh.muzzle
    }
}
#[cfg(test)]
pub(super) fn test_library() -> &'static FigureLibrary {
    static LIBRARY: std::sync::OnceLock<FigureLibrary> = std::sync::OnceLock::new();
    LIBRARY.get_or_init(|| {
        FigureLibrary::load(&crate::config::resolve_assets_dir(&Default::default()))
    })
}
