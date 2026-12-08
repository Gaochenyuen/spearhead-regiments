
    let body = rgb(0x6b6f72);
    let dark = rgb(0x3c4145);
    let glass = rgb(0x2a4a60);
    let mut mb = MeshBuilder::new();
    // 机身：沿 +X 的圆台，前端略细。
    mb.cylinder_axis(
        Vec3::new(0.0, 0.0, 0.0),
        1.3,
        1.55,
        14.0,
        12,
        Quat::from_rotation_z(-std::f32::consts::FRAC_PI_2),
        body,
    );
    let seg = 12;
    let ring = |x: f32, radius: f32| -> Vec<Vec3> {
        (0..seg)
            .map(|i| {
                let a = i as f32 / seg as f32 * std::f32::consts::TAU;
                Vec3::new(x, a.cos() * radius, a.sin() * radius)
            })
            .collect()
    };
    // 机鼻（指向 +X）与尾锥（指向 -X）。
    let nose_tip = Vec3::new(11.0, 0.0, 0.0);
    for (i, p) in ring(7.0, 1.3).iter().enumerate() {
        let q = ring(7.0, 1.3)[(i + 1) % seg];
        mb.tri([*p, q, nose_tip], Vec3::X, dark);
    }
    let tail_tip = Vec3::new(-9.0, 0.0, 0.0);
    for (i, p) in ring(-7.0, 1.55).iter().enumerate() {
        let q = ring(-7.0, 1.55)[(i + 1) % seg];
        mb.tri([*p, q, tail_tip], Vec3::NEG_X, dark);
    }
    // 左右镜像的一片薄翼：上下面各一个三角形（厚度 0.25）。
    let mut wing = |a: Vec3, b: Vec3, c: Vec3| {
        let mirror = |p: Vec3| Vec3::new(p.x, p.y, -p.z);
        let lift = |p: Vec3, dy: f32| Vec3::new(p.x, p.y + dy, p.z);
        let (top, bottom) = (0.12, -0.12);
        mb.tri([lift(a, top), lift(b, top), lift(c, top)], Vec3::Y, body);
        mb.tri(
            [lift(b, bottom), lift(a, bottom), lift(c, bottom)],
            Vec3::NEG_Y,
            dark,
        );
        mb.tri(
            [
                lift(mirror(b), top),
                lift(mirror(a), top),
                lift(mirror(c), top),
            ],
            Vec3::Y,
            body,
        );
        mb.tri(
            [
                lift(mirror(a), bottom),
                lift(mirror(b), bottom),
                lift(mirror(c), bottom),
            ],
            Vec3::NEG_Y,
            dark,
        );
    };
    // 三角翼（后掠）与平尾。
    wing(
        Vec3::new(3.4, 0.0, 1.2),
        Vec3::new(-4.2, 0.0, 1.2),
        Vec3::new(-3.6, 0.0, 8.4),
    );
    wing(
        Vec3::new(-5.2, 0.3, 1.2),
        Vec3::new(-8.2, 0.3, 1.2),
        Vec3::new(-8.0, 0.3, 4.0),
    );
    // 垂尾（两侧面）。
    for (z, out) in [(0.16, Vec3::Z), (-0.16, Vec3::NEG_Z)] {
        mb.quad(
            [
                Vec3::new(-3.6, 1.2, z),
                Vec3::new(-7.6, 1.2, z),
                Vec3::new(-8.4, 5.0, z),
                Vec3::new(-6.4, 5.0, z),
            ],
            out,
            dark,
        );
    }
    // 座舱。
    mb.ellipsoid(
        Vec3::new(3.6, 1.2, 0.0),
        Vec3::new(2.4, 0.8, 1.0),
        5,
        10,
        false,
        glass,
    );
    mb.build()
