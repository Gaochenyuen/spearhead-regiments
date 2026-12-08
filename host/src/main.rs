//! lbo-host：Luau 游戏宿主。
//!
//! 模式：
//! - `lbo headless [--game DIR]`：stdin/stdout JSON 行协议，驱动游戏命令与快照
//!   （差分测试与无头模拟用）。
//! - `lbo run [--game DIR]`：窗口模式（Bevy 引擎 + Luau 帧桥接）。

mod bind;
mod lua;
mod window;

use std::io::{BufRead, Write};
use std::path::PathBuf;

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let mode = args.first().map(|s| s.as_str()).unwrap_or("run");
    let game_dir = arg_value(&args, "--game").unwrap_or_else(|| "game".into());
    if let Some(root) = arg_value(&args, "--data") {
        std::env::set_var("LBO_DATA_ROOT", root);
    } else if std::env::var("LBO_DATA_ROOT").is_err() {
        // 缺省：可执行文件所在仓库根（target/… 上溯）或当前目录。
        std::env::set_var("LBO_DATA_ROOT", ".");
    }
    match mode {
        "headless" => headless(&PathBuf::from(game_dir)),
        "run" => {
            let assets = arg_value(&args, "--assets").unwrap_or_else(|| "assets".into());
            window::run(&PathBuf::from(game_dir), &PathBuf::from(assets));
        }
        other => {
            eprintln!("未知模式 {other}；用法: lbo headless|run [--game DIR] [--data ROOT]");
            std::process::exit(2);
        }
    }
}

fn arg_value(args: &[String], key: &str) -> Option<String> {
    args.iter().position(|a| a == key).and_then(|i| args.get(i + 1)).cloned()
}

/// JSON 行协议：
/// 请求  {"id":1,"op":"command","name":"deploy_unit","args":{...}}
///       {"id":2,"op":"snapshot"}
/// 响应  {"id":1,"ok":true,"result":...} / {"id":1,"ok":false,"err":"..."}
fn headless(game_dir: &PathBuf) {
    let vm = match lua::GameVm::new(game_dir) {
        Ok(vm) => vm,
        Err(e) => {
            eprintln!("加载游戏失败: {e}");
            std::process::exit(1);
        }
    };
    let stdin = std::io::stdin();
    let stdout = std::io::stdout();
    let mut out = stdout.lock();
    for line in stdin.lock().lines() {
        let line = match line {
            Ok(l) => l,
            Err(_) => break,
        };
        if line.trim().is_empty() {
            continue;
        }
        let req: serde_json::Value = match serde_json::from_str(&line) {
            Ok(v) => v,
            Err(e) => {
                let _ = writeln!(out, "{{\"ok\":false,\"err\":\"JSON 解析: {e}\"}}");
                continue;
            }
        };
        let id = req.get("id").cloned().unwrap_or(serde_json::Value::Null);
        let op = req.get("op").and_then(|v| v.as_str()).unwrap_or("");
        let reply = match op {
            "command" => {
                let name = req.get("name").and_then(|v| v.as_str()).unwrap_or("");
                let args = req.get("args").cloned().unwrap_or(serde_json::json!({}));
                let result = vm.command(name, &args);
                if let Some(err) = result.get("err").and_then(|v| v.as_str()) {
                    serde_json::json!({"id": id, "ok": false, "err": err})
                } else {
                    serde_json::json!({"id": id, "ok": true, "result": result})
                }
            }
            "snapshot" => {
                let snap = vm.snapshot();
                serde_json::json!({"id": id, "ok": true, "result": snap})
            }
            "ping" => serde_json::json!({"id": id, "ok": true, "result": "pong"}),
            other => serde_json::json!({"id": id, "ok": false, "err": format!("未知 op {other}")}),
        };
        let _ = writeln!(out, "{reply}");
        let _ = out.flush();
    }
}