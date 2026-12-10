#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""OTTER_SELFTEST=trend-fixture 输出断言（纯逻辑，只写 /tmp）。

覆盖 P3 趋势外推：
- 已知斜率 + 注入噪声：斜率误差 <10%；
- 平稳序列必须输出「平稳」，不得给出假天数；
- 单日 40GB 尖峰（备份）不得污染 Theil-Sen 斜率；
- 三窗选择 / 秩置信区间 / TOP3 归因；
- 90 天环形缓冲、单文件体积、purgeable 字段往返。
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
        print("[FAIL] trend 自测输出不是合法 JSON；原始输出末尾：")
        print(raw[-400:])
        return 1

    ok(obj.get("mode") == "trend-fixture", 'mode 必须为 "trend-fixture"（实际：%r）' % (obj.get("mode"),))
    ok(obj.get("ok") is True, "fixture 自报 ok=true（其余字段见下）")

    # 已知斜率 + 噪声
    err = obj.get("slopeErrorPct")
    ok(is_num(err) and err < 10, "已知斜率误差 <10%%（实际 %.2f%%）" % (err if is_num(err) else -1))
    ok(obj.get("knownStable") is False, "真实下降趋势不得判成平稳")
    ok(obj.get("knownWindowDays") in (7, 14, 30),
       "窗口来自 7/14/30 三窗（实际 %r）" % (obj.get("knownWindowDays"),))
    days = obj.get("knownDays")
    low = obj.get("knownDaysLow")
    high = obj.get("knownDaysHigh")
    ok(is_num(days) and days > 0, "输出「约 N 天后满」（实际 %r）" % (days,))
    ok(is_num(low) and is_num(high) and low < days < high,
       "秩置信区间包住点估计（%r < %r < %r）" % (low, days, high))

    # 平稳序列
    ok(obj.get("flatStable") is True, "平稳序列必须输出「趋势平稳」")
    ok(obj.get("flatDays") == -1, "平稳序列不得输出假天数（实际 %r）" % (obj.get("flatDays"),))
    slope = obj.get("flatSlopeAbs")
    floor = obj.get("flatNoiseFloor")
    ok(is_num(slope) and is_num(floor) and slope <= 2 * floor,
       "平稳序列 |slope| ≤ 2×噪声地板（%r ≤ 2×%r）" % (slope, floor))

    # 40GB 单日尖峰
    spike_err = obj.get("spikeErrorPct")
    ok(is_num(spike_err) and spike_err < 10,
       "40GB 单日尖峰不污染斜率（误差 %.2f%%）" % (spike_err if is_num(spike_err) else -1))

    # 归因
    ok(obj.get("attributionTop") == "~/Library",
       "增长最快目录为 ~/Library（实际 %r）" % (obj.get("attributionTop"),))
    share = obj.get("attributionShare")
    ok(is_num(share) and share > 0.7, "TOP1 贡献份额 >70%%（实际 %r）" % (share,))
    ok(obj.get("attributionCount") in (1, 2, 3), "归因最多 TOP3（实际 %r）" % (obj.get("attributionCount"),))

    # 持久化 / 环形缓冲 / purgeable
    ok(obj.get("saved") is True and obj.get("capOK") is True, "单文件保存 + 90 天环形缓冲生效")
    ok(obj.get("loadedCount") == 90, "环形缓冲保留 90 条（实际 %r）" % (obj.get("loadedCount"),))
    ok(obj.get("firstAfterCapDay") == 5 and obj.get("lastAfterCapDay") == 94,
       "90 条保留最新 90 天（day %r..%r）" % (obj.get("firstAfterCapDay"), obj.get("lastAfterCapDay")))
    size = obj.get("fileBytes")
    ok(is_num(size) and 10000 < size < 120000,
       "单文件约 74KB 量级（实际 %r B）" % (size,))
    ok(obj.get("purgeableRoundTrip") is True, "purgeable 字段序列化往返一致（最大翻车点）")
    ok(is_num(obj.get("realPurgeable")) and obj.get("realPurgeable") >= 0,
       "真实快照记录 purgeable（实际 %r）" % (obj.get("realPurgeable"),))
    ok(is_num(obj.get("realTotal")) and obj.get("realTotal") > 0, "真实快照 total > 0")
    ok(is_num(obj.get("realFree")) and obj.get("realFree") > 0, "真实快照 free > 0")

    # 空态
    ok(obj.get("emptyNil") is True, "无快照 → 无分析结果（空态）")
    ok(obj.get("onePointNil") is True, "单点不足以拟合（不输出假趋势）")

    print("[INFO] 原始自测输出：%s" % raw.strip()[-500:])
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
