#!/usr/bin/env python3
"""R3b 差分对拍：回合推进 / 战术支援全链路 / 战役开局 / 难度经济 / 查询。

新侧经 main 分发（R3b 已接线全部 ops），与旧 ABI 同名 op 逐步对比
result + 快照 + ui_events。

① begin_turn 多种子多回合（压制结算/烟雾衰减/接触清空/sustain 收入/幽灵）
② call_support → begin_turn resolve 全链路（炮兵/烟幕/机炮/制导炸弹；
   AA 拦截 ready/unready、攻击机受损/击落、surcharge 涨价、多支援结算优先级）
③ 9 张战役图 new_custom_deploy 全量快照差分（state 战役分支 + begin_turn）
④ finish_deploy 全量对比（含 sustain 据点 RNG）
⑤ apply_difficulty_start/set_difficulty_live（自定义难度表 + 内置关卡）
⑥ 查询：game_over/is_draw/can_retreat/defense_triggered/sustain_assault_ready/
   purchase_cost/formation_anchors/test_placement_anchors/support_blast/
   validate_support/direct_hit_rate/aa_weapons_covering/suppression_rate

用法：python3 tests/test_r3b.py
"""
import copy
import json
import random
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from harness import OldRules, NewGame, diff, canonicalize

MAPS = ["城市巷战", "城市巷战_大会战", "坚守机场", "坚守机场_夜晚_",
        "空中突袭滨海机场", "矿山攻坚战", "桥头堡之战", "突破防线", "突袭河畔小镇"]


def ax(col, row):
    return f"{col - (row - (row % 2)) // 2},{row}"


def offset(h):
    q, r = map(int, h.split(","))
    return q + (r - (r % 2)) // 2, r


def kind_id(u):
    k = u["kind"]
    return k if isinstance(k, str) else next(iter(k))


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

    def create(self, name, args):
        ro = self.old.command(name, args)
        rn = self.new.command(name, args)
        self.checks += 1
        if "err" in ro or "err" in rn:
            if ("err" in ro) != ("err" in rn):
                self.fail(f"create({name})", ("err", ro.get("err"), rn.get("err")))
            return None
        d = diff(canonicalize(ro["result"]), canonicalize(rn["result"]))
        if d:
            self.fail(f"create({name}) 快照", d)
        return ro["result"]

    def inject(self, s):
        self.old.state = copy.deepcopy(s)
        rn = self.new.command("debug_set_state", {"state": copy.deepcopy(s)})
        self.checks += 1
        if "err" in rn:
            self.fail("inject", ("err", None, rn["err"]))
            return
        d = diff(canonicalize(s), canonicalize(rn["result"]))
        if d:
            self.fail("inject 回显", d)

    def update(self, name, args, label=None):
        label = label or f"{name}({json.dumps(args, ensure_ascii=False)[:60]})"
        ro = self.old.command(name, args)
        rn = self.new.command(name, args)
        self.checks += 1
        if ("err" in ro) != ("err" in rn):
            self.fail(label, ("protocol-err", ro.get("err"), rn.get("err")))
            return None
        if "err" in ro:
            return None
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
        return ro["result"]

    def query(self, name, args, label=None):
        label = label or f"{name}({json.dumps(args, ensure_ascii=False)[:60]})"
        ro = self.old.command(name, args)
        rn = self.new.command(name, args)
        self.checks += 1
        if ("err" in ro) != ("err" in rn):
            self.fail(label, ("protocol-err", ro.get("err"), rn.get("err")))
            return None
        if "err" in ro:
            return None
        d = diff(canonicalize(ro["result"]), canonicalize(rn["result"]))
        if d:
            self.fail(label, d)
        return ro["result"]

    def expect(self, label, got, want):
        self.checks += 1
        d = diff(canonicalize(want), canonicalize(got))
        if d:
            self.fail(label, d)


def find_units(s, team, kind=None):
    out = []
    for layer in ("units", "air_units"):
        for h, u in s[layer].items():
            if u["team"] == team and (kind is None or kind_id(u) == kind):
                out.append((h, u))
    return out


def copy_unit_at(s, u, h, label=None):
    """把单位 u 复制到快照 s 的 h 格（地面层），返回新单位。"""
    c = copy.deepcopy(u)
    c["pos"] = h
    if label:
        c["label"] = label
    s["units"][h] = c
    return c


# ---------------------------------------------------------------------------
# ① begin_turn 多种子多回合
# ---------------------------------------------------------------------------

def part1():
    print("== ① begin_turn 多种子多回合 ==")
    suite = Suite()
    try:
        for seed in (42, 7, 987654321):
            suite.create("new_seeded", {"seed": seed})
            rng = random.Random(seed)
            for turn_i in range(12):
                team = "Player" if turn_i % 2 == 0 else "Ai"
                # 周期性注入：压制/烟雾/接触发现
                if turn_i in (2, 5, 8):
                    s = copy.deepcopy(suite.old.snapshot())
                    for layer in ("units", "air_units"):
                        for i, (h, u) in enumerate(sorted(s[layer].items())):
                            if i % 3 == turn_i % 3:
                                u["suppression_stacks"] = (i % 2) + 1
                                u["suppressed"] = True
                    s["smoke"] = {ax(10, 5): 2, ax(12, 6): 1}
                    ai = find_units(s, "Ai")
                    if ai:
                        s["revealed_by_contact"] = {"Player": [ai[0][0]]}
                    suite.inject(s)
                suite.update("begin_turn", {"team": team})
        # sustain 模式：每回合部署点数 + 据点
        for seed in (42, 7):
            suite.create("new_seeded", {"seed": seed})
            suite.update("start_sustain_multiplayer",
                         {"player_per_turn": 25, "ai_per_turn": 30,
                          "player_points": 100, "ai_points": 150})
            for turn_i in range(8):
                team = "Player" if turn_i % 2 == 0 else "Ai"
                suite.update("begin_turn", {"team": team})
        print(f"  {suite.checks} 项检查，失败 {suite.fails}")
        return suite.fails
    finally:
        suite.close()


# ---------------------------------------------------------------------------
# ② call_support → resolve 全链路
# ---------------------------------------------------------------------------

def aa_setup(suite, seed, n_aa=2, ready=True):
    """造局面：敌方 AaLauncher 布在目标附近；返回 (目标 hex, 快照)。"""
    suite.create("new_seeded", {"seed": seed})
    s = copy.deepcopy(suite.old.snapshot())
    s["support_points"] = {"Player": 100, "Ai": 100}
    # 目标：中部空格
    target = ax(13, 6)
    # 找 Ai AaLauncher 模板
    aa = find_units(s, "Ai", "AaLauncher")
    if not aa:
        return None, None
    tmpl = aa[0][1]
    tc, tr = offset(target)
    spots = [ax(tc + 1, tr), ax(tc - 1, tr), ax(tc, tr + 1), ax(tc, tr - 1)]
    for i in range(n_aa):
        h = spots[i % len(spots)]
        if h in s["units"] or h in s["air_units"]:
            continue
        c = copy_unit_at(s, tmpl, h, label=chr(0x24B6 + i))
        c["actions_left"] = 2 if ready else 0
        c["suppression_stacks"] = 0 if ready else 1
        c["suppressed"] = not ready
    # 目标附近放几个敌方地面单位供打击
    victims = find_units(s, "Ai", "Tank")
    for i, (h, u) in enumerate(victims[:3]):
        nh = ax(tc + (i - 1), tr + 2)
        if nh not in s["units"] and nh not in s["air_units"]:
            del s["units"][h]
            copy_unit_at(s, u, nh)
    suite.inject(s)
    return target, s


def part2():
    print("== ② call_support → resolve 全链路 ==")
    suite = Suite()
    try:
        # 基础四种支援
        for kind in ("Artillery", "ArtillerySmoke", "GunRun", "GuidedBomb"):
            target, s = aa_setup(suite, 42, n_aa=0)
            if target is None:
                continue
            suite.update("call_support", {"team": "Player", "kind": kind, "target": target})
            suite.update("begin_turn", {"team": "Player"})
        # AA 拦截：ready / unready / 多件
        for seed in (1, 2, 3, 5, 8, 13, 21, 34):
            for n_aa, ready in ((1, True), (2, True), (2, False), (3, True)):
                target, s = aa_setup(suite, seed, n_aa=n_aa, ready=ready)
                if target is None:
                    continue
                suite.update("call_support", {"team": "Player", "kind": "GunRun", "target": target})
                suite.update("begin_turn", {"team": "Player"})
        # 多支援同回合结算优先级（机炮先叫、炮兵后叫 → 炮兵先结算）
        target, s = aa_setup(suite, 42, n_aa=1)
        if target is not None:
            suite.update("call_support", {"team": "Player", "kind": "GunRun", "target": target})
            suite.update("call_support", {"team": "Player", "kind": "Artillery", "target": target})
            suite.update("call_support", {"team": "Player", "kind": "GuidedBomb", "target": ax(14, 6)})
            suite.update("begin_turn", {"team": "Player"})
        # surcharge 涨价：找受损/击落种子，验证下次呼叫费用与错误文案
        found = {"damaged": False, "lost": False}
        for seed in range(1, 40):
            if all(found.values()):
                break
            target, s = aa_setup(suite, seed, n_aa=3)
            if target is None:
                continue
            suite.update("call_support", {"team": "Player", "kind": "GunRun", "target": target})
            suite.update("begin_turn", {"team": "Player"})
            sur = suite.old.snapshot()["support_surcharge"].get("Player", {}).get("GunRun", 1.0)
            tag = "lost" if sur >= 2.0 else ("damaged" if sur > 1.0 else None)
            if tag and not found[tag]:
                found[tag] = True
                # 涨价后的呼叫（点数足够）与点数不足错误文案
                suite.update("call_support", {"team": "Player", "kind": "GunRun", "target": target})
                s = copy.deepcopy(suite.old.snapshot())
                s["support_points"]["Player"] = 1
                suite.inject(s)
                suite.update("call_support", {"team": "Player", "kind": "GunRun", "target": target})
        suite.expect("surcharge 覆盖", found, {"damaged": True, "lost": True})
        # 错误路径：部署阶段 / 已结束 / 越界 / 点数不足
        suite.create("new_deploy", {"seed": 42})
        suite.update("call_support", {"team": "Player", "kind": "Artillery", "target": "5,5"})
        suite.create("new_seeded", {"seed": 42})
        s = copy.deepcopy(suite.old.snapshot())
        s["winner"] = "Ai"
        suite.inject(s)
        suite.update("call_support", {"team": "Player", "kind": "Artillery", "target": "5,5"})
        s = copy.deepcopy(suite.old.snapshot())
        s["winner"] = None
        s["support_points"] = {"Player": 0}
        suite.inject(s)
        suite.update("call_support", {"team": "Player", "kind": "Artillery", "target": "5,5"})
        suite.update("call_support", {"team": "Player", "kind": "Artillery", "target": "100,100"})
        # 试验模式免费
        suite.create("new_seeded", {"seed": 42})
        suite.update("enter_test_mode", {})
        suite.update("call_support", {"team": "Player", "kind": "GuidedBomb", "target": "13,6"})
        suite.update("begin_turn", {"team": "Player"})
        print(f"  {suite.checks} 项检查，失败 {suite.fails}")
        return suite.fails
    finally:
        suite.close()


# ---------------------------------------------------------------------------
# ③ 战役地图全量快照
# ---------------------------------------------------------------------------

def part3():
    print("== ③ 9 张战役图 new_custom_deploy 全量快照 ==")
    suite = Suite()
    try:
        root = Path(__file__).resolve().parent.parent
        for name in MAPS:
            custom = json.loads((root / "maps" / f"{name}.json").read_text())
            for seed in (42, 7):
                suite.create("new_custom_deploy", {"seed": seed, "custom": custom})
        print(f"  {suite.checks} 项检查，失败 {suite.fails}")
        return suite.fails
    finally:
        suite.close()


# ---------------------------------------------------------------------------
# ④ finish_deploy 全量对比
# ---------------------------------------------------------------------------

def part4():
    print("== ④ finish_deploy 全量对比 ==")
    suite = Suite()
    try:
        for sustain in (False, True):
            suite.create("new_deploy", {"seed": 42})
            suite.update("deploy_unit", {"team": "Player", "kind": "Tank", "pos": "-4,8"})
            suite.update("deploy_unit", {"team": "Ai", "kind": "Tank", "pos": "23,8"})
            s = copy.deepcopy(suite.old.snapshot())
            if sustain:
                s["sustain"] = True
                s["sustain_per_turn"] = {"Player": 25, "Ai": 25}
            suite.inject(s)
            suite.update("finish_deploy", {})
            suite.update("begin_turn", {"team": "Ai"})
            suite.update("begin_turn", {"team": "Player"})
        # Ai 已完成部署 → 无 [AI] 日志
        suite.create("new_deploy", {"seed": 42})
        s = copy.deepcopy(suite.old.snapshot())
        s["deploy_done"]["Ai"] = True
        suite.inject(s)
        suite.update("finish_deploy", {})
        print(f"  {suite.checks} 项检查，失败 {suite.fails}")
        return suite.fails
    finally:
        suite.close()


# ---------------------------------------------------------------------------
# ⑤ 难度经济
# ---------------------------------------------------------------------------

def part5():
    print("== ⑤ apply_difficulty_start/set_difficulty_live ==")
    suite = Suite()
    try:
        custom = {
            "name": "r3b难度", "cols": 12, "rows": 8,
            "obstacles": [], "forests": [], "buildings": [],
            "player_cols": [0, 1], "ai_cols": [10, 11],
            "player_points": 80, "ai_points": 120,
            "player_income": 10, "ai_income": 10,
            "difficulty": {
                "Recruit": {"player_points": 60, "ai_points": 150, "player_income": 8, "ai_income": 12, "support_income": 1},
                "Veteran": {"player_points": 100, "ai_points": 90, "player_income": 12, "ai_income": 8, "support_income": 3},
            },
        }
        for diff_name in ("Recruit", "Regular", "Veteran", "Elite"):
            suite.create("new_custom_deploy", {"seed": 42, "custom": custom})
            suite.update("apply_difficulty_start", {"difficulty": diff_name})
            suite.update("enable_sustain", {"player_per_turn": 5, "ai_per_turn": 5})
            suite.update("set_difficulty_live", {"difficulty": diff_name})
            suite.update("begin_turn", {"team": "Player"})
        for level in ("OpenField", "VillageDefense"):
            suite.create("new_seeded_level", {"seed": 42, "level": level})
            suite.update("apply_difficulty_start", {"difficulty": "Elite"})
            suite.update("set_difficulty_live", {"difficulty": "Recruit"})
        print(f"  {suite.checks} 项检查，失败 {suite.fails}")
        return suite.fails
    finally:
        suite.close()


# ---------------------------------------------------------------------------
# ⑥ 查询
# ---------------------------------------------------------------------------

def part6():
    print("== ⑥ 查询面 ==")
    suite = Suite()
    try:
        suite.create("new_seeded", {"seed": 42})
        s = suite.old.snapshot()
        suite.query("game_over", {})
        suite.query("is_draw", {})
        pl = find_units(s, "Player")
        ai = find_units(s, "Ai")
        suite.query("can_retreat", {"team": "Player", "pos": pl[0][0]})
        suite.query("can_retreat", {"team": "Player", "pos": ai[0][0]})
        suite.query("defense_triggered", {"team": "Player"})
        suite.query("sustain_assault_ready", {"team": "Player"})
        for kind in ("Artillery", "ArtillerySmoke", "GunRun", "GuidedBomb"):
            suite.query("support_blast", {"kind": kind, "center": ax(13, 6)})
            suite.query("validate_support", {"team": "Player", "kind": kind, "target": ax(13, 6)})
        suite.query("purchase_cost", {"team": "Player", "kind": "Tank", "cargo": []})
        suite.query("purchase_cost", {"team": "Player", "kind": "Truck", "cargo": ["InfantrySquad", "Supply"]})
        suite.query("purchase_cost", {"team": "Ai", "kind": "CavalryIfv", "cargo": []})
        suite.query("formation_anchors", {"team": "Player", "index": 0})
        # is_draw 触发 / 期限豁免
        s = copy.deepcopy(suite.old.snapshot())
        s["turn"] = 25
        s["last_kill_turn"] = 0
        suite.inject(s)
        suite.query("is_draw", {})
        s = copy.deepcopy(suite.old.snapshot())
        s["keypoints"] = {ax(5, 5): {"owner": "Player", "controller": "Player", "center": False}}
        s["custom"] = {"name": "x", "cols": 27, "rows": 13, "obstacles": [], "forests": [],
                       "buildings": [], "player_cols": [0], "ai_cols": [26],
                       "player_points": 100, "ai_points": 100,
                       "player_income": 10, "ai_income": 10, "campaign": False,
                       "time_of_day": "day",
                       "player_victory": {"mode": "hold_all_at_turn", "turn": 30}}
        s["level"] = "Custom"
        suite.inject(s)
        suite.query("is_draw", {})
        # defense_triggered / sustain_assault_ready 触发
        suite.create("new_seeded", {"seed": 42})
        suite.update("start_sustain_multiplayer",
                     {"player_per_turn": 25, "ai_per_turn": 25, "player_points": 100, "ai_points": 100})
        s = copy.deepcopy(suite.old.snapshot())
        s["killed_value"] = {"Ai": 95}
        suite.inject(s)
        suite.query("sustain_assault_ready", {"team": "Player"})
        suite.query("defense_triggered", {"team": "Player"})
        # test_placement_anchors / formation_anchors（试验模式）
        suite.update("enter_test_mode", {})
        suite.query("test_placement_anchors", {"team": "Player", "kind": "Tank", "placement": "Single"})
        suite.query("test_placement_anchors", {"team": "Player", "kind": "HeavyTank", "placement": "Platoon"})
        suite.query("formation_anchors", {"team": "Player", "index": 4})
        # purchase_cost 整排模式
        s = copy.deepcopy(suite.old.snapshot())
        s["platoon_recruitment"] = True
        suite.inject(s)
        suite.query("purchase_cost", {"team": "Player", "kind": "HeavyTank", "cargo": []})
        suite.query("purchase_cost", {"team": "Player", "kind": "HeavyTank", "cargo": ["InfantrySquad"]})
        # direct_hit_rate / suppression_rate / aa_weapons_covering
        suite.create("new_seeded", {"seed": 42})
        s = suite.old.snapshot()
        rng = random.Random(7)
        units = find_units(s, "Player") + find_units(s, "Ai")
        for _ in range(20):
            (ha, ua), (hb, ub) = rng.choice(units), rng.choice(units)
            if ua["team"] == ub["team"]:
                continue
            suite.query("direct_hit_rate",
                        {"attacker_h": ha, "attacker": ua, "target": ub, "target_h": hb,
                         "use_flares": rng.random() < 0.5, "maneuver_evasion": rng.random() < 0.5})
            suite.query("suppression_rate", {"target": ub, "target_h": hb, "base": 100})
        for kind in ("GunRun", "GuidedBomb"):
            suite.query("aa_weapons_covering",
                        {"center": ax(24, 4), "caller": "Player", "viewer": None, "kind": kind})
            suite.query("aa_shooters_covering",
                        {"center": ax(24, 4), "caller": "Player", "viewer": "Player", "kind": kind})
        print(f"  {suite.checks} 项检查，失败 {suite.fails}")
        return suite.fails
    finally:
        suite.close()


def main():
    fails = part1() + part2() + part3() + part4() + part5() + part6()
    print("R3b 总结:", "ALL PASS" if fails == 0 else f"失败 {fails}")
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
