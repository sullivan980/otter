#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""OTTER_SELFTEST=orphans-fixture 输出断言（只读，fixture 只写 /tmp）。

fixture 覆盖三类 ~/Library 条目：
- 可匹配（bundleId / 名称 / TeamID+group 前缀）→ 必须被排除，不进结果；
- 不可匹配 → 高置信度（默认勾选）；
- 系统前缀（com.apple.* / org.cups.*）→ 低置信度，默认不勾选。
"""
import json
import sys

EXPECTED_HIGH = ["com.example.ghostapp", "com.example.ghostapp.savedState", "legacy-tool-runner"]
EXPECTED_LOW = ["com.apple.Safari", "org.cups.cupsd.plist"]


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
        print("[FAIL] orphans-fixture 自测输出不是合法 JSON；原始输出末尾：")
        print(raw[-400:])
        return 1

    high = obj.get("high")
    low = obj.get("low")
    ok(obj.get("mode") == "orphans-fixture",
       'mode 必须为 "orphans-fixture"（实际：%r）' % (obj.get("mode"),))
    ok(obj.get("ok") is True, "fixture 自报 ok=true（high=%r low=%r）" % (high, low))
    ok(isinstance(high, list) and high == EXPECTED_HIGH,
       "高置信组恰为不可匹配的三项（预期 %r，实际 %r）" % (EXPECTED_HIGH, high))
    ok(isinstance(low, list) and low == EXPECTED_LOW,
       "低置信组恰为系统前缀两项（预期 %r，实际 %r）" % (EXPECTED_LOW, low))
    ok(obj.get("highCount") == 3 and obj.get("lowCount") == 2,
       "高/低置信计数为 3/2（实际 %r/%r）" % (obj.get("highCount"), obj.get("lowCount")))
    ok(obj.get("matchedExcluded") is True,
       "可匹配条目（bundleId / 名称 / TeamID group）未出现在结果中")
    ok(obj.get("defaultSelectionHighOnly") is True,
       "默认只勾选高置信组，低置信度默认不勾选")
    ok(obj.get("allBytesPositive") is True, "每项体积都 > 0（真实统计，不是占位）")
    ok(obj.get("allUnderFixtureHome") is True, "所有结果路径都在 fixture home 下（未扫真实 ~/Library）")
    total = obj.get("totalBytes")
    hi = obj.get("highBytes")
    lo = obj.get("lowBytes")
    ok(is_num(total) and is_num(hi) and is_num(lo) and total == hi + lo,
       "总量 = 高置信 + 低置信（%r vs %r + %r）" % (total, hi, lo))
    ok(obj.get("installedApps") == 1, "fixture 内只识别到 1 个已装应用（实际 %r）" % (obj.get("installedApps"),))
    ok(is_num(obj.get("scannedDirs")) and obj.get("scannedDirs") >= 6,
       "至少扫描 6 个约定目录（实际 %r）" % (obj.get("scannedDirs"),))
    ok(obj.get("usedSystemPrefixRule") is True, "启用了系统前缀分级规则")

    print("[INFO] 原始自测输出：%s" % raw.strip()[-400:])
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())