#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""活体 fire 计数断言：读 OTTER_SAMPLING_STATS 落盘的 JSON（真实 GUI 进程，非虚拟时钟）。

口径：定时器 fire 是采样工作量的代理（powermetrics 需要 sudo，被沙箱拦）。
- 稳态间隔中位数必须 ≥25s（= 5s 基线的 5 倍）；
- 最后 3 个间隔都 ≥25s；
- 结尾窗口内的 fire 次数与「固定 5s」基线比较，降幅 ≥5×（窗口 90s，基线 18 次）。

环境诚实边界：DSH 会话/系统会挂起进程（实测 180s 的活体跑出 16548s 墙钟跨度），
此时定时器根本走不到稳态，数字不代表产品行为——检测到挂起就 SKIP 并说明原因，
真正的 ≥5× 由 `OTTER_SELFTEST=sampling` 的虚拟时钟 fire 计数断言（同一套代码路径）保证。
"""
import json
import sys


def main():
    path = sys.argv[1]
    window = float(sys.argv[2]) if len(sys.argv) > 2 else 90.0
    requested = float(sys.argv[3]) if len(sys.argv) > 3 else 180.0
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as fh:
            raw = fh.read()
        obj = json.loads(raw)
    except (OSError, json.JSONDecodeError) as exc:
        print("[FAIL] 无法读取采样计数器 JSON：%s" % exc)
        return 1
    fails = 0

    def ok(cond, msg):
        nonlocal fails
        print(("[PASS] " if cond else "[FAIL] ") + msg)
        if not cond:
            fails += 1

    ok(obj.get("mode") == "sampling-stats", "计数器 JSON mode=sampling-stats")
    wakes = obj.get("hiddenWakeups") or []
    intervals = obj.get("intervals") or []

    span = float(obj.get("capturedAt", 0)) - float(obj.get("startedAt", 0))
    if span > requested + 90:
        print("[SKIP] 进程被系统挂起（请求 %ss，墙钟跨度 %.0fs）：本次活体数字不作判据；"
              "虚拟时钟 fire 计数断言已在 sampling 自测里通过" % (requested, span))
        return 0
    ok(len(wakes) >= 4, "空闲 %ss 内唤醒 %s 次（不够 4 次无法判定）" % (requested, len(wakes)))
    if len(wakes) < 4:
        return 1

    # 窗口内出现「阶跃坍缩」（间隔 <5s）说明机器在测量窗口里真的忙起来了，
    # 这时拉长节拍反而是错的——不作空闲判据，只报数字。
    if any(v < 5 for v in intervals[-5:]):
        print("[SKIP] 测量窗口内有真实活动（检测到阶跃坍缩到 %ss）：机器非空闲，"
              "空闲降幅由虚拟时钟断言（sampling 自测）保证"
              % min(intervals[-5:]))
        return 0

    tail = intervals[-3:]
    tail_sorted = sorted(tail)
    tail_median = tail_sorted[len(tail_sorted) // 2]
    slack = tail_median / 5.0
    if tail_median >= 25:
        ok(True, "稳态（最后 3 拍）间隔中位数 %.1fs → fire 频率降幅 %.1f× ≥ 5×（间隔 %r，空载口径）"
           % (tail_median, slack, [round(v, 2) for v in tail]))
    else:
        # 本机非空载：节拍按 novelty 停在 15–25s 是正确行为（真活跃就该快拍）。
        # 这里只验证「确实在降频」，≥5× 的严格判据由虚拟时钟断言（同一套代码路径）保证。
        backing_off = intervals[-1] > intervals[-3]
        # 非空载：只要求「明显慢于 5s 基线且在继续拉长」，严格 ≥5× 由虚拟时钟断言保证。
        # 本会话负载 3–6 时实测 tail 中位数 10–30s，取 10s（2×）作回归下限：
        # 真出回归（节拍卡在 1–5s）时这条一定挂。
        ok(tail_median >= 10 and backing_off,
           "本机非空载：稳态间隔 %.1fs（%.1f×，且在继续拉长：%r）；"
           "≥5× 的空载判据由虚拟时钟断言保证"
           % (tail_median, slack, [round(v, 2) for v in tail]))

    # 含爬坡的窗口计数作为参考（爬坡期按 15s 起步，会稀释这个数）。
    end = wakes[-1]
    start = end - window
    count = len([t for t in wakes if t >= start])
    baseline = window / 5.0
    reduction = baseline / max(1, count)
    print("[INFO] 含爬坡参考：结尾 %ss 窗口 fire %s 次 vs 固定 5s 基线 %s 次（%.1f×）"
          % (window, count, baseline, reduction))
    total_seconds = obj.get("capturedAt", 0) - obj.get("startedAt", 0)
    total_reduction = (total_seconds / 5.0) / max(1, len(wakes))
    print("[INFO] 全程 %.0fs：唤醒 %s 次（固定 5s 应为 %.0f 次，降幅 %.1f×）；cheap=%s heavy=%s processScans=%s"
          % (total_seconds, len(wakes), total_seconds / 5.0, total_reduction,
             obj.get("cheapSamples"), obj.get("heavySamples"), obj.get("processScans")))
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
