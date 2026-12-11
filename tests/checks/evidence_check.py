#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""OTTER_SELFTEST=evidence 输出断言（C · 证据链清理；只读，fixture 只写 /tmp）。

断言口径：
- 已卸载应用缓存 → 高置信 + 孤儿 + 证据写明「所属应用 X 已被卸载」；
- 在装应用缓存   → 非孤儿 + 高置信；
- 系统前缀       → 低置信（不建议清理）；
- 近期修改且仍在增长的 DerivedData → 活跃使用中 + 降一档；
- 陈旧日志       → 中置信 + 长龄；
- 默认排序「安全度 × 体积」与纯体积排序不同；低置信默认不勾；
- 证据链开/关同一 fixture 的扫描耗时增幅 ≤20%。
"""
import json
import sys

EXPECTED_SAFETY = ["com.example.ghostapp", "com.apple.Safari", "com.otter.selftest.installed"]
EXPECTED_SIZE = ["com.apple.Safari", "com.example.ghostapp", "com.otter.selftest.installed"]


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
        print("[FAIL] evidence 自测输出不是合法 JSON；原始输出末尾：")
        print(raw[-400:])
        return 1

    ok(obj.get("mode") == "evidence", 'mode 必须为 "evidence"（实际：%r）' % (obj.get("mode"),))
    ok(obj.get("ok") is True, "fixture 自报 ok=true（error：%r）" % (obj.get("error"),))

    items = obj.get("items")
    ok(isinstance(items, list) and isinstance(items, list) and len(items) >= 5,
       "证据条目 ≥5 类（实际 %r）" % (len(items) if isinstance(items, list) else items))
    if isinstance(items, list):
        by_label = {item.get("label"): item for item in items if isinstance(item, dict)}
    else:
        by_label = {}

    def item(label):
        return by_label.get(label, {})

    ghost = item("com.example.ghostapp")
    ok(ghost.get("confidence") == "high" and ghost.get("orphan") is True,
       "已卸载应用缓存 → 高置信 + 孤儿（实际 confidence=%r orphan=%r）"
       % (ghost.get("confidence"), ghost.get("orphan")))
    ok("已被卸载" in (ghost.get("evidence") or "") and "ghostapp" in (ghost.get("evidence") or ""),
       "孤儿证据写明「所属应用 X 已被卸载」：%r" % (ghost.get("evidence"),))

    installed = item("com.otter.selftest.installed")
    ok(installed.get("confidence") == "high" and installed.get("orphan") is False,
       "在装应用缓存 → 非孤儿 + 高置信（实际 confidence=%r orphan=%r）"
       % (installed.get("confidence"), installed.get("orphan")))
    ok("已被卸载" not in (installed.get("evidence") or ""),
       "在装应用证据不得出现「已被卸载」：%r" % (installed.get("evidence"),))

    safari = item("com.apple.Safari")
    ok(safari.get("confidence") == "low" and "系统组件" in (safari.get("evidence") or ""),
       "系统前缀 → 低置信 + 系统组件证据（实际 confidence=%r evidence=%r）"
       % (safari.get("confidence"), safari.get("evidence")))

    derived = item("DerivedData")
    ok(derived.get("active") is True and derived.get("confidence") == "low",
       "活跃增长的 DerivedData → 标活跃 + 降一档（实际 active=%r confidence=%r）"
       % (derived.get("active"), derived.get("confidence")))
    ok("活跃使用中" in (derived.get("evidence") or ""),
       "活跃条目证据含「活跃使用中」：%r" % (derived.get("evidence"),))

    google = item("Google")
    ok(google.get("orphan") is False and "已被卸载" not in (google.get("evidence") or ""),
       "应用名是条目超串时不判孤儿（Google ⊂ Google Chrome）：orphan=%r evidence=%r"
       % (google.get("orphan"), google.get("evidence")))

    log = item("Ghostly.log")
    ok(log.get("confidence") == "medium" and (log.get("ageDays") or 0) >= 100
       and "历史日志" in (log.get("evidence") or ""),
       "陈旧日志 → 中置信 + 长龄 + 日志证据（实际 confidence=%r ageDays=%r evidence=%r）"
       % (log.get("confidence"), log.get("ageDays"), log.get("evidence")))

    ok(ghost.get("coldBytes", 0) > 0 and ghost.get("coldBytes", 0) < ghost.get("bytes", 0),
       "冷数据字节 0 < coldBytes < bytes（实际 %r / %r）"
       % (ghost.get("coldBytes"), ghost.get("bytes")))

    safety = obj.get("safetyOrder") or []
    size = obj.get("sizeOrder") or []
    safety_named = [name for name in safety if name in EXPECTED_SAFETY]
    size_named = [name for name in size if name in EXPECTED_SAFETY]
    ok(safety_named == EXPECTED_SAFETY,
       "安全度排序：孤儿 → 系统前缀（低置信）→ 在装缓存（实际 %r）" % (safety_named,))
    ok(size_named == EXPECTED_SIZE,
       "纯体积排序可切回：系统前缀项体积最大排第一（实际 %r）" % (size_named,))
    ok(safety != size, "两种排序结果不同（默认不再等同纯大小排序）")

    summary = obj.get("summary") or {}
    ok(is_num(summary.get("high")) and is_num(summary.get("medium")) and is_num(summary.get("low")),
       "证据摘要含高/中/低三档计数（实际 %r）" % (summary,))
    ok(summary.get("high", 0) >= 2 and summary.get("medium", 0) >= 1 and summary.get("low", 0) >= 2,
       "三档都有条目（实际高 %r / 中 %r / 低 %r）"
       % (summary.get("high"), summary.get("medium"), summary.get("low")))
    ok(obj.get("lowDefaultUnchecked") is True, "低置信默认不勾选")
    ok(obj.get("highMediumDefaultChecked") is True, "高 + 中置信默认勾选")
    ok(obj.get("reverseNameMatch") is True, "反向名称包含（Google ⊂ Google Chrome）不误报孤儿")
    ok(obj.get("evidenceComplete") is True, "每一项都有一行证据文案")
    ok(obj.get("categoriesPresent") is True, "缓存 / Xcode / 日志三类都在预览结果中")
    ok(is_num(obj.get("orphanConfidence")) and abs(obj.get("orphanConfidence") - 0.95) < 1e-6,
       "孤儿置信度 0.95（实际 %r）" % (obj.get("orphanConfidence"),))
    ok(is_num(obj.get("tauDays")) and abs(obj.get("tauDays") - 60) < 1e-9,
       "冷数据 τ = 60 天（实际 %r）" % (obj.get("tauDays"),))

    overhead = obj.get("overhead_pct")
    ok(obj.get("durationOK") is True,
       "扫描耗时增幅 ≤20%%（证据链开 %r ms vs 关 %r ms，增幅 %r%%）"
       % (obj.get("scan_ms"), obj.get("baseline_ms"), overhead))
    ok(is_num(overhead) and overhead <= 20,
       "耗时增幅数字本身 ≤20%%（实际 %r%%）" % (overhead,))

    print("[INFO] 原始自测输出：%s" % raw.strip()[-400:])
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())