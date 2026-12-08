#!/usr/bin/env python3
"""R3a 范围/齐射差分：炮击（含友军波及/M864）、齐射（AD/护甲/压制/重复命令）。"""
import copy
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from harness import OldRules, NewGame, diff, canonicalize


def build(old, placements):
    old.command("new_seeded", {"seed": 42})
    old.command("enter_test_mode")
    s = old.snapshot()
    s["units"] = {}
    s["air_units"] = {}
    for k in ("obstacles", "forests", "buildings", "water", "roads"):
        s["map"][k] = []
    s["map"]["building_types"] = {}
    old.state = s
    for team, kind, pos in placements:
        r = old.command("test_place_unit", {"team": team, "kind": kind, "pos": pos})
        assert "Err" not in r["result"], (team, kind, pos, r)
    return old.snapshot()


def step(old, new, s, name, args, single=False):
    pre = copy.deepcopy(old.state)
    ro = old.command(name, args)
    if name in ("toggle_missile_mode", "toggle_aa_mode", "deploy"):
        rop = {"name": name, "args": [args.get("h")], "single": False}
    else:
        rop = {"name": name, "args": args if single else [args.get("attacker_h"), args.get("target_h")], "single": single}
    if name == "simultaneous_attack":
        rop = {"name": name, "args": args["orders"], "single": True}
    if name == "validate_simul_order":
        rop = {"name": name, "args": args["order"], "single": True}
    rn = new.command("eval", {"module": "rules.test_combat", "state": pre, "ops": [rop]})
    return ro, rn


def compare(ro, rn, label):
    fails = 0
    if "err" in rn:
        print(f"eval err {label}: {rn['err'][:160]}")
        return 1
    a = ro["result"]
    b = rn["result"]["results"][0]
    d = diff(canonicalize(a), canonicalize(b))
    if d:
        print(f"FAIL {label} result {d[0]}: {str(d[1])[:90]} | {str(d[2])[:90]}")
        fails += 1
    d = diff(canonicalize(old_g.snapshot()), canonicalize(rn["result"]["state"]))
    if d:
        print(f"FAIL {label} state {d[0]}: {str(d[1])[:90]} | {str(d[2])[:90]}")
        fails += 1
    d = diff(canonicalize(ro.get("events", [])), canonicalize(rn["result"]["events"]))
    if d:
        print(f"FAIL {label} events {d[0]}")
        fails += 1
    return fails


old_g = None


def main():
    global old_g
    old = OldRules()
    new = NewGame()
    old_g = old
    fails = checks = 0
    try:
        # ① 炮击：中心敌军 + 邻格友军波及 + 空中不被波及
        s = build(old, [
            ("Player", "Howitzer", "3,9"), ("Ai", "InfantrySquad", "5,5"),
            ("Ai", "Tank", "6,5"), ("Player", "Scout", "5,6"),
            ("Ai", "AttackHeli", "4,5"),
        ])
        for rnd in range(6):
            new.command("debug_set_state", {"state": copy.deepcopy(s)})
            old.state = copy.deepcopy(s)
            for ah, th in (("3,9", "5,5"), ("3,9", "6,6")):
                ro, rn = step(old, new, s, "attack", {"attacker_h": ah, "target_h": th})
                checks += 1
                fails += compare(ro, rn, f"area{rnd}/{ah}->{th}")
                new.command("debug_set_state", {"state": copy.deepcopy(old.snapshot())})
            s = old.snapshot()
        # ② M864 子母弹
        s = build(old, [("Player", "Howitzer", "3,9"), ("Ai", "HeavyTank", "5,5"), ("Ai", "InfantrySquad", "5,6")])
        new.command("debug_set_state", {"state": copy.deepcopy(s)})
        old.state = copy.deepcopy(s)
        ro, rn = step(old, new, s, "toggle_missile_mode", {"h": "3,9"})
        checks += 1
        fails += compare(ro, rn, "m864-toggle")
        new.command("debug_set_state", {"state": copy.deepcopy(old.snapshot())})
        for rnd in range(3):
            ro, rn = step(old, new, s, "attack", {"attacker_h": "3,9", "target_h": "5,5"})
            checks += 1
            fails += compare(ro, rn, f"m864-{rnd}")
            new.command("debug_set_state", {"state": copy.deepcopy(old.snapshot())})
        # ③ 齐射：双直射集火 AD 坦克 + 炮击混合 + 压制
        s = build(old, [
            ("Player", "Tank", "3,5"), ("Player", "Ifv", "3,6"), ("Player", "Howitzer", "3,9"),
            ("Ai", "HeavyTank", "5,5"), ("Ai", "InfantrySquad", "6,5"), ("Ai", "Scout", "5,6"),
        ])
        orders = [
            {"attacker": "3,5", "target": "5,5", "air_first": False, "aa_mode": False, "missile_mode": False},
            {"attacker": "3,6", "target": "5,5", "air_first": False, "aa_mode": False, "missile_mode": False},
            {"attacker": "3,9", "target": "6,5", "air_first": False, "aa_mode": False, "missile_mode": False},
        ]
        for rnd in range(6):
            new.command("debug_set_state", {"state": copy.deepcopy(s)})
            old.state = copy.deepcopy(s)
            ro, rn = step(old, new, s, "simultaneous_attack", {"orders": orders})
            checks += 1
            fails += compare(ro, rn, f"simul{rnd}")
            new.command("debug_set_state", {"state": copy.deepcopy(old.snapshot())})
            s = old.snapshot()
        # ④ 错误路径：重复命令/空命令/自攻/validate
        new.command("debug_set_state", {"state": copy.deepcopy(s)})
        old.state = copy.deepcopy(s)
        for label, name, args in (
            ("dup", "simultaneous_attack", {"orders": [orders[0], orders[0]]}),
            ("empty", "simultaneous_attack", {"orders": []}),
            ("self", "validate_simul_order", {"order": orders[0] | {"target": orders[0]["attacker"]}}),
            ("ok", "validate_simul_order", {"order": orders[0]}),
        ):
            ro, rn = step(old, new, s, name, args)
            checks += 1
            if ("err" in ro) != ("err" in rn.get("result", {}).get("results", [{}])[0] if "result" in rn else {}):
                pass
            a = ro["result"]
            b = rn["result"]["results"][0] if "result" in rn else {"Err": rn.get("err")}
            d = diff(canonicalize(a), canonicalize(b))
            if d:
                print(f"FAIL {label}: {str(d[1])[:80]} | {str(d[2])[:80]}")
                fails += 1
    finally:
        new.close()
    print(f"范围/齐射差分: {checks} 组, 失败 {fails}")
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
