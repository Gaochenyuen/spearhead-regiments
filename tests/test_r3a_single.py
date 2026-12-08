#!/usr/bin/env python3
"""R3a 单发攻击差分：注入局面 + 多轮攻击序列（result/快照/事件全等）。"""
import copy
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from harness import OldRules, NewGame, diff, canonicalize


def main():
    old = OldRules()
    new = NewGame()
    old.command("new_seeded", {"seed": 42})
    old.command("enter_test_mode")
    s = old.snapshot()
    s["units"] = {}
    s["air_units"] = {}
    for k in ("obstacles", "forests", "buildings", "water", "roads"):
        s["map"][k] = []
    s["map"]["building_types"] = {}
    old.state = s
    for team, kind, pos in [
        ("Player", "Tank", "3,5"), ("Ai", "Tank", "5,5"),
        ("Player", "InfantrySquad", "3,7"), ("Ai", "InfantrySquad", "4,7"),
        ("Player", "Howitzer", "3,9"), ("Ai", "HeavyTank", "6,5"),
    ]:
        r = old.command("test_place_unit", {"team": team, "kind": kind, "pos": pos})
        assert "Err" not in r["result"], r
    s = old.snapshot()
    fails = checks = 0
    try:
        for rnd in range(8):
            rn = new.command("debug_set_state", {"state": copy.deepcopy(s)})
            assert "err" not in rn, rn
            old.state = copy.deepcopy(s)
            for ah, th in (("3,5", "5,5"), ("3,7", "4,7"), ("3,5", "6,5"), ("3,7", "4,7")):
                pre = copy.deepcopy(old.state)
                ro = old.command("attack", {"attacker_h": ah, "target_h": th})
                rn = new.command("eval", {"module": "rules.test_combat", "state": pre,
                                          "ops": [{"name": "attack", "args": [ah, th]}]})
                checks += 1
                if "err" in rn:
                    print("eval err:", rn["err"][:160]); fails += 1; break
                for label, a, b in (
                    ("result", ro["result"], rn["result"]["results"][0]),
                    ("state", old.snapshot(), rn["result"]["state"]),
                    ("events", ro.get("events", []), rn["result"]["events"]),
                ):
                    d = diff(canonicalize(a), canonicalize(b))
                    if d:
                        print(f"FAIL {label} {d[0]}"); fails += 1
                new.command("debug_set_state", {"state": copy.deepcopy(old.snapshot())})
            s = old.snapshot()
    finally:
        new.close()
    print(f"单发攻击差分: {checks} 组, 失败 {fails}")
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
