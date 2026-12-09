#!/usr/bin/env python3
"""AI-B 差分对拍：旧 v2 AI 库 vs 新 Luau v2（ai.v2.init）。

旧侧 OldRules(ai_library=.../v2/libspearhead_ai.so) 走 ai_take_turn/ai_deploy；
新侧 eval 钩子 ai.test_ai_b（注入操作前快照 + 调用 v2.take_turn/deploy）。
逐步对比 logs + events + 快照。

① ai_deploy：new_deploy ×30 种子双方部署（贪心，无搜索，完全确定）。
② ai_take_turn：9 张战役图 ×4 种子（大军团 >24 → search=false 贪心路径），多回合。
   战役图预置 50~147 单位，避开旧版墙钟预算束搜索的非确定性。

用法：python3 tests/test_ai_b.py
"""
import copy
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from harness import OldRules, NewGame, diff, canonicalize

AI_LIB = "/home/qiruigao/spearhead-regiments/ai/artifacts/v2/libspearhead_ai.so"
MAPS = ["城市巷战", "城市巷战_大会战", "坚守机场", "坚守机场_夜晚_",
        "空中突袭滨海机场", "矿山攻坚战", "桥头堡之战", "突破防线", "突袭河畔小镇"]


class Suite:
    def __init__(self):
        self.old = OldRules(ai_library=AI_LIB)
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
        assert "err" not in ro, ro
        rn = self.new.command("debug_set_state", {"state": copy.deepcopy(ro["result"])})
        self.checks += 1
        if "err" in rn:
            self.fail(f"create({name})", ("err", None, rn["err"]))
            return None
        d = diff(canonicalize(ro["result"]), canonicalize(rn["result"]))
        if d:
            self.fail(f"create({name}) 注入回显", d)
        return ro["result"]

    def ai_op(self, op, team, label=None):
        """旧 ai_take_turn/ai_deploy vs 新钩子；对比 logs/events/快照。"""
        label = label or f"{op}({team})"
        prev = copy.deepcopy(self.old.snapshot())
        wire = "ai_take_turn" if op == "take_turn" else "ai_deploy"
        ro = self.old.command(wire, {"team": team})
        rn = self.new.command("eval", {
            "module": "ai.test_ai_b", "state": prev,
            "ops": [{"name": op, "team": team}],
        })
        self.checks += 1
        if "err" in ro or "err" in rn:
            if ("err" in ro) != ("err" in rn):
                self.fail(label, ("err", ro.get("err"), rn.get("err")))
            return
        r = rn["result"]["results"][0]
        d = diff(canonicalize(ro["result"]), canonicalize(r["logs"]))
        if d:
            self.fail(label + " [logs]", d)
        d = diff(canonicalize(ro.get("events", [])), canonicalize(r["events"]))
        if d:
            self.fail(label + " [events]", d)
        d = diff(canonicalize(self.old.snapshot()), canonicalize(rn["result"]["state"]))
        if d:
            self.fail(label + " [snapshot]", d)
        # 会话同步：后续 begin_turn 必须基于 AI 回合后的状态
        self.new.command("debug_set_state", {"state": copy.deepcopy(self.old.snapshot())})

    def begin_turn(self, team):
        ro = self.old.command("begin_turn", {"team": team})
        rn = self.new.command("begin_turn", {"team": team})
        self.checks += 1
        d = diff(canonicalize(self.old.snapshot()), canonicalize(self.new.snapshot()))
        if d:
            self.fail(f"begin_turn({team})", d)

    def game_over(self):
        return self.old.command("game_over")["result"]


def part1():
    print("== ① ai_deploy ×30 种子 ==")
    suite = Suite()
    try:
        for seed in range(1, 31):
            suite.create("new_deploy", {"seed": seed})
            suite.ai_op("deploy", "Player", f"deploy(seed={seed},Player)")
            suite.ai_op("deploy", "Ai", f"deploy(seed={seed},Ai)")
        print(f"  {suite.checks} 项检查，失败 {suite.fails}")
        return suite.fails
    finally:
        suite.close()


def part2():
    print("== ② ai_take_turn 战役图 ×4 种子多回合 ==")
    suite = Suite()
    try:
        root = Path(__file__).resolve().parent.parent
        for name in MAPS:
            custom = json.loads((root / "maps" / f"{name}.json").read_text())
            for seed in (42, 7, 123, 2024):
                tag = f"{name}/seed{seed}"
                s = suite.create("new_custom_deploy", {"seed": seed, "custom": custom})
                if s is None:
                    continue
                # 战役开局已 begin_turn(Player)（turn=1, phase Player）
                for turn_i in range(3):
                    if suite.game_over():
                        break
                    suite.ai_op("take_turn", "Player", f"{tag}/t{turn_i}/Player")
                    if suite.game_over():
                        break
                    suite.begin_turn("Ai")
                    suite.ai_op("take_turn", "Ai", f"{tag}/t{turn_i}/Ai")
                    suite.begin_turn("Player")
        print(f"  {suite.checks} 项检查，失败 {suite.fails}")
        return suite.fails
    finally:
        suite.close()


def main():
    fails = part1() + part2()
    print("AI-B 总结:", "ALL PASS" if fails == 0 else f"失败 {fails}")
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
