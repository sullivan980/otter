#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""OTTER_SELFTEST=action 输出断言（D · 告警即处置；纯逻辑，不真发通知）。

断言口径：
- 磁盘类告警上下文含 days-left 与 TOP3 增长目录（per-dir delta 归因）；
- CPU 类上下文含「平常 p95 vs 当前 + 持续时长 + pid」；
- 内存类含现状快照；
- 带参深链 otter://clean?preselect=high 与 otter://hud?focus=<pid> 解析正确；
- 冷启动暂存守卫只消费一次、参数不丢（防 reintroduce 冷启动崩溃）；
- 通知动作只做导航：安全清理 → 预览态预勾高置信，定位进程 → HUD 聚焦，
  noDestructiveAction=true（没有通知上直接删/杀）。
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
        print("[FAIL] action 自测输出不是合法 JSON；原始输出末尾：")
        print(raw[-400:])
        return 1

    ok(obj.get("mode") == "action", 'mode 必须为 "action"（实际：%r）' % (obj.get("mode"),))
    ok(obj.get("ok") is True, "fixture 自报 ok=true（error：%r）" % (obj.get("error"),))

    # 磁盘类：days-left + TOP3 归因
    ok(obj.get("diskContext") is True, "磁盘告警上下文完整（含 days-left 与 TOP3）")
    ok(is_num(obj.get("diskDaysLeft")) and abs(obj.get("diskDaysLeft") - 6.5) < 1e-6,
       "磁盘上下文 days-left = 6.5（实际 %r）" % (obj.get("diskDaysLeft"),))
    growth = obj.get("diskTopGrowth")
    ok(isinstance(growth, list) and len(growth) == 3,
       "磁盘上下文 TOP3 增长目录恰好 3 条（实际 %r）" % (growth,))
    ok(isinstance(growth, list) and growth[:1] == ["~/Library/Caches"],
       "TOP1 为增长最快的目录（实际 %r）" % (growth,))

    # CPU 类：p95 对比 + 持续时长 + pid
    ok(obj.get("cpuContext") is True, "哨兵进程告警上下文完整（p95 对比 / 持续时长 / pid）")
    ok(obj.get("cpuPid") == 4242, "CPU 上下文带 pid（实际 %r）" % (obj.get("cpuPid"),))
    ok(is_num(obj.get("cpuCurrent")) and abs(obj.get("cpuCurrent") - 18.4) < 0.1,
       "CPU 当前值 18.4%%（实际 %r）" % (obj.get("cpuCurrent"),))
    ok(is_num(obj.get("cpuUsualP95")) and abs(obj.get("cpuUsualP95") - 1.2) < 0.1,
       "CPU 平常 p95 1.2%%（实际 %r）" % (obj.get("cpuUsualP95"),))
    ok(is_num(obj.get("cpuSustained")) and abs(obj.get("cpuSustained") - 34) < 0.01,
       "CPU 持续时长 34 秒（实际 %r）" % (obj.get("cpuSustained"),))
    ok(obj.get("cpuEventContext") is True, "整机 CPU 告警上下文含当前值与持续时长")
    ok(obj.get("cpuSection") == "hud", "CPU 类告警的「查看」直达 HUD（实际 %r）" % (obj.get("cpuSection"),))
    ok(obj.get("memoryContext") is True, "内存告警上下文含现状快照（占用 / TOP 进程）")

    # 深链
    ok(obj.get("routes") is True,
       "带参深链解析：otter://clean?preselect=high / otter://hud?focus=<pid> / 非法输入返回 nil")
    clean_route = obj.get("cleanRoute") or {}
    ok(clean_route.get("section") == "clean" and clean_route.get("preselect") == "high",
       "clean 深链解析为 section=clean + preselect=high（实际 %r）" % (clean_route,))
    hud_route = obj.get("hudRoute") or {}
    ok(hud_route.get("focus") == 4242, "hud 深链解析 focus=4242（实际 %r）" % (hud_route,))

    # 冷启动守卫
    ok(obj.get("coldStartGuard") is True,
       "冷启动守卫：state 未装配时暂存一条、消费一次、重复消费 no-op")
    ok(obj.get("paramsSurvive") is True, "冷启动消费后深链参数（preselect/focus）不丢")

    # 动作按钮
    ok(obj.get("actions") is True,
       "通知动作路由：查看 → 分区，安全清理 → 预览态预勾高置信，定位进程 → HUD 聚焦")
    ok(obj.get("noDestructiveAction") is True, "所有通知动作都不是破坏性的（删除/杀进程留在应用内确认）")
    ok(obj.get("jsonRoundTrip") is True, "告警上下文随通知 userInfo 投递且可回读")
    ok(obj.get("contextualBody") is True, "通知正文带归因（磁盘 TOP 增长 / CPU p95 对比）")
    ok(obj.get("actionCategoryDisk") == "OTTER_CATEGORY_DISK"
       and obj.get("actionCategoryCPU") == "OTTER_CATEGORY_CPU",
       "磁盘 / CPU 告警使用不同动作类别（%r / %r）"
       % (obj.get("actionCategoryDisk"), obj.get("actionCategoryCPU")))

    print("[INFO] 原始自测输出：%s" % raw.strip()[-400:])
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())