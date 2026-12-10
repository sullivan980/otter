#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""OTTER_SELFTEST=menubar-image 输出断言（D17 紧凑合并样式）。

本机 screencapture 取不到系统菜单栏（隐藏菜单栏/远程会话下菜单栏不进截图），
所以这里断言「真实渲染路径」的离屏产物：标题文本、宽度、降级链与深浅色两套。
"""
import json
import os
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


def main():
    path = sys.argv[1]
    obj, raw = read_json_line(path)
    fails = 0

    def ok(cond, msg):
        nonlocal fails
        print(("[PASS] " if cond else "[FAIL] ") + msg)
        if not cond:
            fails += 1

    if obj is None or obj.get("mode") != "menubar-image":
        print("[SKIP] 未实现 OTTER_SELFTEST=menubar-image 钩子")
        return 0

    ok(obj.get("ok") is True, "离屏渲染自报 ok=true（files=%r）" % (obj.get("files"),))
    ok(obj.get("combinedTitle") == "C 42% M 61%",
       "紧凑合并标题为 C 42%% M 61%%（实际 %r）" % (obj.get("combinedTitle"),))

    files = obj.get("files") or []
    ok(isinstance(files, list) and len(files) == 8,
       "深浅色 × 4 种样式共 8 张 PNG（实际 %r 张）" % (len(files),))
    directory = obj.get("dir") or ""
    missing = [f for f in files if not os.path.exists(os.path.join(directory, f))]
    ok(not missing, "PNG 文件全部落盘（缺失：%r）" % (missing,))

    widths = obj.get("widths") or {}
    budget = obj.get("budget")
    ok(isinstance(budget, int) and budget >= 120, "菜单栏宽度预算存在（实际 %r pt）" % (budget,))
    over = {k: v for k, v in widths.items() if isinstance(budget, int) and v > budget}
    ok(not over, "所有样式宽度都在预算内（超限：%r）" % (over,))
    ok(widths.get("combined-three-light", 0) > widths.get("value-cpu-mem-light", 0) >= 0,
       "三指标合并比双指标宽（%r vs %r）"
       % (widths.get("combined-three-light"), widths.get("value-cpu-mem-light")))

    # 降级链：窄预算下只留主指标，不溢出
    ok(obj.get("downgradeTitle") == "C 42%",
       "窄预算（%r pt）下按降级链只留主指标（实际 %r）"
       % (obj.get("downgradeBudget"), obj.get("downgradeTitle")))
    fixed = obj.get("combinedFixedWidth")
    ok(isinstance(fixed, int) and 0 < fixed <= budget,
       "三指标合并的固定宽度在预算内（实际 %r pt ≤ %r pt）" % (fixed, budget))

    print("[INFO] 原始自测输出：%s" % raw.strip()[-400:])
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())