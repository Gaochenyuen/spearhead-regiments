//! Indexed vertex-colour meshes and geometry primitives.
use bevy::asset::RenderAssetUsages;
use bevy::prelude::*;
use bevy::render::mesh::{Indices, PrimitiveTopology, VertexAttributeValues};

/// 顶点色网格构造器。
#[derive(Default)]
pub struct MeshBuilder {
    pos: Vec<[f32; 3]>,
    nor: Vec<[f32; 3]>,
    col: Vec<[f32; 4]>,
    idx: Vec<u32>,
    /// 把方向光烘焙进顶点色；配合 unlit 材质可得到稳定、无需阴影贴图的低多边形明暗。
    bake_light: bool,
}

fn lin(c: Color) -> [f32; 4] {
    c.to_linear().to_f32_array()
}

impl MeshBuilder {
    pub fn new() -> Self {
        Self {
            bake_light: true,
            ..Default::default()
        }
    }

    /// 关闭烘焙光照（例如地形使用真实光照）。
    pub fn without_baked_light(mut self) -> Self {
        self.bake_light = false;
        self
    }

    pub fn is_empty(&self) -> bool {
        self.idx.is_empty()
    }

    fn push_vert(&mut self, p: Vec3, n: Vec3, c: Color) -> u32 {
        let i = self.pos.len() as u32;
        self.pos.push([p.x, p.y, p.z]);
        self.nor.push([n.x, n.y, n.z]);
        let mut col = lin(c);
        if self.bake_light {
            // 固定方向光（与场景太阳方向一致）+ 环境项，烘焙到顶点色。
            let l = Vec3::new(0.45, 0.78, 0.34).normalize();
            let shade = 0.78 + 0.45 * n.dot(l).max(0.0);
            col[0] = (col[0] * shade).min(1.0);
            col[1] = (col[1] * shade).min(1.0);
            col[2] = (col[2] * shade).min(1.0);
        }
        self.col.push(col);
        i
    }

    /// Append a pre-indexed Blender mesh while preserving its vertex normals.
    pub fn append_indexed(
        &mut self,
        vertices: impl Iterator<Item = (Vec3, Vec3, Color)>,
        indices: impl Iterator<Item = u32>,
    ) {
        let base = self.pos.len() as u32;
        for (point, normal, color) in vertices {
            self.push_vert(point, normal, color);
        }
        self.idx.extend(indices.map(|i| base + i));
    }

    /// 追加一个已构建网格，按 `transform` 变换顶点/法线，并**原样保留**顶点色。
    ///
    /// 用于把大量静态装饰物（树、岩石、楼房）合并成少量区块网格，减少绘制调用。
    /// 这里不能再走 [`Self::push_vert`]，否则烘焙光照会二次乘到已经烘焙过的顶点色上。
    pub fn append_mesh_transformed(&mut self, mesh: &Mesh, transform: Mat4) {
        let Some(positions) = mesh
            .attribute(Mesh::ATTRIBUTE_POSITION)
            .and_then(VertexAttributeValues::as_float3)
        else {
            return;
        };
        let normals = mesh
            .attribute(Mesh::ATTRIBUTE_NORMAL)
            .and_then(VertexAttributeValues::as_float3);
        let colors = match mesh.attribute(Mesh::ATTRIBUTE_COLOR) {
            Some(VertexAttributeValues::Float32x4(colors)) => Some(colors.as_slice()),
            _ => None,
        };
        let base = self.pos.len() as u32;
        for (index, position) in positions.iter().enumerate() {
            let point = transform.transform_point3(Vec3::from(*position));
            let normal = normals
                .and_then(|normals| normals.get(index))
                .map(|normal| {
                    transform
                        .transform_vector3(Vec3::from(*normal))
                        .normalize_or_zero()
                })
                .unwrap_or(Vec3::Y);
            let color = colors
                .and_then(|colors| colors.get(index))
                .copied()
                .unwrap_or([1.0, 1.0, 1.0, 1.0]);
            self.pos.push(point.to_array());
            self.nor.push(normal.to_array());
            self.col.push(color);
        }
        match mesh.indices() {
            Some(indices) => {
                self.idx
                    .extend(indices.iter().map(|index| base + index as u32));
            }
            None => {
                self.idx.extend(base..base + positions.len() as u32);
            }
        }
    }

    /// 四边形；`outward` 用于自动修正绕序，保证法线朝外。
    pub fn quad(&mut self, mut p: [Vec3; 4], outward: Vec3, color: Color) {
        let n = (p[1] - p[0]).cross(p[2] - p[0]).normalize_or_zero();
        if n.dot(outward) < 0.0 {
            p = [p[3], p[2], p[1], p[0]];
        }
        let n = (p[1] - p[0]).cross(p[2] - p[0]).normalize_or_zero();
        let i0 = self.push_vert(p[0], n, color);
        let i1 = self.push_vert(p[1], n, color);
        let i2 = self.push_vert(p[2], n, color);
        let i3 = self.push_vert(p[3], n, color);
        self.idx.extend_from_slice(&[i0, i1, i2, i0, i2, i3]);
    }

    /// 三角形；自动修正绕序。
    pub fn tri(&mut self, mut p: [Vec3; 3], outward: Vec3, color: Color) {
        let n = (p[1] - p[0]).cross(p[2] - p[0]).normalize_or_zero();
        if n.dot(outward) < 0.0 {
            p = [p[0], p[2], p[1]];
        }
        let n = (p[1] - p[0]).cross(p[2] - p[0]).normalize_or_zero();
        let i0 = self.push_vert(p[0], n, color);
        let i1 = self.push_vert(p[1], n, color);
        let i2 = self.push_vert(p[2], n, color);
        self.idx.extend_from_slice(&[i0, i1, i2]);
    }

    /// 三角形；以封闭壳体的形心自动判断朝外方向（对应 three.js 里
    /// `profileHull` 的法线统一校正）。用于任意三角面片拼出的车体。
    pub fn tri_auto(&mut self, p: [Vec3; 3], shell_center: Vec3, color: Color) {
        let face_center = (p[0] + p[1] + p[2]) / 3.0;
        self.tri(p, (face_center - shell_center).normalize_or_zero(), color);
    }

    /// 带逐顶点法线的四边形（光滑球面/穹顶）。
    pub fn quad_smooth(&mut self, p: [Vec3; 4], normals: [Vec3; 4], color: Color) {
        let i0 = self.push_vert(p[0], normals[0].normalize_or_zero(), color);
        let i1 = self.push_vert(p[1], normals[1].normalize_or_zero(), color);
        let i2 = self.push_vert(p[2], normals[2].normalize_or_zero(), color);
        let i3 = self.push_vert(p[3], normals[3].normalize_or_zero(), color);
        self.idx.extend_from_slice(&[i0, i1, i2, i0, i2, i3]);
    }

    /// 带逐顶点法线的四边形；按 `outward` 自动修正绕序。
    ///
    /// 斜边（bevel）的四条边高度不同，绕序容易写反；这里让法线方向决定
    /// 三角形朝向，避免斜面被背面剔除。
    pub fn quad_smooth_outward(
        &mut self,
        mut p: [Vec3; 4],
        mut normals: [Vec3; 4],
        outward: Vec3,
        color: Color,
    ) {
        let face = (p[1] - p[0]).cross(p[2] - p[0]).normalize_or_zero();
        if face.dot(outward) < 0.0 {
            p = [p[3], p[2], p[1], p[0]];
            normals = [normals[3], normals[2], normals[1], normals[0]];
        }
        let i0 = self.push_vert(p[0], normals[0].normalize_or_zero(), color);
        let i1 = self.push_vert(p[1], normals[1].normalize_or_zero(), color);
        let i2 = self.push_vert(p[2], normals[2].normalize_or_zero(), color);
        let i3 = self.push_vert(p[3], normals[3].normalize_or_zero(), color);
        self.idx.extend_from_slice(&[i0, i1, i2, i0, i2, i3]);
    }

    /// 轴对齐长方体。
    pub fn box_(&mut self, center: Vec3, size: Vec3, color: Color) {
        let h = size * 0.5;
        let c = center;
        let x0 = c.x - h.x;
        let x1 = c.x + h.x;
        let y0 = c.y - h.y;
        let y1 = c.y + h.y;
        let z0 = c.z - h.z;
        let z1 = c.z + h.z;
        self.quad(
            [
                Vec3::new(x1, y0, z0),
                Vec3::new(x1, y0, z1),
                Vec3::new(x1, y1, z1),
                Vec3::new(x1, y1, z0),
            ],
            Vec3::X,
            color,
        );
        self.quad(
            [
                Vec3::new(x0, y0, z1),
                Vec3::new(x0, y0, z0),
                Vec3::new(x0, y1, z0),
                Vec3::new(x0, y1, z1),
            ],
            Vec3::NEG_X,
            color,
        );
        self.quad(
            [
                Vec3::new(x0, y1, z0),
                Vec3::new(x0, y1, z1),
                Vec3::new(x1, y1, z1),
                Vec3::new(x1, y1, z0),
            ],
            Vec3::Y,
            color,
        );
        self.quad(
            [
                Vec3::new(x0, y0, z1),
                Vec3::new(x0, y0, z0),
                Vec3::new(x1, y0, z0),
                Vec3::new(x1, y0, z1),
            ],
            Vec3::NEG_Y,
            color,
        );
        self.quad(
            [
                Vec3::new(x0, y0, z1),
                Vec3::new(x1, y0, z1),
                Vec3::new(x1, y1, z1),
                Vec3::new(x0, y1, z1),
            ],
            Vec3::Z,
            color,
        );
        self.quad(
            [
                Vec3::new(x1, y0, z0),
                Vec3::new(x0, y0, z0),
                Vec3::new(x0, y1, z0),
                Vec3::new(x1, y1, z0),
            ],
            Vec3::NEG_Z,
            color,
        );
    }

    /// 任意旋转的长方体（局部坐标先按 `rot` 旋转，再平移到 `center`）。
    pub fn box_rot(&mut self, center: Vec3, size: Vec3, rot: Quat, color: Color) {
        let h = size * 0.5;
        let pts = [
            Vec3::new(-h.x, -h.y, -h.z),
            Vec3::new(h.x, -h.y, -h.z),
            Vec3::new(h.x, -h.y, h.z),
            Vec3::new(-h.x, -h.y, h.z),
            Vec3::new(-h.x, h.y, -h.z),
            Vec3::new(h.x, h.y, -h.z),
            Vec3::new(h.x, h.y, h.z),
            Vec3::new(-h.x, h.y, h.z),
        ];
        let p: Vec<Vec3> = pts.iter().map(|v| center + rot * *v).collect();
        let faces = [
            ([1, 2, 6, 5], Vec3::X),
            ([0, 4, 7, 3], Vec3::NEG_X),
            ([3, 7, 6, 2], Vec3::Y),
            ([0, 1, 5, 4], Vec3::NEG_Y),
            ([2, 3, 7, 6], Vec3::Z),
            ([0, 4, 5, 1], Vec3::NEG_Z),
        ];
        for (idx, n) in faces {
            self.quad([p[idx[0]], p[idx[1]], p[idx[2]], p[idx[3]]], rot * n, color);
        }
    }

    /// 竖直圆柱（Y 轴），`center` 为几何中心。
    pub fn cylinder(&mut self, center: Vec3, radius: f32, height: f32, seg: usize, color: Color) {
        self.cylinder_between(
            center - Vec3::Y * height * 0.5,
            center + Vec3::Y * height * 0.5,
            radius,
            seg,
            color,
        );
    }

    /// 两点之间的圆柱（炮管、树干、天线）。
    pub fn cylinder_between(&mut self, a: Vec3, b: Vec3, radius: f32, seg: usize, color: Color) {
        self.cylinder_between_radii(a, b, radius, radius, seg, color);
    }

    /// 两点之间的圆台（两端半径可不同，例如火炮身管、锥形炮塔）。
    pub fn cylinder_between_radii(
        &mut self,
        a: Vec3,
        b: Vec3,
        ra: f32,
        rb: f32,
        seg: usize,
        color: Color,
    ) {
        let axis = (b - a).normalize_or_zero();
        if axis == Vec3::ZERO {
            return;
        }
        // 与 three.js CylinderGeometry 的周向参数一致：theta=0 落在 +Z。
        let u = (Vec3::Z - axis * axis.z).normalize_or_zero();
        let u = if u == Vec3::ZERO { Vec3::X } else { u };
        let v = axis.cross(u).normalize_or_zero();
        let seg = seg.max(3);
        let mut ring0 = Vec::with_capacity(seg);
        let mut ring1 = Vec::with_capacity(seg);
        for i in 0..seg {
            let ang = i as f32 / seg as f32 * std::f32::consts::TAU;
            let d = u * ang.cos() + v * ang.sin();
            ring0.push(a + d * ra);
            ring1.push(b + d * rb);
        }
        for i in 0..seg {
            let j = (i + 1) % seg;
            let outward = ((ring0[i] + ring1[i]) * 0.5 - (a + b) * 0.5).normalize_or_zero();
            self.quad([ring0[i], ring0[j], ring1[j], ring1[i]], outward, color);
        }
        // 端盖
        for i in 0..seg {
            let j = (i + 1) % seg;
            self.tri([a, ring0[j], ring0[i]], -axis, color);
            self.tri([b, ring1[i], ring1[j]], axis, color);
        }
    }

    /// 以任意朝向放置的圆台：`center` 为几何中心，`rot` 把局部 +Y 轴转到目标轴向。
    pub fn cylinder_axis(
        &mut self,
        center: Vec3,
        radius_top: f32,
        radius_bottom: f32,
        height: f32,
        seg: usize,
        rot: Quat,
        color: Color,
    ) {
        let half = rot * (Vec3::Y * height * 0.5);
        // 局部 +Y 是 top 端
        self.cylinder_between_radii(
            center - half,
            center + half,
            radius_bottom,
            radius_top,
            seg,
            color,
        );
    }

    /// 椭圆截面圆柱（轴向 Y），对应 three.js `CylinderGeometry().scale(sx,1,sz)`。
    pub fn cylinder_scaled(
        &mut self,
        center: Vec3,
        radius_top: f32,
        radius_bottom: f32,
        height: f32,
        seg: usize,
        sx: f32,
        sz: f32,
        color: Color,
    ) {
        let seg = seg.max(3);
        let y0 = center.y - height * 0.5;
        let y1 = center.y + height * 0.5;
        let mut r0 = Vec::with_capacity(seg);
        let mut r1 = Vec::with_capacity(seg);
        for i in 0..seg {
            let ang = i as f32 / seg as f32 * std::f32::consts::TAU;
            // three.js: x = sin(theta)、z = cos(theta)
            let d = Vec3::new(ang.sin() * sx, 0.0, ang.cos() * sz);
            r0.push(Vec3::new(center.x, y0, center.z) + d * radius_bottom);
            r1.push(Vec3::new(center.x, y1, center.z) + d * radius_top);
        }
        for i in 0..seg {
            let j = (i + 1) % seg;
            let outward = Vec3::new(
                (r0[i].x + r1[i].x) * 0.5 - center.x,
                0.0,
                (r0[i].z + r1[i].z) * 0.5 - center.z,
            )
            .normalize_or_zero();
            self.quad([r0[i], r0[j], r1[j], r1[i]], outward, color);
        }
        let c0 = Vec3::new(center.x, y0, center.z);
        let c1 = Vec3::new(center.x, y1, center.z);
        for i in 0..seg {
            let j = (i + 1) % seg;
            self.tri([c0, r0[j], r0[i]], Vec3::NEG_Y, color);
            self.tri([c1, r1[i], r1[j]], Vec3::Y, color);
        }
    }

    /// 绕 Y 轴带起始相位、上下半径可不同的圆柱（用于八角炮塔）。
    pub fn cylinder_phase(
        &mut self,
        center: Vec3,
        radius_top: f32,
        radius_bottom: f32,
        height: f32,
        seg: usize,
        phase: f32,
        color: Color,
    ) {
        let seg = seg.max(3);
        let y0 = center.y - height * 0.5;
        let y1 = center.y + height * 0.5;
        let mut r0 = Vec::with_capacity(seg);
        let mut r1 = Vec::with_capacity(seg);
        for i in 0..seg {
            let ang = phase + i as f32 / seg as f32 * std::f32::consts::TAU;
            let d = Vec3::new(ang.sin(), 0.0, ang.cos());
            r0.push(Vec3::new(center.x, y0, center.z) + d * radius_bottom);
            r1.push(Vec3::new(center.x, y1, center.z) + d * radius_top);
        }
        for i in 0..seg {
            let j = (i + 1) % seg;
            let outward = Vec3::new(
                (r0[i].x + r1[i].x) * 0.5 - center.x,
                0.0,
                (r0[i].z + r1[i].z) * 0.5 - center.z,
            )
            .normalize_or_zero();
            self.quad([r0[i], r0[j], r1[j], r1[i]], outward, color);
        }
        let c0 = Vec3::new(center.x, y0, center.z);
        let c1 = Vec3::new(center.x, y1, center.z);
        for i in 0..seg {
            let j = (i + 1) % seg;
            self.tri([c0, r0[j], r0[i]], Vec3::NEG_Y, color);
            self.tri([c1, r1[i], r1[j]], Vec3::Y, color);
        }
    }

    /// 圆锥（Y 轴），`base` 为底面中心。
    pub fn cone(&mut self, base: Vec3, radius: f32, height: f32, seg: usize, color: Color) {
        let apex = base + Vec3::Y * height;
        let seg = seg.max(3);
        let ring: Vec<Vec3> = (0..seg)
            .map(|i| {
                let ang = i as f32 / seg as f32 * std::f32::consts::TAU;
                base + Vec3::new(ang.cos() * radius, 0.0, ang.sin() * radius)
            })
            .collect();
        for i in 0..seg {
            let j = (i + 1) % seg;
            let outward = (ring[i] + ring[j]) * 0.5 - base + Vec3::Y * height * 0.15;
            self.tri([ring[i], ring[j], apex], outward, color);
            self.tri([base, ring[j], ring[i]], Vec3::NEG_Y, color);
        }
    }

    /// 低多边形球（UV 球），用于岩石/炮塔/无人机。
    pub fn sphere(&mut self, center: Vec3, radius: f32, rings: usize, seg: usize, color: Color) {
        let rings = rings.max(3);
        let seg = seg.max(4);
        let mut pts: Vec<Vec3> = Vec::new();
        for r in 0..=rings {
            let phi = r as f32 / rings as f32 * std::f32::consts::PI;
            for s in 0..seg {
                let theta = s as f32 / seg as f32 * std::f32::consts::TAU;
                let n = Vec3::new(phi.sin() * theta.cos(), phi.cos(), phi.sin() * theta.sin());
                pts.push(center + n * radius);
            }
        }
        for r in 0..rings {
            for s in 0..seg {
                let s1 = (s + 1) % seg;
                let i0 = r * seg + s;
                let i1 = r * seg + s1;
                let i2 = (r + 1) * seg + s1;
                let i3 = (r + 1) * seg + s;
                let outward = (pts[i0] - center) + (pts[i2] - center);
                self.quad([pts[i0], pts[i1], pts[i2], pts[i3]], outward, color);
            }
        }
    }

    /// 椭球（可只取上半球），用于铸造炮塔穹顶、蛋形炮塔。
    /// `radii` 为 (x,y,z) 半径；`hemisphere=true` 时从北极到赤道。
    pub fn ellipsoid(
        &mut self,
        center: Vec3,
        radii: Vec3,
        rings: usize,
        seg: usize,
        hemisphere: bool,
        color: Color,
    ) {
        let rings = rings.max(2);
        let seg = seg.max(4);
        let theta_max = if hemisphere {
            std::f32::consts::FRAC_PI_2
        } else {
            std::f32::consts::PI
        };
        let mut pts = Vec::with_capacity((rings + 1) * seg);
        let mut nors = Vec::with_capacity((rings + 1) * seg);
        for r in 0..=rings {
            let theta = r as f32 / rings as f32 * theta_max;
            let sin_t = theta.sin();
            let cos_t = theta.cos();
            for s in 0..seg {
                let phi = s as f32 / seg as f32 * std::f32::consts::TAU;
                let n = Vec3::new(sin_t * phi.cos(), cos_t, sin_t * phi.sin());
                pts.push(center + n * radii);
                // 椭球法线：n / radii，再归一化
                nors.push(
                    Vec3::new(n.x / radii.x, n.y / radii.y, n.z / radii.z).normalize_or_zero(),
                );
            }
        }
        for r in 0..rings {
            for s in 0..seg {
                let s1 = (s + 1) % seg;
                let i0 = r * seg + s;
                let i1 = r * seg + s1;
                let i2 = (r + 1) * seg + s1;
                let i3 = (r + 1) * seg + s;
                self.quad_smooth(
                    [pts[i0], pts[i1], pts[i2], pts[i3]],
                    [nors[i0], nors[i1], nors[i2], nors[i3]],
                    color,
                );
            }
        }
    }

    /// 整体缩放顶点位置（模型统一放大；法线不受均匀缩放影响）。
    pub fn scale_positions(&mut self, s: f32) {
        for p in &mut self.pos {
            p[0] *= s;
            p[1] *= s;
            p[2] *= s;
        }
    }

    /// 平放圆环（选中圈/据点标记）。
    pub fn ring(&mut self, center: Vec3, inner: f32, outer: f32, seg: usize, color: Color) {
        let seg = seg.max(6);
        for i in 0..seg {
            let a0 = i as f32 / seg as f32 * std::f32::consts::TAU;
            let a1 = (i + 1) as f32 / seg as f32 * std::f32::consts::TAU;
            let p0 = center + Vec3::new(a0.cos() * inner, 0.0, a0.sin() * inner);
            let p1 = center + Vec3::new(a0.cos() * outer, 0.0, a0.sin() * outer);
            let p2 = center + Vec3::new(a1.cos() * outer, 0.0, a1.sin() * outer);
            let p3 = center + Vec3::new(a1.cos() * inner, 0.0, a1.sin() * inner);
            self.quad([p0, p1, p2, p3], Vec3::Y, color);
        }
    }

    /// 楔形车体（沿 +X 收窄的车首装甲）。
    pub fn wedge_x(
        &mut self,
        center: Vec3,
        len: f32,
        width: f32,
        h_front: f32,
        h_back: f32,
        color: Color,
    ) {
        let hx = len * 0.5;
        let hw = width * 0.5;
        let c = center;
        let x0 = c.x - hx;
        let x1 = c.x + hx;
        let y0 = c.y - h_back * 0.5;
        let y1 = c.y + h_back * 0.5;
        let fy0 = c.y - h_front * 0.5;
        let fy1 = c.y + h_front * 0.5;
        let z0 = c.z - hw;
        let z1 = c.z + hw;
        let p = [
            Vec3::new(x0, y0, z0),
            Vec3::new(x1, fy0, z0),
            Vec3::new(x1, fy1, z0),
            Vec3::new(x0, y1, z0),
            Vec3::new(x0, y0, z1),
            Vec3::new(x1, fy0, z1),
            Vec3::new(x1, fy1, z1),
            Vec3::new(x0, y1, z1),
        ];
        self.quad([p[0], p[1], p[2], p[3]], Vec3::NEG_Z, color);
        self.quad([p[4], p[7], p[6], p[5]], Vec3::Z, color);
        self.quad([p[1], p[5], p[6], p[2]], Vec3::X, color);
        self.quad([p[0], p[4], p[7], p[3]], Vec3::NEG_X, color);
        self.quad([p[3], p[7], p[6], p[2]], Vec3::Y, color);
        self.quad([p[0], p[1], p[5], p[4]], Vec3::NEG_Y, color);
    }

    /// 水平六边形面（地形/高亮）。
    pub fn hex_face(&mut self, center: Vec2, y: f32, radius: f32, color: Color) {
        let c = Vec3::new(center.x, y, center.y);
        let mut corners = [Vec3::ZERO; 6];
        for (i, corner) in corners.iter_mut().enumerate() {
            let a = std::f32::consts::FRAC_PI_6 + i as f32 * std::f32::consts::FRAC_PI_3;
            *corner = c + Vec3::new(a.cos() * radius, 0.0, a.sin() * radius);
        }
        for i in 0..6 {
            let j = (i + 1) % 6;
            self.tri([c, corners[j], corners[i]], Vec3::Y, color);
        }
    }

    pub fn build(self) -> Mesh {
        let mut mesh = Mesh::new(
            PrimitiveTopology::TriangleList,
            RenderAssetUsages::default(),
        );
        mesh.insert_attribute(Mesh::ATTRIBUTE_POSITION, self.pos);
        mesh.insert_attribute(Mesh::ATTRIBUTE_NORMAL, self.nor);
        mesh.insert_attribute(Mesh::ATTRIBUTE_COLOR, self.col);
        mesh.insert_indices(Indices::U32(self.idx));
        mesh
    }
}

/// 便捷：给柱体加一圈深色履带/轮胎。
pub fn wheels(mb: &mut MeshBuilder, center: Vec3, axle_x: [f32; 2], z: f32, r: f32, color: Color) {
    for x in axle_x {
        for side in [-1.0, 1.0] {
            mb.cylinder_between(
                Vec3::new(x, center.y, center.z + side * z - 0.12),
                Vec3::new(x, center.y, center.z + side * z + 0.12),
                r,
                8,
                color,
            );
        }
    }
}

/// sRGB 十六进制颜色。
pub fn rgb(hex: u32) -> Color {
    Color::srgb_u8(
        ((hex >> 16) & 0xff) as u8,
        ((hex >> 8) & 0xff) as u8,
        (hex & 0xff) as u8,
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn merged_mesh_preserves_position_and_vertex_color() {
        let mut source = MeshBuilder::new().without_baked_light();
        source.tri(
            [
                Vec3::new(0.0, 0.0, 0.0),
                Vec3::new(1.0, 0.0, 0.0),
                Vec3::new(0.0, 1.0, 0.0),
            ],
            Vec3::Z,
            Color::srgb(1.0, 0.0, 0.0),
        );
        let source = source.build();

        let mut merged = MeshBuilder::new().without_baked_light();
        merged.append_mesh_transformed(&source, Mat4::from_translation(Vec3::new(10.0, 2.0, 0.0)));
        let merged = merged.build();

        let positions = merged
            .attribute(Mesh::ATTRIBUTE_POSITION)
            .and_then(VertexAttributeValues::as_float3)
            .expect("positions");
        assert!(positions
            .iter()
            .all(|position| (position[0] - 10.0..=11.0).contains(&position[0])));
        assert!(positions
            .iter()
            .all(|position| (position[1] - 2.0..=3.0).contains(&position[1])));

        let colors = match merged.attribute(Mesh::ATTRIBUTE_COLOR) {
            Some(VertexAttributeValues::Float32x4(colors)) => colors,
            other => panic!("unexpected color attribute: {other:?}"),
        };
        assert!(colors
            .iter()
            .all(|color| (color[0] - 1.0).abs() < 1e-6 && color[1].abs() < 1e-6));
    }
}
