#!/usr/bin/env python3
"""AI-A 差分：旧 legacy AI 库 vs 新 Luau ai.legacy。"""
import copy
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from harness import OldRules, NewGame, diff, canonicalize

AI_LIB = "/home/qiruigao/spearhead-regiments/ai/artifacts/legacy/libspearhead_ai.so"
MAPS = ["城市巷战", "坚守机场", "矿山攻坚战", "突破防线", "突袭河畔小镇"]


def main():
    old = OldRules(ai_library=AI_LIB)
    new = NewGame()
    fails = checks = 0
    try:
        # ① ai_deploy 多种子
        for seed in (1, 7, 42, 99, 12345):
            old.command("new_deploy", {"seed": seed})
            ro = old.command("ai_deploy", {"team": "Ai"})
            pre = copy.deepcopy(old.state)
            new.command("new_deploy", {"seed": seed})
            rn = new.command("eval", {"module": "ai.test_ai_a", "state": pre,
                                      "ops": [{"name": "deploy", "team": "Ai"}]})
            checks += 1
            if "err" in rn:
                print("eval err:", rn["err"][:160]); fails += 1; continue
            d = diff(canonicalize(ro.get("events", [])), canonicalize(rn["result"]["results"][0]["events"]))
            if d: print(f"deploy seed={seed} events FAIL"); fails += 1
            d = diff(canonicalize(old.snapshot()), canonicalize(rn["result"]["state"]))
            if d: print(f"deploy seed={seed} state FAIL {d[0]}"); fails += 1
        # ② ai_take_turn：部署完成后玩家阶段
        import json
        maps = json.load(open("/tmp/old_maps.json"))
        for name in MAPS:
            for seed in (7, 42):
                custom = maps[name]["custom"]
                old.command("new_custom_deploy", {"seed": seed, "custom": custom})
                for _ in range(2):
                    old.command("ai_deploy", {"team": "Player"})
                    old.command("ai_deploy", {"team": "Ai"})
                old.command("finish_deploy")
                pre = copy.deepcopy(old.state)
                ro = old.command("ai_take_turn", {"team": "Player"})
                new.command("load_from_file", {"path": "/dev/null"}) if False else None
                rn = new.command("eval", {"module": "ai.test_ai_a", "state": pre,
                                          "ops": [{"name": "take_turn", "team": "Player"}]})
                checks += 1
                if "err" in rn:
                    print(f"take_turn {name}/{seed} eval err:", rn["err"][:140]); fails += 1; continue
                res = rn["result"]["results"][0]
                d = diff(canonicalize(ro.get("events", [])), canonicalize(res["events"]))
                if d: print(f"take_turn {name}/{seed} events FAIL"); fails += 1
                d = diff(canonicalize(old.snapshot()), canonicalize(rn["result"]["state"]))
                if d: print(f"take_turn {name}/{seed} state FAIL {d[0]}"); fails += 1
    finally:
        new.close()
    print(f"AI-A: {checks} 项, 失败 {fails}")
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
