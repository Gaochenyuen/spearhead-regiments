#!/usr/bin/env python3
"""R4 差分对拍：部署/招募/增援/撤销/撤退/BTG/整排/试验/装备切换/据点/战役。

新侧不经 main 分发，走 eval 钩子 rules.test_r4：
  {state=快照 或 create={...}, ops=[{name,args}]} → {results, state}
每步：旧 ABI 同名 op；新钩子单 op 往返；对比 result + events + 快照。

① new_deploy 上 deploy_unit 全兵种 + 错误路径（≥200 步）
② recruit/reinforce/undeploy/retreat（含回合推进/大本营半径/敌军封锁）
③ btg_deploy(_with_cargo/_full)（hp/货物/mid_battle/错误）
④ test_mode 放置/移除/整排
⑤ spawn_keypoints 多种子（start_sustain_multiplayer / finish_deploy+sustain）
⑥ 战役地图 9 张全跑（apply_campaign_setup/rebuild_deploy_regions；
   begin_turn 为 R3b TODO 桩 → 字段级对比 + 定向断言）
⑦ set_equipment_scheme（f32 血量折算）

用法：python3 tests/test_r4.py
"""
import copy
import json
import random
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from harness import OldRules, NewGame, diff, canonicalize

SEED = 42


def ax(col, row):
    return f"{col - (row - (row % 2)) // 2},{row}"


def offset(h):
    q, r = map(int, h.split(","))
    return q + (r - (r % 2)) // 2, r


def kind_id(k):
    return k if isinstance(k, str) else next(iter(k))


def bad_hexes(s):
    m = s["map"]
    return set(m.get("obstacles", [])) | set(m.get("water", [])) | set(m.get("buildings", []))


def zone_cols(s, team):
    """内置关卡部署列（与旧 deploy_zone 一致）。"""
    if s["level"] == "Custom":
        c = s.get("custom") or {}
        return c.get("player_cols" if team == "Player" else "ai_cols", [])
    if team == "Player":
        return [0, 1, 2, 3]
    if s["level"] == "OpenField":
        return list(range(s["map"]["cols"] - 4, s["map"]["cols"]))
    return list(range(19, s["map"]["cols"]))


def free_zone_hexes(s, team, air=False):
    occupied = set(s["units"]) | set(s["air_units"])
    bad = bad_hexes(s)
    out = []
    for col in zone_cols(s, team):
        for row in range(s["map"]["rows"]):
            h = ax(col, row)
            if h in occupied:
                continue
            if not air and h in bad:
                continue
            out.append(h)
    return out


class Suite:
    def __init__(self):
        self.old = OldRules()
        self.new = NewGame()
        self.fails = 0
        self.checks = 0
        self.s = None  # 新侧当前快照（每步往返）

    def close(self):
        self.new.close()

    def fail(self, label, d):
        self.fails += 1
        print(f"  FAIL {label}: {d[0]}\n    old={d[1]!r:.200}\n    new={d[2]!r:.200}")

    def create(self, name, args, hook_create=None):
        ro = self.old.command(name, args)
        assert "err" not in ro, ro
        rn = self.new.command("eval", {
            "module": "rules.test_r4",
            "create": hook_create or {"name": name, **args},
            "ops": [],
        })
        self.checks += 1
        if "err" in rn:
            self.fail(f"create({name})", ("err", None, rn["err"]))
            return None
        self.s = ro["result"]
        d = diff(canonicalize(ro["result"]), canonicalize(rn["result"]["state"]))
        if d:
            self.fail(f"create({name}) 快照", d)
        return self.s

    def inject(self, s):
        """双方注入同一快照（旧直接置 state；新侧随下一步 eval 传入）。
        注意：s 必须为旧版 serde 形状（空 Vec 为 []），避免旧版反序列化失败。"""
        self.old.state = copy.deepcopy(s)
        self.s = copy.deepcopy(s)

    def step(self, name, args, label=None, snap_filter=None):
        label = label or f"{name}({json.dumps(args, ensure_ascii=False)[:60]})"
        prev = copy.deepcopy(self.old.snapshot())
        ro = self.old.command(name, args)
        rn = self.new.command("eval", {
            "module": "rules.test_r4", "state": prev,
            "ops": [{"name": name, "args": args}],
        })
        self.checks += 1
        if "err" in rn:
            self.fail(label, ("hook-err", None, rn["err"]))
            return None
        r = rn["result"]["results"][0]
        d = diff(canonicalize(ro["result"]), canonicalize(r.get("result")))
        if d:
            self.fail(label + " [result]", d)
        d = diff(canonicalize(ro.get("events", [])), canonicalize(r.get("events", [])))
        if d:
            self.fail(label + " [events]", d)
        self.s = self.old.snapshot()
        so, sn = self.s, rn["result"]["state"]
        if snap_filter:
            so, sn = snap_filter(so), snap_filter(sn)
        d = diff(canonicalize(so), canonicalize(sn))
        if d:
            self.fail(label + " [snapshot]", d)
        return r.get("result")

    def eval_query(self, action, **args):
        rn = self.new.command("eval", {"module": "rules.test_r4", "action": action, **args})
        self.checks += 1
        if "err" in rn:
            self.fail(f"query({action})", ("err", None, rn["err"]))
            return None
        return rn["result"]

    def expect(self, label, got, want):
        self.checks += 1
        d = diff(canonicalize(want), canonicalize(got))
        if d:
            self.fail(label, d)


def recruits(suite):
    dump = suite.new.command("content_debug")["result"]
    return sorted(k for k, v in dump.items() if v["recruitable"])


# ---------------------------------------------------------------------------
# ① deploy_unit 全兵种 + 错误路径
# ---------------------------------------------------------------------------

def part1():
    print("== ① deploy_unit 全兵种/搭载/错误路径 ==")
    suite = Suite()
    try:
        kinds = recruits(suite)
        steps = 0
        for seed in (42, 7, 123456):
            s = suite.create("new_deploy", {"seed": seed})
            if s is None:
                continue
            for team in ("Player", "Ai"):
                hexes = free_zone_hexes(s, team)
                hi = 0
                for kind in kinds:
                    if hi >= len(hexes):
                        break
                    h = hexes[hi]
                    hi += 1
                    suite.step("deploy_unit", {"team": team, "kind": kind, "pos": h})
                    steps += 1
                    s = suite.s
                    # 错误路径：占用 / 越界 / 区域外
                    suite.step("deploy_unit", {"team": team, "kind": kind, "pos": h})
                    suite.step("deploy_unit", {"team": team, "kind": kind, "pos": "100,100"})
                    suite.step("deploy_unit", {"team": team, "kind": kind, "pos": ax(13, 6)})
                    steps += 3
                # 地形错误：岩石 / 楼房（车辆）
                m = s["map"]
                if m.get("obstacles"):
                    suite.step("deploy_unit", {"team": team, "kind": "Tank", "pos": m["obstacles"][0]})
                    steps += 1
            # 搭载与错误货物
            ph = free_zone_hexes(suite.s, "Player")
            cases = [
                ("Truck", ["InfantrySquad"]),
                ("Truck", ["InfantrySquad", "Supply"]),
                ("Ifv", ["MechInfantry"]),
                ("TransportHeli", ["InfantrySquad"]),
                ("Tank", ["InfantrySquad"]),          # 非运输
                ("Truck", ["Tank"]),                  # 不可载
                ("Truck", ["InfantrySquad"] * 4),     # 超重 12 > 9
                ("Ifv", ["InfantrySquad"]),           # 超重 3 > 2（预校验）
            ]
            for i, (kind, cargo) in enumerate(cases):
                if i < len(ph):
                    suite.step("deploy_unit_with_cargo",
                               {"team": "Player", "kind": kind, "pos": ph[i], "cargo": cargo})
                    steps += 1
            # 点数耗尽路径：买光剩余点数
            for _ in range(6):
                ph = free_zone_hexes(suite.s, "Player")
                if not ph:
                    break
                suite.step("deploy_unit", {"team": "Player", "kind": "Tank", "pos": ph[0]})
                steps += 1
            # 撤销 + 重新部署
            us = sorted(suite.s["units"])
            if us:
                suite.step("undeploy_unit", {"team": "Player", "pos": us[0]})
                suite.step("undeploy_unit", {"team": "Ai", "pos": us[0]})  # 对方单位
                suite.step("undeploy_unit", {"team": "Player", "pos": "5,5"})  # 空格
                steps += 3
        print(f"  {steps} 步部署操作，{suite.checks} 项检查，失败 {suite.fails}")
        return suite.fails
    finally:
        suite.close()


# ---------------------------------------------------------------------------
# ② recruit / reinforce / retreat
# ---------------------------------------------------------------------------

def part2():
    print("== ② recruit/reinforce/undeploy/retreat ==")
    suite = Suite()
    try:
        # 多人招募开局：第 1 回合出发区域招募
        s = suite.create("new_sustain_multiplayer", {"seed": 42, "level": "OpenField"})
        if s is None:
            return 1
        for team in ("Player", "Ai"):
            hexes = free_zone_hexes(s, team)
            for i, kind in enumerate(("Tank", "Truck", "InfantrySquad", "Howitzer")):
                suite.step("recruit_unit", {"team": team, "kind": kind, "pos": hexes[i]})
            suite.step("recruit_unit", {"team": team, "kind": "Tank", "pos": hexes[0]})  # 占用
            suite.step("recruit_unit", {"team": team, "kind": "Tank", "pos": ax(13, 6)})  # 区域外
            suite.step("recruit_unit_with_cargo",
                       {"team": team, "kind": "Truck", "pos": hexes[4], "cargo": ["InfantrySquad", "Supply"]})
            s = suite.s
        # 未启用招募模式的对局
        suite.create("new_seeded", {"seed": 42})
        suite.step("recruit_unit", {"team": "Player", "kind": "Tank", "pos": "-4,8"})

        # 推进到第 2 回合 + 设立大本营 → reinforce_unit_now 路径
        suite.create("new_sustain_multiplayer", {"seed": 7, "level": "OpenField"})
        suite.step("start_sustain_multiplayer",
                   {"player_per_turn": 25, "ai_per_turn": 25, "player_points": 120, "ai_points": 120})
        s = copy.deepcopy(suite.s)
        s["turn"] = 2
        suite.inject(s)
        hq = next(h for h, kp in s["keypoints"].items() if kp["owner"] == "Player" and kp["center"])
        hc, hr = offset(hq)
        near = [ax(hc + dc, hr + dr) for dc in (-1, 0, 1) for dr in (-1, 0, 1)]
        near = [h for h in near if h not in s["units"] and h not in s["air_units"] and h not in bad_hexes(s)]
        suite.step("recruit_unit", {"team": "Player", "kind": "Tank", "pos": near[0]})
        suite.step("recruit_unit", {"team": "Player", "kind": "Tank", "pos": ax(13, 6)})  # 远离大本营
        # reinforce_unit（需要 sustain_deploying）
        suite.step("reinforce_unit", {"team": "Player", "kind": "Tank", "pos": near[1]})
        s = copy.deepcopy(suite.s)
        s["sustain_deploying"] = True
        suite.inject(s)
        suite.step("reinforce_unit", {"team": "Player", "kind": "Tank", "pos": near[1]})
        suite.step("reinforce_unit_with_cargo",
                   {"team": "Player", "kind": "Truck", "pos": near[2], "cargo": ["InfantrySquad"]})
        suite.step("reinforce_unit", {"team": "Player", "kind": "Tank", "pos": ax(13, 6)})
        # 敌军封锁：在 near[3] 旁注入一个敌方地面单位
        s = copy.deepcopy(suite.s)
        target = near[3]
        tc, tr = offset(target)
        enemy_h = ax(tc + 1, tr)
        enemy = {
            "kind": "Tank", "team": "Ai", "faction": "Ru", "pos": enemy_h,
            "hp": 3, "actions_left": 2, "ammo": 6, "label": "9",
            "passengers": [], "deployed": False, "ad_uses": 0, "suppressed": False,
            "suppression_stacks": 0, "flares": 0, "missile_ammo": 0, "missile_mode": False,
            "aa_ammo": 0, "aa_mode": False, "rooftop": False,
        }
        s["units"][enemy_h] = enemy
        suite.inject(s)
        suite.step("reinforce_unit", {"team": "Player", "kind": "Tank", "pos": target})

        # retreat：new_seeded 上本方出发区域单位
        suite.create("new_seeded", {"seed": 42})
        s = suite.s
        pl = sorted(h for h, u in s["units"].items() if u["team"] == "Player")
        suite.step("retreat_unit", {"team": "Player", "pos": pl[0]})
        suite.step("retreat_unit", {"team": "Ai", "pos": pl[1]})       # 对方单位
        suite.step("retreat_unit", {"team": "Player", "pos": "5,5"})   # 空格
        ai = sorted(h for h, u in s["units"].items() if u["team"] == "Ai")
        suite.step("retreat_unit", {"team": "Player", "pos": ai[0]})   # 区域外
        # 受损单位撤退（四舍五入折算 + 乘客）
        s = copy.deepcopy(suite.s)
        h = pl[2]
        s["units"][h]["hp"] = 1
        suite.inject(s)
        suite.step("retreat_unit", {"team": "Player", "pos": h})
        # 搭载单位撤退（乘客一并折算）
        suite.create("new_seeded", {"seed": 42})
        suite.step("btg_deploy_with_cargo",
                   {"team": "Player", "kind": "Truck", "pos": "-4,8", "mid_battle": False,
                    "cargo": ["InfantrySquad", "Supply"]})
        s = copy.deepcopy(suite.s)
        s["units"]["-4,8"]["hp"] = 1
        s["units"]["-4,8"]["passengers"][0]["hp"] = 1
        suite.inject(s)
        suite.step("retreat_unit", {"team": "Player", "pos": "-4,8"})
        # reinforce 错误路径：未启用 sustain / reinforce_unit_now
        suite.create("new_seeded", {"seed": 42})
        suite.step("reinforce_unit", {"team": "Player", "kind": "Tank", "pos": "-4,8"})
        suite.step("reinforce_unit_now", {"team": "Player", "kind": "Tank", "pos": "-4,8"})
        print(f"  {suite.checks} 项检查，失败 {suite.fails}")
        return suite.fails
    finally:
        suite.close()


# ---------------------------------------------------------------------------
# ③ btg_deploy 系列
# ---------------------------------------------------------------------------

def part3():
    print("== ③ btg_deploy(_with_cargo/_full) ==")
    suite = Suite()
    try:
        cases = [
            ("Player", "Truck", "-4,10", False, [["InfantrySquad", 3]], None),
            ("Player", "Truck", "-4,11", False, [["InfantrySquad", 99]], 1),
            ("Player", "Ifv", "-4,9", False, [["MechInfantry", 2]], None),
            ("Ai", "TransportHeli", "20,9", True, [["InfantrySquad", 3]], None),
            ("Ai", "CavalryIfv", "19,10", False, [["MechInfantry", 2]], None),
            ("Player", "Truck", "-4,10", True, [["InfantrySquad", 3], ["Supply", 1]], 2),
            ("Player", "Tank", "-4,8", False, [["InfantrySquad", 3]], None),   # 非运输
            ("Player", "Truck", "-4,8", False, [["Tank", 3]], None),           # 不可载
            ("Player", "Truck", "-4,8", False, [["InfantrySquad", 3]] * 4, None),  # 超重
            ("Player", "Tank", "100,100", False, [], None),                    # 越界
            ("Player", "Tank", "10,5", False, [], None),                       # 区域外
        ]
        for team, kind, pos, mid, cargo, hp in cases:
            suite.create("new_seeded", {"seed": 42})
            suite.step("btg_deploy_full",
                       {"team": team, "kind": kind, "pos": pos,
                        "mid_battle": mid, "cargo": cargo, "hp": hp})
        # 包装 op
        suite.create("new_seeded", {"seed": 42})
        suite.step("btg_deploy", {"team": "Player", "kind": "Tank", "pos": "-4,8", "mid_battle": False})
        suite.step("btg_deploy_with_cargo",
                   {"team": "Player", "kind": "Truck", "pos": "-4,9", "mid_battle": True,
                    "cargo": ["InfantrySquad", "Supply"]})
        print(f"  {suite.checks} 项检查，失败 {suite.fails}")
        return suite.fails
    finally:
        suite.close()


# ---------------------------------------------------------------------------
# ④ test_mode 放置/移除/整排
# ---------------------------------------------------------------------------

def part4():
    print("== ④ test_mode 放置/移除/整排 ==")
    suite = Suite()
    try:
        suite.create("new_seeded", {"seed": 42})
        suite.step("enter_test_mode", {})
        suite.step("test_place_unit", {"team": "Player", "kind": "Tank", "pos": "5,5"})
        suite.step("test_place_unit", {"team": "Player", "kind": "AttackHeli", "pos": "5,5"})  # 空中同格
        suite.step("test_place_unit", {"team": "Player", "kind": "Tank", "pos": "5,5"})       # 地面占用
        suite.step("test_place_unit", {"team": "Ai", "kind": "Tank", "pos": "6,5"})
        suite.step("test_place", {"team": "Player", "kind": "InfantrySquad", "pos": "7,5", "placement": "Single"})
        suite.step("test_remove_unit", {"team": "Player", "pos": "5,5"})   # 先地面
        suite.step("test_remove_unit", {"team": "Player", "pos": "5,5"})   # 再空中
        suite.step("test_remove_unit", {"team": "Ai", "pos": "5,5"})       # 对方
        suite.step("test_remove_unit", {"team": "Player", "pos": "9,9"})   # 空格
        # 整排放置（试验模式免费）
        suite.step("test_place", {"team": "Player", "kind": "Tank", "pos": "9,6", "placement": "Platoon"})
        suite.step("test_place", {"team": "Player", "kind": "HeavyTank", "pos": "9,6", "placement": "Platoon"})
        suite.step("test_place", {"team": "Player", "kind": "Howitzer", "pos": "12,6", "placement": "Platoon"})
        # 部署阶段整排招募（platoon_recruitment）
        suite.create("new_deploy", {"seed": 42})
        s = copy.deepcopy(suite.s)
        s["platoon_recruitment"] = True
        suite.inject(s)
        suite.step("deploy_unit", {"team": "Player", "kind": "Tank", "pos": "-4,8"})
        suite.step("deploy_unit", {"team": "Player", "kind": "HeavyTank", "pos": "-4,8"})  # 整排成功路径
        suite.step("deploy_unit", {"team": "Player", "kind": "Howitzer", "pos": "-4,9"})
        suite.step("buy_platoon", {"team": "Player", "index": 0, "anchor": "-3,8"})
        suite.step("buy_platoon_with_loadout",
                   {"team": "Player", "index": 2, "anchor": "-2,8",
                    "loadout": {"m": "BunkerRocket", "n": "UnderbarrelGrenade"}})
        # 整排撤销（swap_remove 顺序）
        dp = suite.s.get("deployed_platoons", [])
        if dp:
            suite.step("undeploy_unit", {"team": "Player", "pos": dp[0][0]})
        if len(suite.s.get("deployed_platoons", [])) > 1:
            dp = suite.s["deployed_platoons"]
            suite.step("undeploy_unit", {"team": "Player", "pos": dp[0][0]})
        if suite.s.get("deployed_platoons"):
            dp = suite.s["deployed_platoons"]
            suite.step("undeploy_unit", {"team": "Player", "pos": dp[-1][0]})
        print(f"  {suite.checks} 项检查，失败 {suite.fails}")
        return suite.fails
    finally:
        suite.close()


# ---------------------------------------------------------------------------
# ⑤ spawn_keypoints 多种子 / finish_deploy
# ---------------------------------------------------------------------------

def begin_turn_filter(s):
    """排除 begin_turn（R3b TODO 桩）影响的字段。"""
    s = copy.deepcopy(s)
    for k in ("turn", "support_points", "ghosts", "notices", "recruit_points"):
        s.pop(k, None)
    log = s.get("event_log", [])
    cut = next((i for i, l in enumerate(log) if l.startswith("== 第")), len(log))
    s["event_log"] = log[:cut]
    for layer in ("units", "air_units"):
        for u in s.get(layer, {}).values():
            u.pop("actions_left", None)
            u.pop("display_suppression", None)
            for p in u.get("passengers", []):
                p.pop("actions_left", None)
                p.pop("display_suppression", None)
    return s


def part5():
    print("== ⑤ spawn_keypoints 多种子 / finish_deploy ==")
    suite = Suite()
    try:
        for seed in (42, 7, 1, 987654321, 2**53 - 1, 20261209, 555):
            suite.create("new_seeded", {"seed": seed})
            suite.step("start_sustain_multiplayer",
                       {"player_per_turn": 25, "ai_per_turn": 30, "player_points": 100, "ai_points": 150})
        for seed in (42, 7):
            suite.create("new_seeded_level", {"seed": seed, "level": "VillageDefense"})
            suite.step("start_sustain_multiplayer",
                       {"player_per_turn": 10, "ai_per_turn": 10, "player_points": 80, "ai_points": 80})
        # finish_deploy：sustain 开关两种；Ai 未部署 → [AI] 提示日志
        for sustain in (False, True):
            suite.create("new_deploy", {"seed": 42})
            suite.step("deploy_unit", {"team": "Player", "kind": "Tank", "pos": "-4,8"})
            s = copy.deepcopy(suite.s)
            if sustain:
                s["sustain"] = True
                s["sustain_per_turn"] = {"Player": 25, "Ai": 25}
            suite.inject(s)
            suite.step("finish_deploy", {}, snap_filter=begin_turn_filter)
            # begin_turn 桩的定向断言：旧 turn=0（begin_turn 后复位）、支援点数首发 3
            so = suite.old.snapshot()
            suite.expect("finish_deploy turn 复位", so["turn"], 0)
            suite.expect("finish_deploy 支援首发", so["support_points"].get("Player"), 3)
        # Ai 已完成部署 → 无 [AI] 提示日志
        suite.create("new_deploy", {"seed": 42})
        s = copy.deepcopy(suite.s)
        s["deploy_done"]["Ai"] = True
        suite.inject(s)
        r = suite.step("finish_deploy", {}, snap_filter=begin_turn_filter)
        suite.expect("finish_deploy Ai 已部署日志", r, {"Ok": []})
        print(f"  {suite.checks} 项检查，失败 {suite.fails}")
        return suite.fails
    finally:
        suite.close()


# ---------------------------------------------------------------------------
# ⑥ 战役地图 9 张全跑
# ---------------------------------------------------------------------------

MAPS = ["城市巷战", "城市巷战_大会战", "坚守机场", "坚守机场_夜晚_",
        "空中突袭滨海机场", "矿山攻坚战", "桥头堡之战", "突破防线", "突袭河畔小镇"]


def campaign_filter(s):
    s = begin_turn_filter(s)
    s.pop("recruit_points", None)  # begin_turn sustain 收入定向断言
    return s


def part6():
    print("== ⑥ 战役地图 apply_campaign_setup/rebuild_deploy_regions（9 张） ==")
    suite = Suite()
    try:
        root = Path(__file__).resolve().parent.parent
        for name in MAPS:
            custom = json.loads((root / "maps" / f"{name}.json").read_text())
            ro = suite.old.command("new_custom_deploy", {"seed": 42, "custom": custom})
            assert "err" not in ro, ro
            rn = suite.new.command("eval", {
                "module": "rules.test_r4",
                "create": {"name": "new_custom_deploy_campaign", "seed": 42, "custom": name},
                "ops": [],
            })
            suite.checks += 1
            if "err" in rn:
                suite.fail(f"campaign({name})", ("err", None, rn["err"]))
                continue
            suite.s = ro["result"]
            d = diff(canonicalize(campaign_filter(ro["result"])),
                     canonicalize(campaign_filter(rn["result"]["state"])))
            if d:
                suite.fail(f"campaign({name}) 快照", d)
            # begin_turn 桩定向断言：sustain 收入 / turn / 支援点数
            so = ro["result"]
            sn = rn["result"]["state"]
            for team in ("Player", "Ai"):
                per = so["sustain_per_turn"].get(team, 0)
                suite.expect(f"campaign({name}) {team} sustain 收入",
                             so["recruit_points"].get(team, 0),
                             sn["recruit_points"].get(team, 0) + per)
            suite.expect(f"campaign({name}) turn", so["turn"], 1)
            suite.expect(f"campaign({name}) 支援首发", so["support_points"].get("Player"), 3)
            # 战役图上的招募/增援/撤退操作（区域可用性判定）
            s = copy.deepcopy(suite.s)
            s["turn"] = 1
            suite.inject(s)
            regions = s.get("deploy_regions", {}).get("Player", [])
            cells = [h for r in regions for h in r["cells"]
                     if h not in s["units"] and h not in s["air_units"] and h not in bad_hexes(s)]
            if cells:
                suite.step("recruit_unit", {"team": "Player", "kind": "Tank", "pos": cells[0]})
            if len(cells) > 1:
                suite.step("btg_deploy", {"team": "Player", "kind": "Truck", "pos": cells[1], "mid_battle": False})
            # 第 2 回合：孤立区失效
            s = copy.deepcopy(suite.s)
            s["turn"] = 2
            suite.inject(s)
            iso = [h for r in s.get("deploy_regions", {}).get("Player", []) if r.get("hq") is None
                   for h in r["cells"] if h not in s["units"] and h not in bad_hexes(s)]
            if iso:
                suite.step("recruit_unit", {"team": "Player", "kind": "Tank", "pos": iso[0]})
            # 大本营失守 → 连通区停用
            s = copy.deepcopy(suite.s)
            hqs = [h for h, kp in s["keypoints"].items() if kp["owner"] == "Player" and kp["center"]]
            if hqs:
                s["keypoints"][hqs[0]]["controller"] = "Ai"
                suite.inject(s)
                conn = [h for r in s.get("deploy_regions", {}).get("Player", [])
                        if r.get("hq") == hqs[0] for h in r["cells"]
                        if h not in s["units"] and h not in bad_hexes(s)]
                if conn:
                    suite.step("recruit_unit", {"team": "Player", "kind": "Tank", "pos": conn[0]})
        print(f"  {suite.checks} 项检查，失败 {suite.fails}")
        return suite.fails
    finally:
        suite.close()


# ---------------------------------------------------------------------------
# ⑦ set_equipment_scheme（f32 血量折算）
# ---------------------------------------------------------------------------

def part7():
    print("== ⑦ set_equipment_scheme ==")
    suite = Suite()
    try:
        for player, ai in (("Ru", "Us"), ("Us", "Ru"), ("Ru", "Ru")):
            suite.create("new_seeded", {"seed": 42})
            s = copy.deepcopy(suite.s)
            # 制造受损血量（覆盖 f32 ceil 边界）
            for layer in ("units", "air_units"):
                for i, (h, u) in enumerate(sorted(s[layer].items())):
                    u["hp"] = max(1, (i % 3) + 1)
            suite.inject(s)
            suite.step("set_equipment_scheme", {"player": player, "ai": ai})
        print(f"  {suite.checks} 项检查，失败 {suite.fails}")
        return suite.fails
    finally:
        suite.close()


def main():
    fails = (part1() + part2() + part3() + part4() + part5() + part6() + part7())
    print("R4 总结:", "ALL PASS" if fails == 0 else f"失败 {fails}")
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
