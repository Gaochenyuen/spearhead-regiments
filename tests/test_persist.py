#!/usr/bin/env python3
"""新版存档（存档+日志一体 JSON）测试。

- 存→读：快照逐字段相等（含 event_log / battle_events）。
- 续玩：读档后的新会话与未中断会话继续同样命令，结果全等（RNG 连续）。
- 拒绝旧版存档（无 lbo-save 头）与版本不符。
- 文件结构：format/version/meta/state。
"""
import copy
import json
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from harness import NewGame, diff, canonicalize


def main():
    new = NewGame()
    ctrl = NewGame()  # 未中断的对照会话
    fails = 0
    try:
        for seed in (42, 7):
            new.command("new_seeded", {"seed": seed})
            ctrl.command("new_seeded", {"seed": seed})
            for _ in range(3):
                for t in ("Player", "Ai"):
                    new.command("begin_turn", {"team": t})
                    ctrl.command("begin_turn", {"team": t})
            with tempfile.TemporaryDirectory() as td:
                p = Path(td) / "save.json"
                r = new.command("save_to_file", {"path": str(p)})
                assert "err" not in r, r
                raw = json.loads(p.read_text())
                for key in ("format", "version", "meta", "state"):
                    if key not in raw:
                        print(f"seed={seed}: 缺字段 {key}"); fails += 1
                if raw.get("format") != "lbo-save" or raw.get("version") != 1:
                    print(f"seed={seed}: 头信息错误"); fails += 1
                if not raw["state"].get("event_log"):
                    print(f"seed={seed}: 日志未随存档保存"); fails += 1

                # 读档（同一进程新会话）
                rn = new.command("load_from_file", {"path": str(p)})
                assert "err" not in rn, rn
                d = diff(canonicalize(ctrl.snapshot()), canonicalize(new.snapshot()))
                if d:
                    print(f"seed={seed}: 存读快照 FAIL {d[0]}"); fails += 1

                # 续玩：双方执行相同命令（含 AI 回合），结果应全等
                for _ in range(2):
                    for t in ("Player", "Ai"):
                        new.command("begin_turn", {"team": t})
                        ctrl.command("begin_turn", {"team": t})
                        new.command("ai_take_turn", {"team": t})
                        ctrl.command("ai_take_turn", {"team": t})
                d = diff(canonicalize(ctrl.snapshot()), canonicalize(new.snapshot()))
                if d:
                    print(f"seed={seed}: 读档续玩 FAIL {d[0]}"); fails += 1

                # 拒绝旧版存档（裸快照无 lbo-save 头）
                old_style = Path(td) / "old.json"
                old_style.write_text(json.dumps(ctrl.snapshot(), ensure_ascii=False))
                rj = new.command("load_from_file", {"path": str(old_style)})
                if "err" not in rj or "旧版" not in rj["err"]:
                    print(f"seed={seed}: 旧版存档未被拒绝: {rj}"); fails += 1

                # 拒绝版本不符
                bad = copy.deepcopy(raw)
                bad["version"] = 99
                bp = Path(td) / "bad.json"
                bp.write_text(json.dumps(bad, ensure_ascii=False))
                rb = new.command("load_from_file", {"path": str(bp)})
                if "err" not in rb or "版本" not in rb["err"]:
                    print(f"seed={seed}: 错误版本未被拒绝: {rb}"); fails += 1
    finally:
        new.close()
        ctrl.close()
    print("新版存档测试失败:", fails)
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())