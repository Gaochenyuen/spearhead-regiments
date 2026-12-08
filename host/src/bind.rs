//! hexfield-ops → Luau 绑定。
//!
//! 约定：算子输入输出全部经 mlua serde 转换（Luau table ↔ Rust struct）。
//! 批量算子一次调用处理整批数据，摊薄边界开销。

use hexfield_ops::hex::Hex;
use mlua::{Lua, LuaSerdeExt, Result as LuaResult, Table};

pub fn register_ops(lua: &Lua) -> LuaResult<()> {
    let ops = lua.create_table()?;
    register_hex(lua, &ops)?;
    // grid/path/los/vision/rng/batch/search 绑定在算子库 API 定型后补齐。
    lua.globals().set("ops", ops)?;
    Ok(())
}

fn register_hex(lua: &Lua, ops: &Table) -> LuaResult<()> {
    let hex = lua.create_table()?;

    let distance = lua.create_function(|_, (q1, r1, q2, r2): (i32, i32, i32, i32)| {
        Ok(Hex::new(q1, r1).distance(Hex::new(q2, r2)))
    })?;
    hex.set("distance", distance)?;

    let neighbors = lua.create_function(|lua, (q, r): (i32, i32)| {
        let ns = Hex::new(q, r).neighbors();
        let out: Vec<(i32, i32)> = ns.iter().map(|h| (h.q, h.r)).collect();
        lua.to_value(&out)
    })?;
    hex.set("neighbors", neighbors)?;

    let to_offset = lua.create_function(|_, (q, r): (i32, i32)| {
        Ok(hexfield_ops::hex::offset_from_axial(Hex::new(q, r)))
    })?;
    hex.set("to_offset", to_offset)?;

    let from_offset = lua.create_function(|_, (col, row): (i32, i32)| {
        let h = hexfield_ops::hex::axial_from_offset(col, row);
        Ok((h.q, h.r))
    })?;
    hex.set("from_offset", from_offset)?;

    let label = lua.create_function(|_, (q, r): (i32, i32)| {
        Ok(hexfield_ops::hex::hex_label(Hex::new(q, r)))
    })?;
    hex.set("label", label)?;

    let parse_label = lua.create_function(|lua, text: String| {
        let opt = hexfield_ops::hex::parse_label(&text).map(|h| (h.q, h.r));
        lua.to_value(&opt)
    })?;
    hex.set("parse_label", parse_label)?;

    ops.set("hex", hex)?;
    Ok(())
}