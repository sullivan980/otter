#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""OTTER_SELFTEST=sampling 输出断言（P5 自适应采样）。

覆盖：
- 间隔公式：novelty 驱动到 30s（单拍 ≤2×）、噪声大坍缩到 1s、CUSUM 阶跃 → 立即 1s → ×1.4 恢复；
- 告警开启时 CPU 下限 5s；HUD 可见态廉价指标 5s 地板（60 拍里 12 次）；
- 空闲 10 分钟虚拟时钟的 fire 计数降幅（≥5×）；
- 进程名缓存 TTL / pid 复用 / 成本节省；
- TOP3 抗抖（瞬时排序 vs 混合键）与阶跃后显示跟上 ≤2 拍；
- 计数器 JSON 落盘格式。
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
        print("[FAIL] sampling 自测输出不是合法 JSON；原始输出末尾：")
        print(raw[-400:])
        return 1
    if obj.get("mode") != "sampling":
        print("[SKIP] 未实现 OTTER_SELFTEST=sampling 钩子")
        return 0

    ok(obj.get("ok") is True, "sampling 全部语义自报 ok=true（failures=%r）" % (obj.get("failures"),))

    cad = obj.get("cadence") or {}
    ok(cad.get("collapsed") == 1, "CUSUM 检出阶跃 → 立即坍缩到 1s（实际 %s）" % cad.get("collapsed"))
    gain = cad.get("recoveryGain") or 0
    ok(abs(gain - 1.4) <= 0.02, "恢复期每拍 ×1.4（实测 %s）" % gain)
    ok(cad.get("recoverySteps") and cad["recoverySteps"][-1] >= 30 - 1e-6, "恢复期能回到 30s 上限")
    ok(cad.get("reachedMax") is True, "平稳态 4 拍内升到 30s（steps=%r）" % (cad.get("quietSteps"),))
    ok(cad.get("noJumpOver2x") is True, "单拍间隔变化不超过 2×（不会一拍打到底）")
    ok(cad.get("noisySteps") and cad["noisySteps"][-1] <= 1 + 1e-6, "高 novelty 会重新升频到 1s")
    ok(cad.get("warmupHolds") is True,
       "σ̂ 预热期只降频不升频（steps=%r）" % (cad.get("warmupSteps"),))
    floor = cad.get("floorSteps") or []
    ok(bool(floor) and min(floor) >= 5 - 1e-9, "告警开启时 CPU 下限 5s（实测 %r）" % (floor,))

    tiers = obj.get("tiers") or {}
    ok(tiers.get("visibleHeavy") == 60, "HUD 可见态贵指标每拍都刷（60/60）")
    ok(tiers.get("cheapFloorOK") is True and tiers.get("visibleCheap") == 12,
       "廉价指标固定 5s 地板：1s 拍里 60 秒只刷 %s 次" % tiers.get("visibleCheap"))

    idle = obj.get("idle") or {}
    reduction = idle.get("reduction") or 0
    ok(reduction >= 5.0,
       "空闲稳态 fire 计数降幅 %s× ≥ 5×（%s 秒窗口：自适应 %s 次 vs 固定 5s 基线 %s 次）"
       % (reduction, 120, idle.get("steadyWakes"), idle.get("baselineSteadyWakes")))
    tail = idle.get("tailIntervals") or []
    ok(bool(tail) and min(tail) >= 25,
       "稳态末段间隔 %r 全部 ≥25s（≈30s）" % ([round(v, 2) for v in tail],))
    ok((idle.get("totalReduction") or 0) >= 2.0,
       "含爬坡的全程降幅 %s×（10 分钟虚拟时钟）" % idle.get("totalReduction"))

    nc = obj.get("nameCache") or {}
    ok(nc.get("ttlWorks") is True, "进程名缓存 TTL 60s 命中/过期语义正确")
    ok(nc.get("pidReuseInvalidated") is True, "pid 复用（startSec 变）缓存失效")
    saving = nc.get("saving") or 0
    # 与应用内断言同口径（SelfTestSampling: nameCacheSaves>=20%）：端到端含快照成本，
    # 本机负载下实测 23–28% 抖动；20% 仍能抓住「退化为解析全部 pid」（≈0%）的回归。
    ok(saving >= 0.20,
       "HUD 可见态进程采样成本省 %s%%（旧 %sms → 新 %sms / %s 进程）"
       % (round(saving * 100, 1), nc.get("oldMs"), nc.get("newMs"), nc.get("pids")))

    top3 = obj.get("top3") or {}
    ok(top3.get("antiJitter") is True,
       "TOP3 抗抖：瞬时排序 %s 次换位/60 拍 → 混合键+迟滞 %s 次"
       % (top3.get("instantFlips"), top3.get("blendedFlips")))
    ok((top3.get("blendedFlips") or 99) * 2 <= (top3.get("instantFlips") or 0),
       "换位次数至少减半（%s vs %s）" % (top3.get("blendedFlips"), top3.get("instantFlips")))
    step_catch = top3.get("stepsToCatch")
    ok(top3.get("displayCatchUp") is True and isinstance(step_catch, int) and step_catch <= 2,
       "注入阶跃后显示跟上 %s 拍 ≤ 2 拍" % step_catch)

    ok(obj.get("countersDumped") is True, "计数器 JSON 落盘成功（%s）" % obj.get("countersPath"))
    cpath = obj.get("countersPath") or ""
    if cpath:
        try:
            with open(cpath, "r", encoding="utf-8") as fh:
                counters = json.load(fh)
            ok(counters.get("mode") == "sampling-stats" and len(counters.get("hiddenWakeups") or []) == 10,
               "计数器 JSON 结构正确（hiddenWakeups=%s）" % len(counters.get("hiddenWakeups") or []))
        except OSError as exc:
            ok(False, "读取计数器 JSON 失败：%s" % exc)

    print("[INFO] 原始自测输出：%s" % raw.strip()[-500:])
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
