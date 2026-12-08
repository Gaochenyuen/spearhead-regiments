//! Luau VM 装配：模块加载器、宿主 API、命令分发。
//!
//! 游戏脚本唯一权威持有游戏状态；宿主只做三件事：
//! 1. 把输入/命令送进脚本；2. 把脚本产出的视图送进引擎；3. 提供算子绑定。

use mlua::{Lua, LuaSerdeExt, Result as LuaResult, Table, Value};
use std::path::{Path, PathBuf};

pub struct GameVm {
    pub lua: Lua,
    pub game_dir: PathBuf,
    /// main.luau 返回的游戏表（command/snapshot/get_view/...）。
    pub game: Table,
}

impl GameVm {
    pub fn new(game_dir: &Path) -> LuaResult<Self> {
        let lua = Lua::new();
        lua.sandbox(true)?;
        install_require(&lua, game_dir)?;
        install_host_api(&lua)?;
        crate::bind::register_ops(&lua)?;
        let game = load_main(&lua, game_dir)?;
        Ok(Self { lua, game_dir: game_dir.to_path_buf(), game })
    }



    /// 调用游戏命令（与旧版 rule_methods 操作同名）。返回 JSON。
    pub fn command(&self, op: &str, args: &serde_json::Value) -> serde_json::Value {
        let result: LuaResult<Value> = (|| {
            let command: mlua::Function = self.game.get("command")?;
            let args_v = sanitize(self.lua.to_value(args)?)?;
            command.call((op, args_v))
        })();
        match result {
            Ok(v) => match self.lua.from_value::<serde_json::Value>(v) {
                Ok(j) => j,
                Err(e) => serde_json::json!({"err": format!("结果转换失败: {e}")}),
            },
            Err(e) => serde_json::json!({"err": format!("{e}")}),
        }
    }

    /// 取当前状态快照（GameSnapshot 同构 JSON）。
    pub fn snapshot(&self) -> serde_json::Value {
        let result: LuaResult<Value> = (|| {
            let f: mlua::Function = self.game.get("snapshot")?;
            f.call(())
        })();
        match result {
            Ok(v) => self.lua.from_value::<serde_json::Value>(v).unwrap_or_else(|e| {
                serde_json::json!({"err": format!("快照转换失败: {e}")})
            }),
            Err(e) => serde_json::json!({"err": format!("{e}")}),
        }
    }
}

fn load_main(lua: &Lua, game_dir: &Path) -> LuaResult<Table> {
    let main = game_dir.join("main.luau");
    let src = std::fs::read_to_string(&main)
        .map_err(|e| mlua::Error::external(format!("读取 {} 失败: {e}", main.display())))?;
    lua.load(&src).set_name("game/main.luau").call(())
}

/// 把 mlua 的 null（LightUserData 空指针）递归替换为 nil：
/// JSON null 在 Luau 侧应表现为键缺失，与 serde Option 语义一致。
fn sanitize(value: Value) -> LuaResult<Value> {
    if let Value::Table(t) = &value {
        let pairs: Vec<(Value, Value)> = t.clone().pairs::<Value, Value>().collect::<LuaResult<_>>()?;
        for (k, v) in pairs {
            if v.is_null() {
                t.set(k, Value::Nil)?;
            } else if matches!(v, Value::Table(_)) {
                let cleaned = sanitize(v)?;
                t.set(k, cleaned)?;
            }
        }
    }
    Ok(value)
}

/// Luau 没有内建 require；实现点分模块名 → game/<path>.luau 的加载器。
fn install_require(lua: &Lua, game_dir: &Path) -> LuaResult<()> {
    let dir = game_dir.to_path_buf();
    let cache = lua.create_table()?;
    let require = lua.create_function(move |lua, name: String| {
        if let Some(cached) = cache.get::<Option<Value>>(name.as_str())? {
            return Ok(cached);
        }
        let rel = name.replace('.', "/");
        let candidates = [
            dir.join(format!("{rel}.luau")),
            dir.join(format!("{rel}/init.luau")),
        ];
        let path = candidates.iter().find(|p| p.exists()).ok_or_else(|| {
            mlua::Error::external(format!("模块 {name} 未找到（{}）", dir.display()))
        })?;
        let src = std::fs::read_to_string(path)
            .map_err(|e| mlua::Error::external(format!("读取 {path:?} 失败: {e}")))?;
        let chunk = lua.load(&src).set_name(format!("@{name}"));
        let result = chunk.call::<Value>(())?;
        let result = if matches!(result, Value::Nil) { Value::Boolean(true) } else { result };
        cache.set(name.as_str(), result.clone())?;
        Ok(result)
    })?;
    lua.globals().set("require", require)?;
    Ok(())
}

/// 宿主基础 API：日志、数据目录、JSON 编解码、文件读取（内容加载用）。
fn install_host_api(lua: &Lua) -> LuaResult<()> {
    let host = lua.create_table()?;

    let log = lua.create_function(|_, msg: String| {
        eprintln!("[game] {msg}");
        Ok(())
    })?;
    host.set("log", log)?;

    // 数据根目录（units/ maps/ assets/ 的父目录），由环境变量或可执行文件位置决定。
    let root = std::env::var("LBO_DATA_ROOT").unwrap_or_else(|_| ".".into());
    host.set("data_root", root.clone())?;

    let root2 = root.clone();
    let read_file = lua.create_function(move |_, path: String| {
        let p = if Path::new(&path).is_absolute() {
            PathBuf::from(&path)
        } else {
            PathBuf::from(&root2).join(&path)
        };
        std::fs::read_to_string(&p).map_err(|e| mlua::Error::external(format!("读取 {p:?}: {e}")))
    })?;
    host.set("read_file", read_file)?;

    let list_dir = lua.create_function(move |lua, path: String| {
        let p = if Path::new(&path).is_absolute() {
            PathBuf::from(&path)
        } else {
            PathBuf::from(&root).join(&path)
        };
        let mut out = Vec::new();
        let rd = std::fs::read_dir(&p).map_err(|e| mlua::Error::external(format!("列目录 {p:?}: {e}")))?;
        for entry in rd.flatten() {
            out.push(entry.file_name().to_string_lossy().to_string());
        }
        out.sort();
        lua.to_value(&out)
    })?;
    host.set("list_dir", list_dir)?;

    let json_decode = lua.create_function(|lua, text: String| {
        let v: serde_json::Value = serde_json::from_str(&text)
            .map_err(|e| mlua::Error::external(format!("JSON 解析: {e}")))?;
        sanitize(lua.to_value(&v)?)
    })?;
    host.set("json_decode", json_decode)?;

    let json_encode = lua.create_function(|lua, v: Value| {
        let j: serde_json::Value = lua.from_value(v)?;
        serde_json::to_string(&j).map_err(|e| mlua::Error::external(e.to_string()))
    })?;
    host.set("json_encode", json_encode)?;

    lua.globals().set("host", host)?;
    Ok(())
}