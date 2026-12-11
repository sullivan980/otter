#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""OTTER_SELFTEST=daily 输出断言（波次F；fixture 只写 /tmp）。

覆盖：
- 合成快照 + 哨兵日志 → 中英双语三行日报，槽位（1.2 GB / Xcode / Google Chrome×3 / 天数）填对；
- 缺素材三行降级文案（时间线 / 小本子 / 趋势）；
- 20h 节流边界：19h、19h59m 不发，20h 与首次发；
- 哨兵日志 230→200 条环形截断、单文件 <50KB、损坏自愈；
- 日报历史最近 7 条（最新在前）；
- 菜单栏三态渲染非空白、签名互异、18pt/36px template。
"""
import json
import os
import struct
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


def png_size(path):
    try:
        with open(path, "rb") as fh:
            head = fh.read(24)
    except OSError:
        return None
    if len(head) < 24 or head[:8] != b"\x89PNG\r\n\x1a\n":
        return None
    width, height = struct.unpack(">II", head[16:24])
    return width, height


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
        print("[FAIL] daily 自测输出不是合法 JSON；原始输出末尾：")
        print(raw[-400:])
        return 1

    ok(obj.get("mode") == "daily", 'mode 必须为 "daily"（实际：%r）' % (obj.get("mode"),))
    ok(obj.get("ok") is True, "fixture 自报 ok=true（其余字段见下）")

    checks = obj.get("checks") or {}
    for name in sorted(checks):
        ok(checks.get(name) is True, "check %s=true（实际 %r）" % (name, checks.get(name)))

    zh = obj.get("zh") or ""
    en = obj.get("en") or ""
    ok(len(zh.splitlines()) == 3, "中文日报固定三行（实际 %d 行）" % len(zh.splitlines()))
    ok(len(en.splitlines()) == 3, "英文日报固定三行（实际 %d 行）" % len(en.splitlines()))
    ok(zh != en, "中英双语是两套文案，不是同一行复制")
    ok("1.2 GB" in zh and "1.2 GB" in en, "昨日磁盘增量槽位 = 1.2 GB")
    ok("Xcode" in zh and "Xcode" in en, "TOP1 归因目录槽位 = Xcode")
    ok("Google Chrome" in zh and "Google Chrome" in en, "最吵进程槽位 = Google Chrome")
    ok("3" in zh and "3" in en, "告警次数槽位 = 3")
    ok(("天" in zh) and ("day" in en.lower()), "days-left 预测进入第三行")

    mzh = obj.get("missingZh") or ""
    men = obj.get("missingEn") or ""
    ok(len(mzh.splitlines()) == 3 and len(men.splitlines()) == 3, "缺素材仍然三行不崩")
    ok(("时间线" in mzh) and ("notebook" in men.lower() or "sentinel" in men.lower()),
       "缺素材降级文案可读（中文时间线 / 英文小本子）")
    ok(obj.get("forecast") == "days:50", "合成趋势输出 days-left（实际 %r）" % (obj.get("forecast"),))

    ok(obj.get("ringCount") == 200, "哨兵日志环形截断到 200 条（实际 %r）" % (obj.get("ringCount"),))
    ok(obj.get("ringFirst") == "proc-30" and obj.get("ringLast") == "proc-229",
       "保留最新 200 条（%r..%r）" % (obj.get("ringFirst"), obj.get("ringLast")))
    size = obj.get("ringFileBytes")
    ok(is_num(size) and 0 < size < 50 * 1024,
       "200 条 JSON <50KB（实际 %r B）" % (size,))
    ok(obj.get("corruptCount") == 0 and obj.get("repairs") == 1,
       "损坏日志静默自愈并计数（count=%r repairs=%r）"
       % (obj.get("corruptCount"), obj.get("repairs")))
    ok(obj.get("historyCount") == 7, "日报历史展示最近 7 条（实际 %r）" % (obj.get("historyCount"),))

    moods = obj.get("moods") or []
    ok(moods == ["calm", "alert", "sleep", "alert", "calm"],
       "表情态 calm→alert→sleep→alert→calm（实际 %r）" % (moods,))
    sigs = obj.get("signatures") or []
    ok(len(sigs) == 3 and len(set(sigs)) == 3, "三态剪影签名互异（%r）" % (sigs,))
    pixels = obj.get("pixelCounts") or []
    ok(len(pixels) == 3 and all(is_num(v) and v > 80 for v in pixels),
       "三态剪影均非空白（像素数 %r）" % (pixels,))
    image_size = obj.get("imageSize") or {}
    ok(image_size.get("w") == 18 and image_size.get("h") == 18,
       "NSImage 尺寸 18×18pt（实际 %r）" % (image_size,))

    files = obj.get("renderFiles") or []
    ok(len(files) == 3, "三态各输出一张离屏 PNG（实际 %d）" % len(files))
    for f in files:
        dims = png_size(f)
        ok(dims == (180, 180), "离屏图 %s 为 180×180 PNG（实际 %r）" % (os.path.basename(f), dims))
        ok(os.path.getsize(f) > 500 if os.path.exists(f) else False,
           "离屏图 %s 非空文件" % os.path.basename(f))

    render_counts = obj.get("renderCounts") or {}
    ok(all(is_num(v) and v > 80 for v in render_counts.values()) and len(render_counts) == 3,
       "三态离屏渲染非白像素 >80（%r）" % (render_counts,))
    ok("零网络" in (obj.get("ze") or ""), "明确零网络/零 LLM")

    print("[INFO] 中文样例：%s" % zh.replace("\n", " / "))
    print("[INFO] 英文样例：%s" % en.replace("\n", " / "))
    print("[INFO] 环形日志 %r B / 渲染 %r" % (size, render_counts))
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
