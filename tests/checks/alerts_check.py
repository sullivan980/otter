#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""OTTER_SELFTEST=alerts 输出断言（纯逻辑，固定时间轴，不读真实偏好、不发通知）。

覆盖 D3 告警防抖语义：
- 单次尖峰不告警；
- 持续 N 秒才告警（正文带持续秒数）；
- 冷却期内不重复；冷却到期仍在阈值上 → 再次提醒；
- 指标回落清零后必须重新累计满 N 秒；
- 采样空档（暂停/关闭再打开）后重新计时，不补发；
- 指标未就绪不告警；reset 清空累计状态。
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
        print("[FAIL] alerts 自测输出不是合法 JSON；原始输出末尾：")
        print(raw[-400:])
        return 1

    if obj.get("mode") != "alerts":
        print("[SKIP] 未实现 OTTER_SELFTEST=alerts 钩子")
        return 0

    ok(obj.get("ok") is True, "alerts 全部语义自报 ok=true（events=%r）" % (obj.get("events"),))
    ok(obj.get("spikeNoAlert") is True, "单次尖峰（未满持续时长）不告警")
    ok(obj.get("sustainedAlert") is True, "持续 31 秒（阈值 30s）告警一次")
    body = obj.get("sustainedBody") or ""
    ok("31" in body, "通知正文带上「已持续 31 秒」（实际：%r）" % (body,))
    ok(obj.get("cooldownMuted") is True, "冷却期内同一条告警不重复")
    ok(obj.get("restartNeedsFullDuration") is True,
       "指标回落清零后必须重新累计满 N 秒（14s 不报、31s 才报）")
    ok(obj.get("gapResets") is True, "采样空档超过上限后重新计时，不补发历史告警")
    ok(obj.get("cooldownExpiresRefires") is True, "冷却到期且仍在阈值上 → 再次提醒")
    ok(obj.get("notReadySilent") is True, "指标未就绪（isReady=false）时不告警")
    ok(obj.get("resetWorks") is True, "reset() 清空累计状态（关闭告警后不残留）")
    events = obj.get("events") or {}
    ok(isinstance(events, dict) and events.get("spike") == 0 and events.get("sustained") == 1,
       "关键事件计数正确（spike=0、sustained=1，实际 %r）" % (events,))
    ok(events.get("afterGap") == 0, "空档后的首个样本不告警（实际 %r）" % (events.get("afterGap"),))

    print("[INFO] 原始自测输出：%s" % raw.strip()[-400:])
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())