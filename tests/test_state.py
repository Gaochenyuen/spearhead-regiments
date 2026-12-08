#!/usr/bin/env python3
"""状态构造差分：new_custom_deploy（非战役图）快照逐字段对拍。"""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from harness import OldRules, NewGame, diff, canonicalize

CUSTOM = {
    "name": "差分测试图", "cols": 12, "rows": 8,
    "obstacles": [[5, 3], [6, 4]], "forests": [[2, 2], [3, 5], [2, 2]],
    "buildings": [[8, 2], [9, 3]], "building_types": {"7,2": "hospital"},
    "water": [[4, 6], [5, 6]], "roads": [[1, 1], [2, 1], [3, 1], [2, 2]],
    "elevations": [[7, 5, 2], [8, 5, 3], [9, 5, 9], [3, 3, -1]],
    "player_cols": [0, 1], "ai_cols": [10, 11],
    "player_points": 80, "ai_points": 120, "campaign": False,
}


def main():
    old = OldRules()
    new = NewGame()
    fails = 0
    try:
        for seed in (987654321, 42, 7, 1, 2**63 - 1):
            ro = old.command("new_custom_deploy", {"seed": seed, "custom": CUSTOM})
            rn = new.command("new_custom_deploy", {"seed": seed, "custom": CUSTOM})
            assert "err" not in ro, ro
            if "err" in rn:
                print(f"seed={seed}: 新版错误 {rn['err'][:200]}")
                fails += 1
                continue
            d = diff(canonicalize(ro["result"]), canonicalize(rn["result"]))
            if d:
                print(f"seed={seed}: FAIL {d[0]}")
                fails += 1
            else:
                print(f"seed={seed}: PASS")
    finally:
        new.close()
    print("失败:", fails)
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())