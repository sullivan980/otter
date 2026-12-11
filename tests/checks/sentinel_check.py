#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""OTTER_SELFTEST=sentinel 输出断言（P2 海獭哨兵，纯逻辑回放 + 实测）。

覆盖：
- 每进程状态字节数（stride 精确值 + footprint 差分实测）；
- P² p95 / EWMA 精度；
- 冷启动学习期静默、学满后开闸；
- 报警后基线冻结 5 分钟；
- top-K 滞回（掉榜保留 10 分钟再退场）、pid 复用清零；
- 合成序列回放：3σ 阶跃 ≤60s 检出 ≥90%、平稳段零误报、单拍尖峰不报、下阶跃不报；
- 与静态阈值方案的误报对比（同等召回，长跑 20 万拍）；
- libproc 快照成本、关掉开关后零采样。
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
        print("[FAIL] sentinel 自测输出不是合法 JSON；原始输出末尾：")
        print(raw[-400:])
        return 1
    if obj.get("mode") != "sentinel":
        print("[SKIP] 未实现 OTTER_SELFTEST=sentinel 钩子")
        return 0

    ok(obj.get("ok") is True, "sentinel 全部语义自报 ok=true（failures=%r）" % (obj.get("failures"),))

    stride = obj.get("baselineStride") or 0
    ok(0 < stride <= 160, "每进程基线状态 stride=%s B（目标 ~120B，上限 160B）" % stride)
    measured = obj.get("stateBytesPerProcessMeasured") or 0
    ok(0 < measured <= 300, "实测每进程 %s B（含字典桶开销，footprint 差分）" % measured)
    total = obj.get("state24BytesMeasured") or 0
    ok(0 < total <= 10240, "24 个跟踪槽位实测 %s B ≤ 10KB" % total)

    p95 = obj.get("p95") or {}
    ok((p95.get("error") or 1) <= 0.05,
       "P² p95 估计误差 %s ≤ 5%%（精确 %s / 估计 %s）" % (p95.get("error"), p95.get("exact"), p95.get("estimated")))
    ewma = obj.get("ewma") or {}
    ok((ewma.get("meanError") or 1) <= 0.05, "EWMA 均值误差 %s ≤ 5%%" % ewma.get("meanError"))
    ok((ewma.get("sdError") or 1) <= 0.20, "EWMA σ 误差 %s ≤ 20%%" % ewma.get("sdError"))

    ok(obj.get("learningSilent") is True, "学习期（<240 样本）静默：%s 次告警" % obj.get("learningAlerts"))
    ok(obj.get("learningGateOpens") is True, "学满 240 样本后同量尖峰会开闸（正对照 %s 次）" % obj.get("afterLearningAlerts"))
    ok(obj.get("freezeHeld") is True,
       "报警后基线冻结：均值 %s → %s（异常 30%% 未污染基线）" % (obj.get("freezeMeanBefore"), obj.get("freezeMeanDuring")))
    ok(obj.get("hysteresisKept") is True, "掉榜后保留 10 分钟：跟踪 %s 个（>24）" % obj.get("hysteresisTracked"))
    ok(obj.get("hysteresisExpired") is True, "超过 10 分钟退场：跟踪回落到 %s" % obj.get("hysteresisTrackedAfter"))
    ok(obj.get("pidReuseReset") is True, "pid 复用（startSec 变了）基线清零重学")

    recall = obj.get("recall") or 0
    ok(recall >= 0.9, "3σ 阶跃 60s 内召回 %s ≥ 0.9（%s 次试验）" % (recall, obj.get("recallTrials")))
    ok((obj.get("detectLatencySeconds") or 999) <= 60,
       "检出延迟中位数 %ss ≤ 60s" % obj.get("detectLatencySeconds"))
    ok((obj.get("recall4sigma") or 0) >= 0.9, "4σ 阶跃召回 %s ≥ 0.9" % obj.get("recall4sigma"))

    ok(obj.get("stationaryFP") == 0,
       "平稳段零误报（%s 拍，实际 %s 次）" % (obj.get("stationaryTicks"), obj.get("stationaryFP")))
    ok(obj.get("stepPreFP") == 0, "阶跃前平稳段零误报（%s 次）" % obj.get("stepPreFP"))
    ok(obj.get("spikeFP") == 0, "单拍尖峰不告警（%s 次）" % obj.get("spikeFP"))
    ok(obj.get("downStepFP") == 0, "下阶跃不打扰（%s 次）" % obj.get("downStepFP"))
    ok((obj.get("driftFP") or 0) <= 1, "慢漂移（0.004σ/拍）默认不报（%s 次，特性见报告）" % obj.get("driftFP"))

    long_ticks = obj.get("longRunTicks") or 0
    ok(long_ticks >= 100000, "长跑样本 %s 拍（≥10 万）" % long_ticks)
    ok(obj.get("fpRequirementMet") is True,
       "同等召回下误报 ≤ 静态方案 1/5：哨兵 %s 次 vs 静态(k=%s) %s 次（比值 %s）"
       % (obj.get("longRunSentinelFP"), obj.get("staticK"), obj.get("staticFP"), obj.get("fpRatio")))
    ok((obj.get("staticRecall") or 0) >= 0.3,
       "静态方案对照召回 %s（说明对比不是空跑）" % obj.get("staticRecall"))

    ok((obj.get("snapshotMs") or 99) <= 5.0,
       "全量 libproc 快照 %sms/次 ≤ 5ms（%s 个 pid，HUD 口径参考）" % (obj.get("snapshotMs"), obj.get("snapshotPids")))

    # 方案A：24 跟踪全采 + 每拍 40 个轮转发现
    plan_a = obj.get("planA") or {}
    cycle = plan_a.get("cycleTicks") or 0
    untracked = plan_a.get("untracked") or 0
    ok(untracked > 0 and plan_a.get("covered") == untracked,
       "轮转覆盖：%s 个非跟踪 pid 全部被访问（一圈 %s 拍）" % (untracked, cycle))
    ok(cycle > 0 and (plan_a.get("maxGapTicks") or 99) <= cycle,
       "同一 pid 两次被访问的最大间隔 %s 拍 ≤ 周期 %s 拍" % (plan_a.get("maxGapTicks"), cycle))
    ok(cycle == (untracked + 39) // 40, "周期 = ceil(非跟踪数/40) = %s 拍" % cycle)
    ok((plan_a.get("visitedPerTick") or 999) <= 68,
       "每拍 rusage 次数 %s ≤ 24 跟踪 + 40 轮转（+死 pid 余量）" % plan_a.get("visitedPerTick"))
    ok((plan_a.get("sweepMs") or 99) <= (plan_a.get("fullMs") or 0),
       "方案A 快照 %sms 比全量 %sms 便宜（%.1f×）"
       % (plan_a.get("sweepMs"), plan_a.get("fullMs"), plan_a.get("ratio") or 0))
    ok((plan_a.get("discoveryBoundSteadySeconds") or 9999) <= 180 and
       (plan_a.get("discoveryBoundColdSeconds") or 9999) <= 360,
       "发现延迟上限：稳态 %.0fs / 冷启动 %.0fs（15s 拍）"
       % (plan_a.get("discoveryBoundSteadySeconds") or 0, plan_a.get("discoveryBoundColdSeconds") or 0))
    ok(obj.get("disabledNoWork") is True, "关掉开关后零采样（不建快照、不建状态）")

    print("[INFO] 原始自测输出：%s" % raw.strip()[-600:])
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
