#!/usr/bin/env python3
"""差分对拍 harness：旧版 Rust rules（oracle）vs 新版 Luau 游戏。

用法：
  python3 tests/harness.py --selftest-old          # 仅验证 oracle 驱动
  python3 tests/harness.py --ops seq.json          # 按操作序列对拍
  python3 tests/harness.py --random 20 [--strict]  # 随机序列对拍

旧版 ABI（rules/src/rules_abi.rs）：
  请求 {"version":1,"op":名,"args":{...},"state":快照或null,"events":[]}
  响应 {"Ok":{"result":...,"state":新快照,"events":[...]}} / {"Err":"..."}
新版：lbo headless JSON 行（command/snapshot）。
"""
import argparse
import ctypes
import json
import os
import random
import subprocess
import sys
from pathlib import Path

NEW_ROOT = Path(__file__).resolve().parent.parent
OLD_ROOT = NEW_ROOT.parent / "spearhead-regiments"
LBO = Path("/home/qiruigao/spearhead-regiments/target/debug/lbo")


def canonicalize(obj):
    """递归排序对象键（列表保序），消除容器顺序差异；
    null 与缺失键视为相同（serde Option vs skip_serializing_if）。"""
    if isinstance(obj, dict):
        return {k: canonicalize(obj[k]) for k in sorted(obj) if obj[k] is not None}
    if isinstance(obj, list):
        return [canonicalize(x) for x in obj]
    return obj


def diff(a, b, path="$"):
    """返回首个分歧 (path, old, new)；无分歧返回 None。
    空容器 {} 与 [] 视为相等（Luau 空表无法区分数组/对象）。"""
    if isinstance(a, (dict, list)) and isinstance(b, (dict, list)) and len(a) == 0 and len(b) == 0:
        return None
    if type(a) is not type(b) and not (isinstance(a, (int, float)) and isinstance(b, (int, float))):
        return (path, a, b)
    if isinstance(a, dict):
        for k in sorted(set(a) | set(b)):
            # serde skip_serializing_if：缺失键与空容器语义相同
            if k not in a:
                if isinstance(b[k], (dict, list)) and len(b[k]) == 0:
                    continue
                return (f"{path}.{k}", "<缺失>", b[k])
            if k not in b:
                if isinstance(a[k], (dict, list)) and len(a[k]) == 0:
                    continue
                return (f"{path}.{k}", a[k], "<缺失>")
            d = diff(a[k], b[k], f"{path}.{k}")
            if d:
                return d
        return None
    if isinstance(a, list):
        if len(a) != len(b):
            return (f"{path}[len]", len(a), len(b))
        for i, (x, y) in enumerate(zip(a, b)):
            d = diff(x, y, f"{path}[{i}]")
            if d:
                return d
        return None
    if a != b:
        return (path, a, b)
    return None


class OldRules:
    """旧版 rules cdylib 驱动（只读 oracle）。"""

    def __init__(self, release=True, ai_library=None):
        if ai_library:
            os.environ["SPEARHEAD_AI_LIBRARY"] = str(ai_library)
        profile = "release" if release else "debug"
        lib_path = OLD_ROOT / "target" / profile / "libspearhead_regiments.so"
        if not lib_path.exists():
            raise FileNotFoundError(f"旧版库不存在: {lib_path}（先在旧仓库构建）")
        os.environ.setdefault("SPEARHEAD_DATA_ROOT", str(OLD_ROOT))
        os.environ.setdefault("SPEARHEAD_UNITS_DIR", str(OLD_ROOT / "units"))
        self.lib = ctypes.CDLL(str(lib_path))
        self.lib.spearhead_rules_init_v1.restype = ctypes.c_int
        rc = self.lib.spearhead_rules_init_v1()
        if rc != 0:
            raise RuntimeError(f"spearhead_rules_init_v1 失败: {rc}")
        self._cb = ctypes.CFUNCTYPE(None, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_size_t)
        self.lib.spearhead_rules_v1.argtypes = (
            ctypes.c_char_p, ctypes.c_size_t, self._cb, ctypes.c_void_p)
        self.state = None

    def command(self, name, args=None):
        req = json.dumps({
            "version": 1, "op": name, "args": args or {},
            "state": self.state, "events": [],
        }, ensure_ascii=False).encode("utf-8")
        box = {}

        @self._cb
        def receive(_ctx, ptr, size):
            box["reply"] = ctypes.string_at(ptr, size)

        self.lib.spearhead_rules_v1(req, len(req), receive, None)
        reply = json.loads(box["reply"])
        if "Err" in reply:
            return {"err": reply["Err"]}
        ok = reply["Ok"]
        # 查询操作会消费 state（响应为 null）；客户端保留自己的副本。
        if ok["state"] is not None:
            self.state = ok["state"]
        result = ok["result"]
        if name in CREATE_OPS:
            # create：新状态在 result（GameState 透明快照，或 Result 包装）
            if isinstance(result, dict) and set(result) <= {"Ok", "Err"}:
                if "Err" in result:
                    return {"err": result["Err"]}
                result = result["Ok"]
            self.state = result
        return {"result": result, "events": ok.get("events", [])}

    def snapshot(self):
        return self.state


class NewGame:
    """新版 lbo headless 子进程驱动。"""

    def __init__(self):
        self.proc = subprocess.Popen(
            [str(LBO), "headless", "--game", str(NEW_ROOT / "game"), "--data", str(NEW_ROOT)],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True, cwd=NEW_ROOT)
        self._id = 0

    def _send(self, obj):
        self._id += 1
        obj["id"] = self._id
        self.proc.stdin.write(json.dumps(obj, ensure_ascii=False) + "\n")
        self.proc.stdin.flush()
        line = self.proc.stdout.readline()
        if not line:
            err = self.proc.stderr.read()
            raise RuntimeError(f"lbo 无响应: {err}")
        return json.loads(line)

    def command(self, name, args=None):
        reply = self._send({"op": "command", "name": name, "args": args or {}})
        if not reply.get("ok"):
            return {"err": reply.get("err", "?")}
        return {"result": reply["result"]}

    def snapshot(self):
        reply = self._send({"op": "snapshot"})
        if not reply.get("ok"):
            raise RuntimeError(reply.get("err"))
        return reply["result"]

    def close(self):
        try:
            self.proc.stdin.close()
            self.proc.wait(timeout=5)
        except Exception:
            self.proc.kill()


CREATE_OPS = {"new", "new_deploy", "new_deploy_level", "new_seeded", "new_seeded_level",
              "new_sustain_multiplayer", "new_custom_deploy", "new_custom_deploy_with_difficulty",
              "load_from_file"}


def run_sequence(ops, strict=False, verbose=True):
    """ops: [{name, args}]。create 操作重置双方状态。返回分歧数。"""
    old = OldRules()
    new = NewGame()
    divergences = 0
    try:
        for i, step in enumerate(ops):
            name, args = step["name"], step.get("args", {})
            ro = old.command(name, args)
            rn = new.command(name, args)
            if "err" in rn and not strict:
                if verbose:
                    print(f"[{i}] {name}: 新版未移植（{rn['err'][:60]}），跳过")
                continue
            if "err" in ro or "err" in rn:
                # 双方都应报错（或都成功）；错误文本可能不同，只比较是否报错
                if ("err" in ro) != ("err" in rn):
                    print(f"[{i}] {name}: 错误行为分歧 old={ro} new={rn}")
                    divergences += 1
                continue
            if name in CREATE_OPS:
                # create 的 result 即新状态
                so, sn = ro["result"], rn["result"]
            else:
                so, sn = old.snapshot(), new.snapshot()
            d = diff(canonicalize(so), canonicalize(sn))
            if d:
                print(f"[{i}] {name}: 快照分歧 {d[0]}\n  old={json.dumps(d[1], ensure_ascii=False)[:200]}\n  new={json.dumps(d[2], ensure_ascii=False)[:200]}")
                divergences += 1
                if strict:
                    break
            elif verbose:
                print(f"[{i}] {name}: 一致")
    finally:
        new.close()
    return divergences


def selftest_old():
    old = OldRules()
    r = old.command("new_seeded", {"seed": 42})
    assert "err" not in r, r
    s = old.snapshot()
    assert s["seed"] == 42 and s["turn"] == 0, s.keys()
    print("new_seeded(42) OK; 字段数:", len(s))
    r = old.command("new_deploy", {"seed": 7})
    assert "err" not in r, r
    s = old.snapshot()
    assert s["deploying"] is True
    print("new_deploy(7) OK; deploying =", s["deploying"])
    # 查询操作
    r = old.command("game_over")
    assert "err" not in r and r["result"] is False, r
    print("game_over OK")
    r = old.command("vision", {"team": "Player"})
    assert "err" not in r and "terrain" in r["result"], r
    print("vision OK; terrain 格数:", len(r["result"]["terrain"]))
    print("SELFTEST-OLD PASSED")


def random_ops(n, seed=1):
    rng = random.Random(seed)
    ops = [{"name": "new_deploy", "args": {"seed": rng.randrange(1, 10**6)}}]
    kinds = ["InfantrySquad", "Tank", "Scout", "Howitzer", "Supply"]
    for _ in range(n):
        ops.append({"name": rng.choice(["begin_turn", "game_over", "vision"]),
                    "args": {"team": rng.choice(["Player", "Ai"])} if rng.random() < 0.5 else {}})
    return ops


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--selftest-old", action="store_true")
    ap.add_argument("--ops", help="操作序列 JSON 文件")
    ap.add_argument("--random", type=int, default=0)
    ap.add_argument("--strict", action="store_true")
    args = ap.parse_args()
    if args.selftest_old:
        selftest_old()
        return 0
    if args.ops:
        ops = json.loads(Path(args.ops).read_text())
    elif args.random:
        ops = random_ops(args.random)
    else:
        ap.print_help()
        return 2
    n = run_sequence(ops, strict=args.strict)
    print("分歧数:", n)
    return 1 if n else 0


if __name__ == "__main__":
    sys.exit(main())