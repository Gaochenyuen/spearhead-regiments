#!/usr/bin/env python3
"""LBO 启动器：构建宿主并运行游戏。

用法：
  python3 run.py                 # 构建 + 窗口运行（默认 new_seeded）
  python3 run.py --build         # 只构建
  python3 run.py --headless      # 无头 JSON 行协议（差分测试/模拟）
  python3 run.py --ai legacy     # 选用 legacy AI（默认 v2）
  python3 run.py --start new_deploy --seed 7
"""
import json
import os
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent


def build(release: bool):
    cmd = ["cargo", "build", "-p", "lbo-host"]
    if release:
        cmd.append("--release")
    subprocess.run(cmd, cwd=ROOT, check=True)
    meta = json.loads(
        subprocess.run(
            ["cargo", "metadata", "--format-version=1", "--no-deps"],
            cwd=ROOT, capture_output=True, text=True, check=True,
        ).stdout
    )
    profile = "release" if release else "debug"
    # 共享 target 目录见 .cargo/config.toml；独立发布时改回本地 target。
    return Path(meta["target_directory"]) / profile / ("lbo.exe" if os.name == "nt" else "lbo")


def main():
    args = sys.argv[1:]
    release = "--release" in args
    binary = build(release)
    if "--build" in args:
        print(binary)
        return
    env = dict(os.environ)
    env.setdefault("LBO_DATA_ROOT", str(ROOT))
    if "--ai" in args:
        env["LBO_AI"] = args[args.index("--ai") + 1]
    if "--start" in args:
        env["LBO_START_OP"] = args[args.index("--start") + 1]
    if "--seed" in args:
        env["LBO_START_SEED"] = args[args.index("--seed") + 1]
    mode = "headless" if "--headless" in args else "run"
    cmd = [str(binary), mode, "--game", str(ROOT / "game"), "--data", str(ROOT)]
    if mode == "headless":
        sys.exit(subprocess.run(cmd, env=env).returncode)
    sys.exit(subprocess.run(cmd, env=env).returncode)


if __name__ == "__main__":
    main()