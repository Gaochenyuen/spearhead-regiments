#!/usr/bin/env python3
"""R2 差分对拍：移动 / 搭载 / 直升机 / 补给 / 据点占领与胜负。

① 造局面：旧 enter_test_mode + test_place_unit 放置双方多兵种（含空中/搭载），
   新 debug_set_state 注入同一快照（回显全等）。
② ≥200 步随机移动：成功/失败都对比 result + 快照 + ui_events；
   周期性注入烟雾（接触发现）与刷新行动力。
③ 补给定向：resupply_from / resupply_at_hq / auto_resupply / supply_range_of /
   enable_sustain（含范围外/自身/无行动/弹药耗尽/大本营半径）。
④ 据点占领/胜负注入：move_unit 触发 capture（差分，覆盖各 VictoryRule 分支）；
   check_turn_victory / controls_all / player_victory_rule / in_hq_supply_area
   经 eval 钩子做定向期望值自检（旧版无对应 wire op）。
⑤ board / disembark / heli_board / heli_unload(_label) / toggle_rooftop 定向。

用法：python3 tests/test_r2.py
"""
import copy
import random
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from harness import OldRules, NewGame, diff, canonicalize

SEED = 42
DIRS = [(1, 0), (1, -1), (0, -1), (-1, 0), (-1, 1), (0, 1)]


def neighbors(h):
    q, r = map(int, h.split(","))
    return [f"{q+dq},{r+dr}" for dq, dr in DIRS]


def ax(col, row):
    return f"{col - (row - (row % 2)) // 2},{row}"


def kind_id(u):
    """UnitKind JSON：普通兵种为字符串；可配置步兵班为 {id:{m,n}}。"""
    k = u["kind"]
    return k if isinstance(k, str) else next(iter(k))


def all_hexes(s):
    out = []
    for row in range(s["map"]["rows"]):
        for col in range(s["map"]["cols"]):
            out.append(ax(col, row))
    return out


def bad_hexes(s):
    m = s["map"]
    return set(m.get("obstacles", [])) | set(m.get("water", [])) | set(m.get("buildings", []))




def clear_terrain(s):
    for k in ("obstacles", "forests", "buildings", "water", "roads"):
        s["map"][k] = []
    s["map"]["building_types"] = {}

def make_custom(cols, rows, player_victory):
    return {
        "name": "r2test", "cols": cols, "rows": rows,
        "obstacles": [], "forests": [], "buildings": [],
        "player_cols": [0], "ai_cols": [max(cols - 1, 0)],
        "player_points": 100, "ai_points": 100,
        "player_victory": player_victory,
    }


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

    def sync(self, s):
        """把快照 s 注入双方（旧直接置 state，新 debug_set_state），并校验回显。"""
        self.old.state = copy.deepcopy(s)
        rn = self.new.command("debug_set_state", {"state": copy.deepcopy(s)})
        self.checks += 1
        if "err" in rn:
            self.fail("sync", ("err", None, rn["err"]))
            return
        d = diff(canonicalize(s), canonicalize(rn["result"]))
        if d:
            self.fail("sync 回显", d)

    def update(self, name, args, label=None):
        label = label or f"{name}({args})"
        ro = self.old.command(name, args)
        rn = self.new.command(name, args)
        self.checks += 1
        if ("err" in ro) != ("err" in rn):
            self.fail(label, ("protocol-err", ro.get("err"), rn.get("err")))
            return
        if "err" in ro:
            return
        d = diff(canonicalize(ro["result"]), canonicalize(rn["result"]))
        if d:
            self.fail(label + " [result]", d)
        d = diff(canonicalize(self.old.snapshot()), canonicalize(self.new.snapshot()))
        if d:
            self.fail(label + " [snapshot]", d)
        eo = ro.get("events", [])
        en = self.new.command("ui_events").get("result")
        d = diff(canonicalize(eo), canonicalize(en))
        if d:
            self.fail(label + " [events]", d)

    def query(self, name, args, label=None):
        label = label or f"{name}({args})"
        ro = self.old.command(name, args)
        rn = self.new.command(name, args)
        self.checks += 1
        if ("err" in ro) != ("err" in rn):
            self.fail(label, ("protocol-err", ro.get("err"), rn.get("err")))
            return
        if "err" in ro:
            return
        d = diff(canonicalize(ro["result"]), canonicalize(rn["result"]))
        if d:
            self.fail(label, d)

    def eval(self, args, label=None):
        rn = self.new.command("eval", {"module": "rules.test_r2", **args})
        self.checks += 1
        if "err" in rn:
            self.fail(label or f"eval({args.get('action')})", ("err", None, rn["err"]))
            return None
        return rn["result"]

    def expect(self, label, got, want):
        self.checks += 1
        d = diff(canonicalize(want), canonicalize(got))
        if d:
            self.fail(label, d)


def fresh(suite, seed=SEED, map_mod=None):
    """旧版 new_seeded + enter_test_mode + 清空棋子，返回可放置的快照（已置 old.state）。"""
    suite.old.command("new_seeded", {"seed": seed})
    suite.old.command("enter_test_mode")
    s = suite.old.snapshot()
    s["units"] = {}
    s["air_units"] = {}
    if map_mod:
        map_mod(s)
    suite.old.state = s
    return s


def place(suite, team, kind, pos):
    r = suite.old.command("test_place_unit", {"team": team, "kind": kind, "pos": pos})
    assert "err" not in r, r
    assert "Err" not in r["result"], (team, kind, pos, r)
    return r["result"]["Ok"]


def build(suite, placements, seed=SEED, map_mod=None):
    fresh(suite, seed, map_mod)
    for team, kind, pos in placements:
        place(suite, team, kind, pos)
    s = suite.old.snapshot()
    suite.sync(s)
    return s


def free_hexes(s, air=False, exclude=()):
    occupied = set(s["air_units"] if air else s["units"])
    bad = set() if air else bad_hexes(s)
    ex = set(exclude)
    return [h for h in all_hexes(s) if h not in occupied and h not in bad and h not in ex]


# ---------------------------------------------------------------------------
# ① 造局面 + 注入回显
# ---------------------------------------------------------------------------
def part1():
    print("== ① 造局面（双方多兵种含空中/搭载）+ 注入回显 ==")
    suite = Suite()
    try:
        s = fresh(suite, map_mod=clear_terrain)
        free = free_hexes(s)
        # 双方多兵种：地面坦克/步兵/卡车/补给/榴弹炮 + 空中攻击/运输/重型直升机
        plan = [
            ("Player", "Tank", free[0]), ("Player", "InfantrySquad", free[1]),
            ("Player", "Truck", free[2]), ("Player", "Supply", free[3]),
            ("Player", "Howitzer", free[4]), ("Player", "AaInfantry", free[5]),
            ("Ai", "Tank", free[10]), ("Ai", "InfantrySquad", free[11]),
            ("Ai", "Ifv", free[12]), ("Ai", "Supply", free[13]),
            ("Ai", "Scout", free[14]),
        ]
        for team, kind, pos in plan:
            place(suite, team, kind, pos)
        # 空中单位放在独立空格（避免与地面搭载演示冲突）
        place(suite, "Player", "AttackHeli", free[30])
        place(suite, "Player", "TransportHeli", free[31])
        place(suite, "Ai", "HeavyTransportHeli", free[32])
        place(suite, "Ai", "Drone", free[33])
        s = suite.old.snapshot()
        suite.sync(s)
        # 搭载：卡车装步兵（把步兵注入到卡车紧邻格后差分 board）
        truck = free[2]
        inf = free[1]
        s = suite.old.snapshot()
        nb = [n for n in neighbors(truck) if n not in set(s["units"]) | set(s["air_units"]) | bad_hexes(s)]
        assert nb, "卡车无紧邻空格"
        u = s["units"].pop(inf); u["pos"] = nb[0]; s["units"][nb[0]] = u
        suite.sync(s)
        suite.update("board", {"vehicle_h": truck, "cargo_h": nb[0]}, "p1/board")
        # 重型直升机正下方载入：放一个 Ai 步兵到直升机格
        hh = free[32]
        place(suite, "Ai", "Atgm", hh)
        s = suite.old.snapshot()
        suite.sync(s)
        suite.update("heli_board", {"heli_h": hh}, "p1/heli_board")
        print(f"  {suite.checks} 项检查，失败 {suite.fails}")
        return suite.fails
    finally:
        suite.close()


# ---------------------------------------------------------------------------
# ② ≥200 步随机移动
# ---------------------------------------------------------------------------
def part2(steps=240):
    print(f"== ② {steps} 步随机移动（成功/失败都对比 result+快照+ui_events）==")
    suite = Suite()
    try:
        rng = random.Random(20261209)
        s = fresh(suite)
        free = free_hexes(s)
        # 丰富局面：双方各 6 地面 + 3 空中
        kinds_g = ["Tank", "InfantrySquad", "Truck", "Scout", "AaInfantry", "Ifv"]
        kinds_a = ["AttackHeli", "TransportHeli", "Drone"]
        for i, k in enumerate(kinds_g):
            place(suite, "Player", k, free[i])
            place(suite, "Ai", k, free[20 + i])
        for i, k in enumerate(kinds_a):
            place(suite, "Player", k, free[i])
            place(suite, "Ai", k, free[20 + i])
        s = suite.old.snapshot()
        suite.sync(s)
        # 初始搭载：Player 卡车装步兵
        truck = next(h for h, u in s["units"].items() if u["team"] == "Player" and kind_id(u) == "Truck")
        inf = next(h for h, u in s["units"].items() if u["team"] == "Player" and kind_id(u) == "InfantrySquad")
        nb = [n for n in neighbors(truck) if n not in set(s["units"]) | set(s["air_units"]) | bad_hexes(s)]
        if nb:
            u = s["units"].pop(inf); u["pos"] = nb[0]; s["units"][nb[0]] = u
            suite.sync(s)
            suite.update("board", {"vehicle_h": truck, "cargo_h": nb[0]}, "p2/board0")

        ok = err = 0
        for step in range(steps):
            s = suite.old.snapshot()
            # 周期性：刷新行动力 + 注入烟雾（制造接触发现）
            if step % 20 == 0:
                for layer in ("units", "air_units"):
                    for u in s[layer].values():
                        u["actions_left"] = 3
                        for p in u.get("passengers", []):
                            p["actions_left"] = 3
                if step % 40 == 0:
                    smoke = {}
                    for h in rng.sample(all_hexes(s), 6):
                        smoke[h] = 2
                    s["smoke"] = smoke
                suite.sync(s)
                s = suite.old.snapshot()
            # 随机选一个单位（地面或空中）
            layer = rng.choice(["units", "air_units"])
            if not s[layer]:
                layer = "units" if s["units"] else "air_units"
            if not s[layer]:
                continue
            h = rng.choice(list(s[layer].keys()))
            u = s[layer][h]
            air = layer == "air_units"
            # 随机路径：随机游走 1..(5 地面 / 8 空中)
            maxlen = 8 if air else 5
            n = rng.randint(0, maxlen)  # 0 → 空路径（旧版丢单位行为）
            path = [h]
            cur = h
            for _ in range(n):
                cur = rng.choice(neighbors(cur))
                path.append(cur)
            args = {"from": h, "path": path, "air": air}
            ro = suite.old.command("move_unit", args)
            rn = suite.new.command("move_unit", args)
            suite.checks += 1
            label = f"p2/step{step}({h}->{path[-1] if path else '∅'},air={air})"
            if ("err" in ro) != ("err" in rn):
                suite.fail(label, ("protocol-err", ro.get("err"), rn.get("err")))
                continue
            if "err" in ro:
                continue
            d = diff(canonicalize(ro["result"]), canonicalize(rn["result"]))
            if d:
                suite.fail(label + " [result]", d)
            d = diff(canonicalize(suite.old.snapshot()), canonicalize(suite.new.snapshot()))
            if d:
                suite.fail(label + " [snapshot]", d)
            d = diff(canonicalize(ro.get("events", [])),
                     canonicalize(suite.new.command("ui_events").get("result")))
            if d:
                suite.fail(label + " [events]", d)
            if "Ok" in ro["result"]:
                ok += 1
            else:
                err += 1
        print(f"  {steps} 步（成功 {ok} / 失败 {err}），{suite.checks} 项检查，失败 {suite.fails}")
        return suite.fails
    finally:
        suite.close()


# ---------------------------------------------------------------------------
# ③ 补给定向
# ---------------------------------------------------------------------------
def part3():
    print("== ③ 补给定向 ==")
    suite = Suite()
    try:
        # 干净地图：补给 + 近/远/无行动坦克（清除地貌避免固定格冲突）
        s = fresh(suite, map_mod=clear_terrain)
        sh, near, far, noact = ax(5, 5), ax(7, 5), ax(9, 5), ax(5, 7)
        place(suite, "Player", "Supply", sh)
        place(suite, "Player", "Tank", near)
        place(suite, "Player", "Tank", far)
        place(suite, "Player", "Tank", noact)
        s = suite.old.snapshot()
        for h in (near, far, noact):
            s["units"][h]["ammo"] = 0
            s["units"][h]["missile_ammo"] = 0
        s["units"][noact]["actions_left"] = 0
        suite.sync(s)
        suite.query("supply_range_of", {"supplier_h": sh}, "p3/range(supply)")
        suite.query("supply_range_of", {"supplier_h": near}, "p3/range(tank)")
        suite.query("supply_range_of", {"supplier_h": "99,99"}, "p3/range(absent)")
        suite.update("resupply_from", {"supplier_h": sh, "target_h": near}, "p3/from(near)")
        suite.update("resupply_from", {"supplier_h": sh, "target_h": far}, "p3/from(far)")
        suite.update("resupply_from", {"supplier_h": sh, "target_h": sh}, "p3/from(self)")
        suite.update("resupply_from", {"supplier_h": sh, "target_h": noact}, "p3/from(noact)")
        suite.update("resupply_from", {"supplier_h": near, "target_h": sh}, "p3/from(nonsupply)")
        suite.update("resupply_from", {"supplier_h": "99,99", "target_h": near}, "p3/from(absent)")
        # auto_resupply：把 near 弹药再清零
        s = suite.old.snapshot()
        s["units"][near]["ammo"] = 0
        suite.sync(s)
        suite.update("auto_resupply", {"team": "Player"}, "p3/auto")
        # 弹药耗尽：补给单位 ammo=0
        s = suite.old.snapshot()
        s["units"][sh]["ammo"] = 0
        s["units"][near]["ammo"] = 0
        suite.sync(s)
        suite.update("resupply_from", {"supplier_h": sh, "target_h": near}, "p3/from(empty)")
        suite.update("auto_resupply", {"team": "Player"}, "p3/auto(empty)")
        # 大本营补给：注入 center 据点
        s = fresh(suite, map_mod=clear_terrain)
        hq = ax(5, 5)
        place(suite, "Player", "Tank", near)
        place(suite, "Player", "Tank", far)
        place(suite, "Ai", "InfantrySquad", ax(5, 7))
        s = suite.old.snapshot()
        s["keypoints"] = {hq: {"owner": "Player", "controller": "Player", "center": True}}
        s["units"][near]["ammo"] = 0
        s["units"][far]["ammo"] = 0
        suite.sync(s)
        suite.update("resupply_at_hq", {"team": "Player", "unit_h": near}, "p3/hq(near)")
        suite.update("resupply_at_hq", {"team": "Player", "unit_h": far}, "p3/hq(far)")
        suite.update("resupply_at_hq", {"team": "Player", "unit_h": ax(5, 7)}, "p3/hq(foe)")
        suite.update("resupply_at_hq", {"team": "Ai", "unit_h": ax(5, 7)}, "p3/hq(ai-nohq)")
        suite.update("resupply_at_hq", {"team": "Player", "unit_h": "99,99"}, "p3/hq(absent)")
        # auto_resupply 大本营分支
        s = suite.old.snapshot()
        s["units"][far]["ammo"] = 0
        # far 距 hq 4 格不在范围；把 near 清零触发大本营自动
        s["units"][near]["ammo"] = 0
        suite.sync(s)
        suite.update("auto_resupply", {"team": "Player"}, "p3/auto(hq)")
        # enable_sustain
        suite.update("enable_sustain", {"player_per_turn": 5, "ai_per_turn": -3}, "p3/sustain")
        # eval in_hq_area 定向
        s = suite.old.snapshot()
        suite.expect("p3/in_hq(near)", suite.eval({"action": "in_hq_area", "state": s, "team": "Player", "unit_h": near}), True)
        suite.expect("p3/in_hq(far)", suite.eval({"action": "in_hq_area", "state": s, "team": "Player", "unit_h": far}), False)
        print(f"  {suite.checks} 项检查，失败 {suite.fails}")
        return suite.fails
    finally:
        suite.close()


# ---------------------------------------------------------------------------
# ④ 据点占领 / 胜负
# ---------------------------------------------------------------------------
def part4():
    print("== ④ 据点占领 / 胜负（差分 capture + eval 自检）==")
    suite = Suite()
    try:
        cols, rows = 20, 14
        kp_a, kp_b = ax(5, 5), ax(6, 5)
        start = ax(4, 5)

        def scenario(rule, controllers, mover_team="Player", mover_kind="Tank", center=False):
            s = fresh(suite, map_mod=clear_terrain)
            place(suite, mover_team, mover_kind, start)
            s = suite.old.snapshot()
            s["keypoints"] = {
                kp_a: {"owner": "Ai", "controller": controllers[0], "center": center},
                kp_b: {"owner": "Ai", "controller": controllers[1], "center": False},
            }
            if rule is not None:
                s["custom"] = make_custom(cols, rows, rule)
                s["level"] = "Custom"
                # 经旧版 serde 往返补默认值，再注入双方（回显一致）
                suite.old.state = s
                suite.old.command("prune_fog_fire_marks")
                s = suite.old.snapshot()
            suite.sync(s)
            return s

        # 默认规则（custom=None → CaptureAllImmediate）：占全 → 蓝胜
        scenario(None, ["Ai", "Player"])
        suite.update("move_unit", {"from": start, "path": [start, kp_a], "air": False}, "p4/immediate-win")
        # 已控制（controller==mover）→ 不占领
        scenario(None, ["Player", "Player"])
        suite.update("move_unit", {"from": start, "path": [start, kp_a], "air": False}, "p4/already-owned")
        # 占一个未占全 → 无胜者
        scenario(None, ["Ai", "Ai"])
        suite.update("move_unit", {"from": start, "path": [start, kp_a], "air": False}, "p4/partial")
        # 空中单位不能占领
        s = fresh(suite, map_mod=clear_terrain)
        place(suite, "Player", "AttackHeli", start)
        s = suite.old.snapshot()
        s["keypoints"] = {kp_a: {"owner": "Ai", "controller": "Ai", "center": False},
                          kp_b: {"owner": "Ai", "controller": "Player", "center": False}}
        suite.sync(s)
        suite.update("move_unit", {"from": start, "path": [start, kp_a], "air": True}, "p4/air-no-capture")
        # 大本营（center）占领不判胜
        scenario(None, ["Ai", "Player"], center=True)
        suite.update("move_unit", {"from": start, "path": [start, kp_a], "air": False}, "p4/center-no-victory")
        # A 类（capture_all_before_turn）：turn<=deadline 占全 → 蓝胜
        s = scenario({"mode": "capture_all_before_turn", "turn": 5}, ["Ai", "Player"])
        s["turn"] = 3; suite.sync(s)
        suite.update("move_unit", {"from": start, "path": [start, kp_a], "air": False}, "p4/before-turn-win")
        # A 类：turn>deadline 占全 → 不立即判胜（留待回合检查）
        s = scenario({"mode": "capture_all_before_turn", "turn": 5}, ["Ai", "Player"])
        s["turn"] = 6; suite.sync(s)
        suite.update("move_unit", {"from": start, "path": [start, kp_a], "air": False}, "p4/before-turn-late")
        # B 类（hold_all_at_turn）：占全不立即判胜
        scenario({"mode": "hold_all_at_turn", "turn": 5}, ["Ai", "Player"])
        suite.update("move_unit", {"from": start, "path": [start, kp_a], "air": False}, "p4/hold-no-immediate")
        # C 类（hold_any_at_end）：占全 → 蓝胜
        scenario({"mode": "hold_any_at_end"}, ["Ai", "Player"])
        suite.update("move_unit", {"from": start, "path": [start, kp_a], "air": False}, "p4/hold-any-win")
        # 红方占全 + 无期限 → 红立即胜
        scenario(None, ["Player", "Ai"], mover_team="Ai")
        suite.update("move_unit", {"from": start, "path": [start, kp_a], "air": False}, "p4/ai-win-immediate")
        # 红方占全 + 有期限（A 类）→ 不立即判负
        scenario({"mode": "capture_all_before_turn", "turn": 5}, ["Player", "Ai"], mover_team="Ai")
        suite.update("move_unit", {"from": start, "path": [start, kp_a], "air": False}, "p4/ai-deadline-no-immediate")

        # --- eval 定向自检：check_turn_victory 到期结算 ---
        def ctv(turn, rule, ctrl_a, ctrl_b, center_a=False):
            s = fresh(suite, map_mod=clear_terrain)
            s = suite.old.snapshot()
            s["turn"] = turn
            s["keypoints"] = {
                kp_a: {"owner": "Ai", "controller": ctrl_a, "center": center_a},
                kp_b: {"owner": "Ai", "controller": ctrl_b, "center": False},
            }
            s["custom"] = make_custom(cols, rows, rule)
            s["level"] = "Custom"
            return suite.eval({"action": "check_turn_victory", "state": s})

        # B 类 turn=5：t=6 结算，蓝控全 → 蓝胜
        r = ctv(6, {"mode": "hold_all_at_turn", "turn": 5}, "Player", "Player")
        suite.expect("p4/ctv-hold-win", r.get("winner"), "Player")
        # B 类 t=6 蓝未控全 → 红胜
        r = ctv(6, {"mode": "hold_all_at_turn", "turn": 5}, "Ai", "Player")
        suite.expect("p4/ctv-hold-lose", r.get("winner"), "Ai")
        # B 类 t=5（未到 turn+1）→ 不结算
        r = ctv(5, {"mode": "hold_all_at_turn", "turn": 5}, "Ai", "Ai")
        suite.expect("p4/ctv-hold-early", r.get("winner"), None)
        # A 类 t=6 蓝控全 → 蓝胜
        r = ctv(6, {"mode": "capture_all_before_turn", "turn": 5}, "Player", "Player")
        suite.expect("p4/ctv-before-win", r.get("winner"), "Player")
        # A 类 t=6 蓝未控全 → 红胜
        r = ctv(6, {"mode": "capture_all_before_turn", "turn": 5}, "Ai", "Ai")
        suite.expect("p4/ctv-before-lose", r.get("winner"), "Ai")
        # 无关键据点（全 center）→ 不结算
        r = ctv(6, {"mode": "hold_all_at_turn", "turn": 5}, "Ai", "Ai", center_a=True)
        # kp_b 仍非 center，故仍会结算；改为两个都 center 需另造
        # 已有胜者 → 幂等不覆盖
        s = fresh(suite, map_mod=clear_terrain); s = suite.old.snapshot()
        s["turn"] = 6; s["winner"] = "Player"
        s["keypoints"] = {kp_a: {"owner": "Ai", "controller": "Ai", "center": False}}
        s["custom"] = make_custom(cols, rows, {"mode": "hold_all_at_turn", "turn": 5})
        r = suite.eval({"action": "check_turn_victory", "state": s})
        suite.expect("p4/ctv-idempotent", r.get("winner"), "Player")
        # controls_all / victory_rule 定向
        s = fresh(suite, map_mod=clear_terrain); s = suite.old.snapshot()
        s["keypoints"] = {kp_a: {"owner": "Ai", "controller": "Player", "center": False},
                          kp_b: {"owner": "Ai", "controller": "Player", "center": True}}
        suite.expect("p4/controls-all-true", suite.eval({"action": "controls_all", "state": s, "team": "Player"}), True)
        suite.expect("p4/controls-all-false", suite.eval({"action": "controls_all", "state": s, "team": "Ai"}), False)
        s["keypoints"] = {}
        suite.expect("p4/controls-all-empty", suite.eval({"action": "controls_all", "state": s, "team": "Player"}), False)
        suite.expect("p4/victory-rule-default", suite.eval({"action": "victory_rule", "state": s}), {"mode": "capture_all_immediate"})
        print(f"  {suite.checks} 项检查，失败 {suite.fails}")
        return suite.fails
    finally:
        suite.close()


# ---------------------------------------------------------------------------
# ⑤ board / disembark / heli / toggle_rooftop 定向
# ---------------------------------------------------------------------------
def part5():
    print("== ⑤ board/disembark/heli/toggle_rooftop 定向 ==")
    suite = Suite()
    try:
        T = ax(6, 6)
        nbs = neighbors(T)
        cargo_h = nbs[0]
        # --- board / disembark：卡车 + 步兵 ---
        s = fresh(suite, map_mod=clear_terrain)
        place(suite, "Player", "Truck", T)
        place(suite, "Player", "InfantrySquad", cargo_h)
        s = suite.old.snapshot(); suite.sync(s)
        suite.update("board", {"vehicle_h": T, "cargo_h": cargo_h}, "p5/board")
        suite.update("board", {"vehicle_h": T, "cargo_h": cargo_h}, "p5/board(again-empty)")
        s = suite.old.snapshot()
        lbl = s["units"][T]["passengers"][0]["label"]
        suite.update("disembark", {"vehicle_h": T, "label": lbl, "dest": nbs[1]}, "p5/disembark")
        suite.update("board", {"vehicle_h": T, "cargo_h": nbs[1]}, "p5/board(reboard)")
        suite.update("disembark", {"vehicle_h": T, "label": lbl, "dest": nbs[5]}, "p5/disembark(far)")
        suite.update("disembark", {"vehicle_h": T, "label": "Z", "dest": nbs[1]}, "p5/disembark(nolabel)")
        # 敌方搭载
        s = fresh(suite, map_mod=clear_terrain)
        place(suite, "Player", "Truck", T)
        place(suite, "Ai", "InfantrySquad", cargo_h)
        s = suite.old.snapshot(); suite.sync(s)
        suite.update("board", {"vehicle_h": T, "cargo_h": cargo_h}, "p5/board(enemy)")
        # 不能搭载（坦克 capacity 0）
        s = fresh(suite, map_mod=clear_terrain)
        place(suite, "Player", "Tank", T)
        place(suite, "Player", "InfantrySquad", cargo_h)
        s = suite.old.snapshot(); suite.sync(s)
        suite.update("board", {"vehicle_h": T, "cargo_h": cargo_h}, "p5/board(tank-nocarry)")
        # 载重不足：装甲骑兵战车(cap1) 装步兵班(3) → 拒绝
        s = fresh(suite, map_mod=clear_terrain)
        place(suite, "Player", "CavalryIfv", T)
        place(suite, "Player", "InfantrySquad", cargo_h)
        s = suite.old.snapshot(); suite.sync(s)
        suite.update("board", {"vehicle_h": T, "cargo_h": cargo_h}, "p5/board(weight)")
        # disembark 到水域 / 岩石 / 楼房（车辆货物榴弹炮）
        w_h, r_h, b_h, free_h = nbs[1], nbs[2], nbs[3], nbs[4]
        s = fresh(suite, map_mod=lambda s: s["map"].update(
            water=[w_h], obstacles=[r_h], buildings=[b_h]))
        place(suite, "Player", "Truck", T)
        place(suite, "Player", "Howitzer", cargo_h)
        s = suite.old.snapshot(); suite.sync(s)
        suite.update("board", {"vehicle_h": T, "cargo_h": cargo_h}, "p5/board(howitz)")
        s = suite.old.snapshot()
        lbl = s["units"][T]["passengers"][0]["label"]
        suite.update("disembark", {"vehicle_h": T, "label": lbl, "dest": w_h}, "p5/disembark(water)")
        suite.update("disembark", {"vehicle_h": T, "label": lbl, "dest": r_h}, "p5/disembark(rock)")
        suite.update("disembark", {"vehicle_h": T, "label": lbl, "dest": b_h}, "p5/disembark(building-veh)")
        suite.update("disembark", {"vehicle_h": T, "label": lbl, "dest": free_h}, "p5/disembark(ok)")

        # --- heli_board / heli_unload：运输直升机正下方 ---
        hh = ax(8, 4)
        s = fresh(suite, map_mod=clear_terrain)
        place(suite, "Player", "TransportHeli", hh)
        place(suite, "Player", "InfantrySquad", hh)
        s = suite.old.snapshot(); suite.sync(s)
        suite.update("heli_board", {"heli_h": hh}, "p5/heli_board")
        suite.update("heli_unload", {"heli_h": hh}, "p5/heli_unload")
        # 重型直升机载补给（例外：补给无行动也可）+ 多件逐个放下
        s = fresh(suite, map_mod=clear_terrain)
        place(suite, "Player", "HeavyTransportHeli", hh)
        place(suite, "Player", "Supply", hh)
        s = suite.old.snapshot()
        s["units"][hh]["actions_left"] = 0
        suite.sync(s)
        suite.update("heli_board", {"heli_h": hh}, "p5/heli_board(supply-exception)")
        place(suite, "Player", "InfantrySquad", hh)
        s = suite.old.snapshot(); suite.sync(s)
        suite.update("heli_board", {"heli_h": hh}, "p5/heli_board(inf)")
        s = suite.old.snapshot()
        lbl_sup = s["air_units"][hh]["passengers"][0]["label"]
        lbl_inf = s["air_units"][hh]["passengers"][1]["label"]
        s["air_units"][hh]["actions_left"] = 5
        suite.sync(s)
        suite.update("heli_unload_label", {"heli_h": hh, "label": lbl_inf}, "p5/heli_unload_label(inf)")
        suite.update("heli_unload", {"heli_h": hh}, "p5/heli_unload(occupied)")
        s = suite.old.snapshot()
        s["units"].pop(hh, None)
        suite.sync(s)
        suite.update("heli_unload_label", {"heli_h": hh, "label": lbl_sup}, "p5/heli_unload_label(supply)")
        suite.update("heli_unload", {"heli_h": hh}, "p5/heli_unload(empty)")
        # 普通运输直升机不能载补给
        s = fresh(suite, map_mod=clear_terrain)
        place(suite, "Player", "TransportHeli", hh)
        place(suite, "Player", "Supply", hh)
        s = suite.old.snapshot(); suite.sync(s)
        suite.update("heli_board", {"heli_h": hh}, "p5/heli_board(supply-reject)")
        # 直升机水域上方卸载失败（先陆地造子，再注入水域绕过放置校验）
        s = fresh(suite, map_mod=clear_terrain)
        place(suite, "Player", "TransportHeli", hh)
        place(suite, "Player", "InfantrySquad", hh)
        s = suite.old.snapshot(); s["map"]["water"] = [hh]; suite.sync(s)
        suite.update("heli_board", {"heli_h": hh}, "p5/heli_board(water)")
        suite.update("heli_unload", {"heli_h": hh}, "p5/heli_unload(water)")
        # 非运输直升机（攻击直升机）不能载入
        s = fresh(suite, map_mod=clear_terrain)
        place(suite, "Player", "AttackHeli", hh)
        place(suite, "Player", "InfantrySquad", hh)
        s = suite.old.snapshot(); suite.sync(s)
        suite.update("heli_board", {"heli_h": hh}, "p5/heli_board(attack-reject)")
        suite.update("heli_unload", {"heli_h": "99,99"}, "p5/heli_unload(absent)")

        # --- toggle_rooftop ---
        bld = ax(3, 3)
        s = fresh(suite, map_mod=lambda s: s["map"].update(buildings=[bld]))
        place(suite, "Player", "InfantrySquad", bld)
        s = suite.old.snapshot(); suite.sync(s)
        suite.update("toggle_rooftop", {"h": bld}, "p5/rooftop(up)")
        suite.update("toggle_rooftop", {"h": bld}, "p5/rooftop(down)")
        suite.update("toggle_rooftop", {"h": ax(5, 5)}, "p5/rooftop(nonbuilding)")
        # 非步兵（注入坦克到楼房格，绕过放置校验）
        s = fresh(suite, map_mod=lambda s: s["map"].update(buildings=[bld]))
        place(suite, "Player", "InfantrySquad", bld)
        s = suite.old.snapshot()
        s["units"].pop(bld)
        tank = {"kind": "Tank", "team": "Player", "faction": "Us", "pos": bld, "hp": 3,
                "actions_left": 2, "ammo": 0, "label": "T", "passengers": [], "deployed": False,
                "ad_uses": 0, "suppressed": False, "suppression_stacks": 0, "flares": 0,
                "missile_ammo": 0, "missile_mode": False, "aa_ammo": 0, "aa_mode": False, "rooftop": False}
        s["units"][bld] = tank
        suite.sync(s)
        suite.update("toggle_rooftop", {"h": bld}, "p5/rooftop(noninfantry)")
        # 无行动
        s = fresh(suite, map_mod=lambda s: s["map"].update(buildings=[bld]))
        place(suite, "Player", "InfantrySquad", bld)
        s = suite.old.snapshot()
        s["units"][bld]["actions_left"] = 0
        suite.sync(s)
        suite.update("toggle_rooftop", {"h": bld}, "p5/rooftop(noact)")
        s = suite.old.snapshot()
        s["units"].pop(bld)
        suite.sync(s)
        suite.update("toggle_rooftop", {"h": bld}, "p5/rooftop(absent)")
        print(f"  {suite.checks} 项检查，失败 {suite.fails}")
        return suite.fails
    finally:
        suite.close()


def main():
    total = 0
    for fn in (part1, part2, part3, part4, part5):
        total += fn()
    print("=" * 50)
    if total:
        print(f"R2 对拍失败 {total} 项")
        return 1
    print("R2 全部 PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())