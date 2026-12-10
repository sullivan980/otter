#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""OTTER_SELFTEST=battery 输出断言（IOKit 只读一次，不轮询）。

有电池机型：循环次数 / 最大容量% / 温度（可能拿不到）/ 是否充电 字段合理。
台式机无电池：present=false、ok=true（UI 会整块隐藏），不视为失败。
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
        print("[FAIL] battery 自测输出不是合法 JSON；原始输出末尾：")
        print(raw[-400:])
        return 1

    if obj.get("mode") != "battery":
        print("[SKIP] 未实现 OTTER_SELFTEST=battery 钩子")
        return 0

    ok(obj.get("ok") is True, "battery 自报 ok=true（present=%r）" % (obj.get("present"),))
    ok(isinstance(obj.get("present"), bool), "present 是布尔值（实际 %r）" % (obj.get("present"),))
    ok(is_num(obj.get("duration_ms")) and obj.get("duration_ms") >= 0,
       "记录读取耗时（按需一次读取，实际 %r ms）" % (obj.get("duration_ms"),))

    if obj.get("present") is True:
        cycle = obj.get("cycleCount")
        ok(is_num(cycle) and 0 <= cycle < 100000, "循环次数合理（实际 %r）" % (cycle,))
        cap = obj.get("maxCapacityPercent")
        ok(is_num(cap) and 0 <= cap <= 100,
           "最大容量百分比在 0…100（实际 %r）" % (cap,))
        available = obj.get("temperatureAvailable")
        temp = obj.get("temperatureCelsius")
        ok(isinstance(available, bool), "temperatureAvailable 是布尔值（实际 %r）" % (available,))
        if available:
            ok(is_num(temp) and 0 < temp < 120, "有温度时数值合理（实际 %r ℃）" % (temp,))
        else:
            ok(not is_num(temp) or temp < 0, "拿不到温度时标记为不可用（实际 %r）" % (temp,))
        ok(isinstance(obj.get("isCharging"), bool), "isCharging 是布尔值（实际 %r）" % (obj.get("isCharging"),))
        ok(isinstance(obj.get("isPluggedIn"), bool), "isPluggedIn 是布尔值（实际 %r）" % (obj.get("isPluggedIn"),))
    else:
        print("[SKIP] 本机无电池（台式机）：present=false，UI 应整块隐藏")
        ok(obj.get("note") is not None, "无电池时给出说明而不是报错")

    print("[INFO] 原始自测输出：%s" % raw.strip()[-400:])
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())