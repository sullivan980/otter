#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""OTTER_SELFTEST=uninstall-fixture 输出断言（只操作 /tmp 假 app 与假 home）。

判定：枚举到 1 个假 app；扫描出 ≥7 项残留（app/agent/cache/data/prefs/logs/state）；
全部移入废纸篓（trashed == leftovers）、应用本体消失、无错误。
"""
import json
import sys


def read_json_line(path):
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as fh:
            raw = fh.read()
    except OSError as exc:
        print("[FAIL] 无法读取自测输出：%s" % exc)
        return None, ""
    for line in reversed(raw.splitlines()):
        line = line.strip()
        if line.startswith("{"):
            try:
                return json.loads(line), raw
            except json.JSONDecodeError:
                continue
    return None, raw


def is_num(value):
    return isinstance(value, (int, float)) and not isinstance(value, bool)


def main():
    path = sys.argv[1]
    obj, raw = read_json_line(path)
    fails = 0

    def ok(cond, msg):
        nonlocal fails
        print(("[PASS] " if cond else "[FAIL] ") + msg)
        if not cond:
            fails += 1

    if obj is None:
        print("[FAIL] uninstall-fixture 自测输出不是合法 JSON；原始输出末尾：")
        print(raw[-400:])
        return 1

    ok(obj.get("mode") == "uninstall-fixture",
       'mode 必须为 "uninstall-fixture"（实际：%r）' % (obj.get("mode"),))
    ok(obj.get("ok") is True, "fixture 全流程自报 ok=true（error：%r）" % (obj.get("error"),))
    apps = obj.get("apps")
    ok(is_num(apps) and int(apps) == 1, "枚举到 1 个假 app（实际 %r）" % (apps,))
    leftovers = obj.get("leftovers")
    ok(is_num(leftovers) and leftovers >= 7, "扫描出 ≥7 项残留（实际 %r）" % (leftovers,))
    kinds = obj.get("kinds")
    if isinstance(kinds, dict):
        ok(kinds.get("app") == 1, "残留含 app 本体（kinds=%r）" % (kinds,))
        ok(kinds.get("agent") == 1, "残留含 LaunchAgent（kinds=%r）" % (kinds,))
        for kind in ("cache", "data", "prefs", "logs", "state"):
            ok(kinds.get(kind) == 1, "残留含 %s（kinds=%r）" % (kind, kinds))
        if is_num(leftovers):
            ok(sum(v for v in kinds.values() if is_num(v)) == leftovers,
               "kinds 计数之和等于 leftovers（%r vs %r）" % (kinds, leftovers))
    else:
        ok(False, "缺少 kinds 分类计数（实际 %r）" % (kinds,))
    trashed = obj.get("trashed")
    ok(is_num(trashed) and leftovers is not None and trashed == leftovers,
       "全部残留移入废纸篓（trashed=%r，leftovers=%r）" % (trashed, leftovers))
    ok(obj.get("appGone") is True, "假 app 本体已不在原路径（appGone=%r）" % (obj.get("appGone"),))
    ok(not obj.get("error"), "无移入废纸篓错误（error=%r）" % (obj.get("error"),))

    print("[INFO] 原始自测输出：%s" % raw.strip()[-400:])
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())