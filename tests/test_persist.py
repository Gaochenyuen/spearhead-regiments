#!/usr/bin/env python3
"""存档兼容：新存→旧读、旧存→新读，快照全等（含 RNG 状态续抽）。"""
import copy
import json
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from harness import OldRules, NewGame, diff, canonicalize

ROOT = Path(__file__).resolve().parent.parent


def main():
    old = OldRules()
    new = NewGame()
    fails = 0
    try:
        for seed in (42, 7):
            old.command("new_seeded", {"seed": seed})
            new.command("new_seeded", {"seed": seed})
            # 走几步产生非空日志/事件
            for _ in range(3):
                old.command("begin_turn", {"team": "Player"})
                new.command("begin_turn", {"team": "Player"})
            with tempfile.TemporaryDirectory() as td:
                p = Path(td) / "save.json"
                r = new.command("save_to_file", {"path": str(p)})
                assert "err" not in r, r
                ro = old.command("load_from_file", {"path": str(p)})
                assert "err" not in ro, ro
                d = diff(canonicalize(old.snapshot()), canonicalize(new.snapshot()))
                if d:
                    print(f"新存旧读 seed={seed} FAIL {d[0]}"); fails += 1
                # 旧存新读
                p2 = Path(td) / "old.json"
                p2.write_text(json.dumps(old.snapshot(), ensure_ascii=False))
                rn = new.command("load_from_file", {"path": str(p2)})
                assert "err" not in rn, rn
                d = diff(canonicalize(old.snapshot()), canonicalize(new.snapshot()))
                if d:
                    print(f"旧存新读 seed={seed} FAIL {d[0]}"); fails += 1
                # 续抽 RNG 一致：读档后各走一回合
                old.command("begin_turn", {"team": "Ai"})
                new.command("begin_turn", {"team": "Ai"})
                d = diff(canonicalize(old.snapshot()), canonicalize(new.snapshot()))
                if d:
                    print(f"读档续玩 seed={seed} FAIL {d[0]}"); fails += 1
    finally:
        new.close()
    print("存档兼容失败:", fails)
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
