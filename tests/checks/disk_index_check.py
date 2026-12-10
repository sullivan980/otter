#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""OTTER_SELFTEST=disk-index-fixture 输出断言（只读，fixture 只写 /tmp）。

覆盖 P1 目录聚合索引：
- 定长 56B 记录 + 128B 文件头 + arena；
- 索引 root 聚合与现有 walk 口径逐字节一致（du 误差 0）；
- 二次下钻（索引命中）p95 < 100ms；
- 目录条目增删 → mtime 不一致 → dirty 子树惰性重算 + 回写；
- 文件原地改写 → 目录 mtime 不变 → 索引滞后（诚实边界，不得假装最新）；
- 损坏 / 版本不符 / 换卷 / 换根 → 静默拒绝并从零重建；
- tmp+rename：不残留 .tmp 文件。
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
    expect = sys.argv[2] if len(sys.argv) > 2 else "engine"
    obj, raw = read_json_line(path)
    fails = 0

    def ok(cond, msg):
        nonlocal fails
        print(("[PASS] " if cond else "[FAIL] ") + msg)
        if not cond:
            fails += 1

    if obj is None:
        print("[FAIL] disk-index 自测输出不是合法 JSON；原始输出末尾：")
        print(raw[-400:])
        return 1

    if expect == "ui":
        ok(obj.get("mode") == "disk-index-ui", 'mode 必须为 "disk-index-ui"（实际：%r）' % (obj.get("mode"),))
        ok(obj.get("ok") is True, "生产路径自报 ok=true")
        ok(obj.get("indexReady") is True, "DiskViewModel 加载索引成功")
        ok(obj.get("rootSettled") is True, "根目录扫描在超时内收敛")
        ok(obj.get("rootFromIndex") is True, "根目录结果来自索引（不是全量重扫）")
        ok(obj.get("drillFromIndex") is True, "下钻 Alpha 命中索引")
        ok(is_num(obj.get("rootEntries")) and obj.get("rootEntries") >= 2, "根目录列出 ≥2 项")
        ok(is_num(obj.get("alphaEntries")) and obj.get("alphaEntries") >= 2, "Alpha 列出 ≥2 项")
        ok(obj.get("verifiedAtPresent") is True, "UI 有「索引校验于」时间戳")
        ok(obj.get("afterSettled") is True, "dirty 后重新扫描收敛")
        ok(obj.get("afterFromIndex") is True, "dirty 后仍走索引路径")
        ok(is_num(obj.get("repaired")) and obj.get("repaired") >= 1, "dirty 子树被惰性重算（repaired=%r）" % (obj.get("repaired"),))
        before = obj.get("bytesBefore")
        after = obj.get("bytesAfter")
        ok(is_num(before) and is_num(after) and after > before,
           "新增文件后索引总值增长（%r → %r）" % (before, after))
        ok(obj.get("bytesBefore") == obj.get("baseline"), "首次索引扫描总值与预建索引一致")
        print("[INFO] 原始自测输出：%s" % raw.strip()[-500:])
        return 1 if fails else 0

    ok(obj.get("mode") == "disk-index-fixture",
       'mode 必须为 "disk-index-fixture"（实际：%r）' % (obj.get("mode"),))
    ok(obj.get("ok") is True, "fixture 自报 ok=true（其余字段见下）")

    # 磁盘格式
    ok(obj.get("recordSize") == 56, "每目录定长记录 56B（实际 %r）" % (obj.get("recordSize"),))
    ok(obj.get("headerSize") == 128, "文件头 128B（实际 %r）" % (obj.get("headerSize"),))
    ok(obj.get("recordSizeOK") is True, "recordSize/headerSize 常量断言通过")
    ok(is_num(obj.get("recordCount")) and obj.get("recordCount") >= 5,
       "索引记录数 ≥5（root/Alpha/Alpha-sub/Beta/Empty，实际 %r）" % (obj.get("recordCount"),))
    ok(is_num(obj.get("fileBytes")) and obj.get("fileBytes") > 128 + 5 * 56,
       "索引文件包含记录区与 arena（实际 %r B）" % (obj.get("fileBytes"),))
    ok(obj.get("sizeOK") is True, "文件大小 ≥ header + recordCount×56")
    ok(obj.get("tmpLeftovers") == 0, "tmp+rename 后没有 .tmp 残留")

    # 构建与 du 口径
    ok(obj.get("duParity") is True,
       "索引 root 聚合与现有 walk 完全一致（%r vs %r）" % (obj.get("rootBytes"), obj.get("walkBytes")))
    ok(obj.get("rootListParity") is True,
       "索引下钻 root 层总值/文件数与 walk 一致（%r）" % (obj.get("rootListBytes"),))
    ok(obj.get("alphaParity") is True, "Alpha 子树聚合与 walk 一致")
    walk_ms = obj.get("walkMs")
    build_ms = obj.get("buildMs")
    budget = max(50, (walk_ms if is_num(walk_ms) else 0) * 1.3)
    ok(is_num(build_ms) and build_ms <= budget,
       "构建耗时 ≤ 现有扫描×1.3（build=%rms，walk=%rms）" % (build_ms, walk_ms))
    ok(obj.get("truncated") is False, "fixture 远低于 40 万上限，不应 truncated")

    # 二次下钻 p95
    ok(is_num(obj.get("p95Ms")) and obj.get("p95Ms") <= 100,
       "二次下钻 p95 ≤100ms（实际 %rms）" % (obj.get("p95Ms"),))
    ok(is_num(obj.get("drillMs")) and obj.get("drillMs") <= 100,
       "索引命中下钻 ≤100ms（实际 %rms）" % (obj.get("drillMs"),))
    ok(is_num(obj.get("hitCount")) and obj.get("hitCount") >= 1, "索引命中计数 ≥1")

    # 持久化 / 一致性
    ok(obj.get("loaded") is True, "新实例从磁盘加载索引成功")
    ok(obj.get("reloadParity") is True, "重新加载后 root/Alpha 聚合一致")
    ok(obj.get("dirtyDetected") is True, "目录条目增删被 mtime 校验识别为 dirty")
    ok(is_num(obj.get("repaired")) and obj.get("repaired") >= 1,
       "dirty 子树被惰性重算（repaired=%r）" % (obj.get("repaired"),))
    ok(obj.get("alphaAfterParity") is True,
       "重算后 Alpha 聚合含新文件且与重扫一致（索引 %r / walk %r）"
       % (obj.get("alphaAfterBytes"), obj.get("alphaWalkAfterBytes")))
    ok(obj.get("loaded2") is True, "回写后再次从磁盘加载成功")
    ok(obj.get("inPlaceLagHonest") is True,
       "原地改写不触发重算，索引诚实滞后（索引 %r / 重扫 %r）"
       % (obj.get("betaBytes"), obj.get("betaWalkAfterBytes")))
    ok(obj.get("lagRepaired") == 0, "原地改写不产生 dirty 重算")
    ok(obj.get("directFileParity") is True,
       "本层直接文件增删也更新聚合（%r vs walk %r）"
       % (obj.get("betaDirectBytes"), obj.get("betaDirectWalkBytes")))
    ok(obj.get("directFilePersisted") is True, "本层直接文件变化已回写磁盘（重新加载可见）")

    # 损坏 / 版本 / 换卷
    ok(obj.get("corruptRejected") is True, "校验和损坏的文件被拒绝加载")
    ok(obj.get("rebuiltFromCorrupt") is True, "损坏后整体静默重建成功")
    ok(obj.get("corruptRecovered") is True, "重建后的索引可正常查询（未打扰用户）")
    ok(obj.get("versionMismatchRejected") is True, "版本号不符被拒绝")
    ok(obj.get("wrongVolumeRejected") is True, "卷 st_dev 变化被拒绝（换卷重建）")
    ok(obj.get("wrongRootRejected") is True, "根路径不符被拒绝")
    ok(obj.get("ttlStale") is True, "24h TTL 到期会被判定为需要重校验")

    print("[INFO] 原始自测输出：%s" % raw.strip()[-500:])
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
