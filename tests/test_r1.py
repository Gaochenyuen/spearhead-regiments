#!/usr/bin/env python3
"""R1 差分对拍：场景构造 + 视野/LOS/幽灵/迷雾开火标记。

① create 操作多种子快照全等（new_seeded / new_seeded_level / new_deploy /
   new_deploy_level / new_sustain_multiplayer，OpenField/VillageDefense）。
② new_seeded 状态上 vision(Player/Ai)、unit_sight（每个单位含乘客）、
   unit_elevation(_at)、los_ok_between 随机对、direct_los_ok、
   refresh_ghosts / prune_fog_fire_marks 后快照全等。
③ 注入中间局面（debug_set_state 测试钩子）：夜晚折算、烟雾、接触发现、
   屋顶、幽灵过期、迷雾标记清理、killed_hexes、vis_cache 存在下的快照全等。

用法：python3 tests/test_r1.py
"""
import copy
import random
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from harness import OldRules, NewGame, diff, canonicalize, run_sequence

SEEDS = [42, 7, 1, 987654321, 2**53 - 1, 20261209]
LEVELS = ["OpenField", "VillageDefense"]


def all_hexes(s):
    out = []
    for row in range(s["map"]["rows"]):
        for col in range(s["map"]["cols"]):
            q = col - (row - (row % 2)) // 2 if row % 2 else col - row // 2
            out.append(f"{q},{row}")
    return out


def board_units(s):
    """(hex, unit, air) 列表，含乘客（乘客 pos 随载具）。"""
    out = []
    for layer, air in (("units", False), ("air_units", True)):
        for h, u in s[layer].items():
            out.append((h, u, air))
            for p in u.get("passengers", []):
                out.append((h, p, air))
    return out


class Suite:
    def __init__(self):
        self.old = OldRules()
        self.new = NewGame()
        self.fails = 0
        self.checks = 0

    def close(self):
        self.new.close()

    def fail(self, label, d):
        self.fails += 1
        print(f"  FAIL {label}: {d[0]}\n    old={d[1]!r:.200}\n    new={d[2]!r:.200}")

    def query(self, name, args, label=None):
        label = label or f"{name}({args})"
        ro = self.old.command(name, args)
        rn = self.new.command(name, args)
        self.checks += 1
        if "err" in ro or "err" in rn:
            if ("err" in ro) != ("err" in rn):
                self.fail(label, ("err-behavior", ro.get("err"), rn.get("err")))
            return
        d = diff(canonicalize(ro["result"]), canonicalize(rn["result"]))
        if d:
            self.fail(label, d)

    def update(self, name, args, label=None):
        label = label or f"{name}({args})"
        ro = self.old.command(name, args)
        rn = self.new.command(name, args)
        self.checks += 1
        if "err" in ro or "err" in rn:
            if ("err" in ro) != ("err" in rn):
                self.fail(label, ("err-behavior", ro.get("err"), rn.get("err")))
            return
        d = diff(canonicalize(self.old.snapshot()), canonicalize(self.new.snapshot()))
        if d:
            self.fail(label + " [快照]", d)

    def create(self, name, args):
        ro = self.old.command(name, args)
        rn = self.new.command(name, args)
        self.checks += 1
        assert "err" not in ro, ro
        if "err" in rn:
            self.fail(name, ("err", None, rn["err"]))
            return None
        d = diff(canonicalize(ro["result"]), canonicalize(rn["result"]))
        if d:
            self.fail(f"{name}({args})", d)
            return None
        return ro["result"]

    def vision_suite(self, s, rng, n_pairs=80, tag=""):
        """在双方已同步的状态 s（旧版快照）上跑全部视野查询。"""
        for team in ("Player", "Ai"):
            self.query("vision", {"team": team}, f"{tag}vision({team})")
        units = board_units(s)
        for h, u, air in units:
            self.query("unit_sight", {"observer": u}, f"{tag}unit_sight({u['team']}:{u['label']})")
            self.query("unit_elevation", {"u": u}, f"{tag}unit_elevation({u['label']})")
            self.query("unit_elevation_at", {"u": u, "h": "5,5"}, f"{tag}unit_elevation_at({u['label']})")
        hexes = all_hexes(s)
        for i in range(n_pairs):
            a, b = rng.choice(hexes), rng.choice(hexes)
            self.query("los_ok_between", {"from": a, "to": b}, f"{tag}los({a}->{b})")
        # 随机单位对直射 LOS（含同格空/地双层）
        for i in range(30):
            (ha, ua, _), (hb, ub, _) = rng.choice(units), rng.choice(units)
            self.query("direct_los_ok",
                       {"attacker": ua, "attacker_h": ha, "target": ub, "target_h": hb},
                       f"{tag}direct_los({ua['label']}->{ub['label']})")


def part1():
    print("== ① create 操作多种子快照对拍 ==")
    ops = []
    for seed in SEEDS:
        ops.append({"name": "new_seeded", "args": {"seed": seed}})
        ops.append({"name": "new_deploy", "args": {"seed": seed}})
        for level in LEVELS:
            ops.append({"name": "new_seeded_level", "args": {"seed": seed, "level": level}})
            ops.append({"name": "new_deploy_level", "args": {"seed": seed, "level": level}})
            ops.append({"name": "new_sustain_multiplayer", "args": {"seed": seed, "level": level}})
    n = run_sequence(ops, strict=False, verbose=False)
    print(f"  {len(ops)} 个 create 操作，分歧 {n}")
    return n


def part2():
    print("== ② new_seeded / new_seeded_level 上的视野查询对拍 ==")
    suite = Suite()
    try:
        for name, args, tag in (
            ("new_seeded", {"seed": 42}, "open42/"),
            ("new_seeded_level", {"seed": 7, "level": "VillageDefense"}, "village7/"),
        ):
            s = suite.create(name, args)
            if s is None:
                continue
            suite.vision_suite(s, random.Random(1234), tag=tag)
            suite.update("refresh_ghosts", {"team": "Player"}, tag + "refresh_ghosts(Player)")
            suite.update("refresh_ghosts", {"team": "Ai"}, tag + "refresh_ghosts(Ai)")
            suite.update("prune_fog_fire_marks", {}, tag + "prune_fog_fire_marks")
        print(f"  {suite.checks} 项检查，失败 {suite.fails}")
        return suite.fails
    finally:
        suite.close()


def part3():
    print("== ③ 注入中间局面：夜晚/烟雾/接触发现/屋顶/幽灵过期/迷雾标记 ==")
    suite = Suite()
    try:
        s = suite.create("new_seeded", {"seed": 42})
        if s is None:
            return 1
        s = copy.deepcopy(s)
        rng = random.Random(99)
        s["turn"] = 5
        s["map"]["time_of_day"] = "night"
        # 烟雾（含单位所在格与中间格）
        ai_hexes = sorted(h for h, u in s["units"].items() if u["team"] == "Ai")
        pl_hexes = sorted(h for h, u in s["units"].items() if u["team"] == "Player")
        s["smoke"] = {ai_hexes[0]: 2, "5,5": 2, "0,3": 1}
        # 接触发现：Player 立即看到 ai_hexes[1]
        s["revealed_by_contact"] = {"Player": [ai_hexes[1]]}
        # 屋顶：把双方各一个步兵类单位挪到不同楼房格并登屋顶
        for team, hexes, bld in (
            ("Player", pl_hexes, s["map"]["buildings"][0]),
            ("Ai", ai_hexes, s["map"]["buildings"][1]),
        ):
            for h in hexes:
                u = s["units"][h]
                if u["kind"] == "AaInfantry" or isinstance(u["kind"], dict):
                    del s["units"][h]
                    u["pos"] = bld
                    u["rooftop"] = True
                    s["units"][bld] = u
                    break
        # 幽灵：t=3 过期（5-3=2）、t=4 保留、无关格 t=0 过期
        k0 = s["units"][ai_hexes[0]]["kind"] if ai_hexes[0] in s["units"] else "Tank"
        s["ghosts"] = {
            "Player": {ai_hexes[0]: [k0, 3], ai_hexes[1]: [k0, 4], "9,9": ["Tank", 0]},
            "Ai": {pl_hexes[0]: ["Tank", 4], "2,2": ["Tank", 1]},
        }
        # 迷雾开火标记：可见/已阵亡/超龄各一
        s["fog_fire_marks"] = {
            "Player": {ai_hexes[1]: 5, "7,7": 5, "8,8": 3, "9,9": 0},
            "Ai": {pl_hexes[0]: 5, "7,7": 4, "1,1": 0},
        }
        s["killed_hexes"] = ["7,7"]
        s["vis_cache"] = {"Ai": [5, [pl_hexes[0]]]}
        # 注入双方
        suite.old.state = copy.deepcopy(s)
        rn = suite.new.command("debug_set_state", {"state": s})
        assert "err" not in rn, rn
        d = diff(canonicalize(s), canonicalize(rn["result"]))
        if d:
            suite.fail("debug_set_state 回显", d)
        suite.vision_suite(s, rng, n_pairs=100, tag="mid/")
        suite.update("refresh_ghosts", {"team": "Player"}, "mid/refresh_ghosts(Player)")
        suite.update("refresh_ghosts", {"team": "Ai"}, "mid/refresh_ghosts(Ai)")
        suite.update("prune_fog_fire_marks", {}, "mid/prune_fog_fire_marks")
        # 再推进一回合（turn=6）：幽灵 t=4 也过期；标记时效再验
        s2 = copy.deepcopy(suite.old.snapshot())
        s2["turn"] = 6
        s2["revealed_by_contact"] = {}
        suite.old.state = copy.deepcopy(s2)
        suite.new.command("debug_set_state", {"state": s2})
        suite.query("vision", {"team": "Player"}, "mid6/vision(Player)")
        suite.update("refresh_ghosts", {"team": "Player"}, "mid6/refresh_ghosts(Player)")
        suite.update("refresh_ghosts", {"team": "Ai"}, "mid6/refresh_ghosts(Ai)")
        suite.update("prune_fog_fire_marks", {}, "mid6/prune_fog_fire_marks")
        print(f"  {suite.checks} 项检查，失败 {suite.fails}")
        return suite.fails
    finally:
        suite.close()


def part4():
    print("== ④ next_label 标签序列对拍（旧 test_place_unit vs 新 core.next_label） ==")
    suite = Suite()
    try:
        s = suite.create("new_seeded", {"seed": 42})
        if s is None:
            return 1
        suite.old.command("enter_test_mode")
        occupied = set(s["units"]) | set(s["air_units"])
        bad = set(s["map"]["obstacles"]) | set(s["map"]["buildings"]) | set(s["map"]["water"])

        def candidates(cols):
            out = []
            for col in cols:
                for row in range(s["map"]["rows"]):
                    q = col - (row - (row % 2)) // 2 if row % 2 else col - row // 2
                    h = f"{q},{row}"
                    if h not in occupied and h not in bad:
                        out.append(h)
            return out

        free = candidates(range(0, s["map"]["cols"]))
        for team, hexes in (("Player", free[:90]), ("Ai", free[90:102])):
            n = len(hexes)
            assert n > 0
            old_labels = []
            for h in hexes:
                r = suite.old.command("test_place_unit", {"team": team, "kind": "Tank", "pos": h})
                assert "err" not in r, r
                old_labels.append(r["result"]["Ok"])
            rn = suite.new.command("eval", {
                "module": "rules.test_r1", "action": "next_labels",
                "seed": 42, "team": team, "n": n,
            })
            assert "err" not in rn, rn
            suite.checks += 1
            if rn["result"] != old_labels:
                suite.fail(f"next_label({team})", ("labels", old_labels, rn["result"]))
        print(f"  {suite.checks} 项检查，失败 {suite.fails}")
        return suite.fails
    finally:
        suite.close()


SPAWN_CASES = [
    # (team, kind, pos, cargo[(kind,hp)], hp) —— 旧 btg_deploy_full 有搭载预校验，
    # 只覆盖不触发 legacy 迁移的合法组合；迁移路径另由战役地图对拍（part5b）。
    ("Player", "Truck", "-4,10", [["InfantrySquad", 3]], None),        # 普通搭载
    ("Player", "Truck", "-4,11", [["InfantrySquad", 99]], 1),          # 载具/货物血量夹紧
    ("Player", "Ifv", "-4,9", [["MechInfantry", 2]], None),            # 重量 2 ≠ 3 不迁移
    ("Ai", "TransportHeli", "20,9", [["InfantrySquad", 3]], None),     # 空中层 + Ru 血量
    ("Ai", "CavalryIfv", "19,10", [["MechInfantry", 2]], None),        # Ru 载重 2（Us 为 1）
    ("Player", "Truck", "-4,10",
     [["InfantrySquad", 3], ["InfantrySquad", 3]], None),              # 双乘客标签序
]


def part5():
    print("== ⑤ spawn_with_cargo 对拍（旧 btg_deploy_full vs 新 core.spawn_with_cargo_hp） ==")
    suite = Suite()
    try:
        for team, kind, pos, cargo, hp in SPAWN_CASES:
            suite.create("new_seeded", {"seed": 42})
            args = {"team": team, "kind": kind, "pos": pos,
                    "mid_battle": False, "cargo": cargo, "hp": hp}
            ro = suite.old.command("btg_deploy_full", args)
            rn = suite.new.command("eval", dict(
                module="rules.test_r1", action="spawn_cargo", seed=42,
                team=team, kind=kind, pos=pos, cargo=cargo, hp=hp))
            suite.checks += 1
            label = f"spawn_cargo({team},{kind},{pos})"
            if "err" in ro or "err" in rn:
                suite.fail(label, ("err", ro.get("err"), rn.get("err")))
                continue
            nr = rn["result"]
            if "Ok" not in ro["result"]:
                suite.fail(label, ("btg-err", ro["result"], None))
                continue
            ok = ro["result"]["Ok"]  # Result<(char, Vec<char>)> 包装
            if ok[0] != nr["label"] or ok[1] != nr["cargo_labels"]:
                suite.fail(label + " [标签]", ("labels", ok, [nr["label"], nr["cargo_labels"]]))
            snap = suite.old.snapshot()
            old_unit = snap["units"].get(pos) or snap["air_units"].get(pos)
            d = diff(canonicalize(old_unit), canonicalize(nr["unit"]))
            if d:
                suite.fail(label + " [单位]", d)
            old_warn = [l for l in snap["event_log"] if l.startswith("⚠")]
            d = diff(canonicalize(old_warn), canonicalize(nr["log"]))
            if d:
                suite.fail(label + " [迁移日志]", d)
        print(f"  {suite.checks} 项检查，失败 {suite.fails}")
        return suite.fails
    finally:
        suite.close()


def part5b():
    print("== ⑤b legacy 载重迁移对拍（旧战役地图 apply_campaign_setup vs 新 spawn_with_cargo） ==")
    # 旧 btg/recruit 有搭载预校验，迁移路径只能经战役地图预置棋子触达。
    # 旧战役开局随后 begin_turn 会刷新行动次数，故逐字段比较时排除 actions_left。
    custom = {
        "name": "R1迁移测试", "cols": 12, "rows": 8,
        "obstacles": [], "forests": [], "buildings": [], "water": [], "roads": [],
        "elevations": [], "building_types": {},
        "player_cols": [0, 1], "ai_cols": [10, 11],
        "player_cells": [[0, 0], [0, 1]], "ai_cells": [[11, 0], [11, 1]],
        "player_points": 100, "ai_points": 100, "campaign": True,
        "keypoints": [
            {"col": 0, "row": 0, "team": "Player", "center": True},
            {"col": 11, "row": 0, "team": "Ai", "center": True},
        ],
        "units": [
            {"col": 2, "row": 2, "team": "Player", "kind": "Ifv",
             "passengers": ["InfantrySquad"]},
        ],
    }
    suite = Suite()
    try:
        ro = suite.old.command("new_custom_deploy", {"seed": 42, "custom": custom})
        assert "err" not in ro, ro
        rn = suite.new.command("eval", {
            "module": "rules.test_r1", "action": "spawn_cargo", "seed": 42,
            "team": "Player", "kind": "Ifv", "pos": "1,2",
            "cargo": [["InfantrySquad", 3]], "hp": None,
        })
        assert "err" not in rn, rn
        suite.checks += 1
        old_unit = suite.old.snapshot()["units"]["1,2"]
        new_unit = rn["result"]["unit"]

        def filt(u):
            c = {k: v for k, v in u.items() if k != "actions_left"}
            c["passengers"] = [filt(p) for p in u.get("passengers", [])]
            return c

        d = diff(canonicalize(filt(old_unit)), canonicalize(filt(new_unit)))
        if d:
            suite.fail("迁移单位", d)
        old_warn = [l for l in suite.old.snapshot()["event_log"] if l.startswith("⚠")]
        d = diff(canonicalize(old_warn), canonicalize(rn["result"]["log"]))
        if d:
            suite.fail("迁移日志", d)
        # 迁移结果定向断言：1 个机械化步兵班，沿用原步兵班配置，HP 夹紧到 2
        p = new_unit["passengers"][0]
        suite.checks += 1
        if p["kind"] != {"MechInfantry": {"m": "Rocket", "n": "UnderbarrelGrenade"}} or p["hp"] != 2:
            suite.fail("迁移断言", ("passenger", p["kind"], p["hp"]))
        print(f"  {suite.checks} 项检查，失败 {suite.fails}")
        return suite.fails
    finally:
        suite.close()


def part6():
    print("== ⑥ core 定向自检（标签池/占用跳过/from_token/显示名） ==")
    new = NewGame()
    fails = 0

    def check(label, got, want):
        nonlocal fails
        if got != want:
            fails += 1
            print(f"  FAIL {label}: got={got!r} want={want!r}")

    def ev(**args):
        r = new.command("eval", dict(module="rules.test_r1", **args))
        assert "err" not in r, r
        return r["result"]

    try:
        r = ev(action="pool_exhaust")
        check("池首", r["first"], "1")
        check("池尾", r["last"], chr(0xD7A3))
        check("池满兜底", r["fallback1"], "!")
        check("兜底后 seq", r["seq"], 33406)
        r = ev(action="used_skip")
        check("占用跳过 a", r["a"], "3")
        check("占用跳过 b（含乘客）", r["b"], "7")
        check("from_token 代号+配置", ev(action="from_token", text="infantry_squad@bunker+grenade"),
              {"InfantrySquad": {"m": "BunkerRocket", "n": "UnderbarrelGrenade"}})
        check("from_token 中文+配置", ev(action="from_token", text="步兵班@反工事火箭筒+枪挂榴弹"),
              {"InfantrySquad": {"m": "BunkerRocket", "n": "UnderbarrelGrenade"}})
        check("from_token 大小写", ev(action="from_token", text="TANK"), "Tank")
        check("from_token 未知", ev(action="from_token", text="no_such_unit"), None)
        check("name_with_label Us", ev(action="name_with_label", kind="Tank", team="Player", faction="Us", label="A"),
              "A(坦克)")
        check("name_with_label Ru", ev(action="name_with_label", kind="CavalryIfv", team="Ai", faction="Ru", label="1"),
              "1(先进步兵战车)")
        print(f"  10 项检查，失败 {fails}")
        return fails
    finally:
        new.close()


def main():
    fails = part1() + part2() + part3() + part4() + part5() + part5b() + part6()
    print("R1 总结:", "ALL PASS" if fails == 0 else f"失败 {fails}")
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
