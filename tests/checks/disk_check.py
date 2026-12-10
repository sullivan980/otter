#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""OTTER_SELFTEST=disk-fixture / disk-scan 输出断言（只读，fixture 只写 /tmp）。

用法：disk_check.py <自测输出文件> <fixture|scan>

fixture 覆盖：
- 1MB 真实文件 + 其硬链接：同一 inode 只计数一次（files=2，不是 3）；
- 2GB 稀疏文件：逻辑大小 2GB，实际占用接近 0，总量不应被逻辑大小拉高；
- 指向 /System 的符号链接：不跟随、不计数、不出现在条目里。

scan 覆盖：扫描 /tmp 下自建目录（两个 1MB 文件 + 一个符号链接），断言总量/文件数/top 列表。
"""
import json
import sys

MB = 1024 * 1024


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
    expect = sys.argv[2] if len(sys.argv) > 2 else "fixture"
    obj, raw = read_json_line(path)
    fails = 0

    def ok(cond, msg):
        nonlocal fails
        print(("[PASS] " if cond else "[FAIL] ") + msg)
        if not cond:
            fails += 1

    if obj is None:
        print("[FAIL] disk 自测输出不是合法 JSON；原始输出末尾：")
        print(raw[-400:])
        return 1

    if expect == "fixture":
        ok(obj.get("mode") == "disk-fixture", 'mode 必须为 "disk-fixture"（实际：%r）' % (obj.get("mode"),))
        ok(obj.get("ok") is True, "fixture 断言自报 ok=true（error：%r）" % (obj.get("error"),))
        files = obj.get("files")
        ok(is_num(files) and int(files) == 2,
           "硬链接只计一次、符号链接不计数（files 预期 2，实际 %r）" % (files,))
        total = obj.get("bytes")
        ok(is_num(total) and total < 1.5 * MB,
           "稀疏文件不按逻辑大小计入（bytes 预期 <1.5MB，实际 %r）" % (total,))
        ok(is_num(total) and total >= 0.9 * MB,
           "真实文件仍被统计（bytes 预期 ≥0.9MB，实际 %r）" % (total,))
        logical = obj.get("logicalSparseFile")
        ok(is_num(logical) and logical >= 2 * 1000 ** 3,
           "fixture 稀疏文件逻辑大小 ≥2GB（实际 %r）" % (logical,))
        real = obj.get("logicalRealFile")
        ok(is_num(real) and real >= 1_000_000, "fixture 真实文件逻辑大小 1MB（实际 %r）" % (real,))
        ok(obj.get("hardlinkCountedOnce") is True, "硬链接去重标志为 true")
        ok(obj.get("sparseExcluded") is True, "稀疏文件排除标志为 true")
        ok(obj.get("symlinkSkipped") is True, "符号链接跳过标志为 true")
        ok(not obj.get("error"), "fixture 扫描无错误（error=%r）" % (obj.get("error"),))

        # D5 下钻缓存：子树聚合 / 命中 / 未命中 / 失效 / 双重上限下的 LRU 淘汰
        ok(is_num(obj.get("cacheListings")) and obj.get("cacheListings") >= 3,
           "缓存收集到 ≥3 个目录的聚合（实际 %r）" % (obj.get("cacheListings"),))
        ok(obj.get("cacheListingsOK") is True, "根 / 子目录 / 孙目录三级都有缓存节点")
        ok(obj.get("cacheSubtreeAggregateOK") is True,
           "子目录子树聚合正确（含 deep 子目录、文件数 2）")
        sub_bytes = obj.get("cacheSubtreeBytes")
        ok(is_num(sub_bytes) and 500000 <= sub_bytes <= 900000,
           "子目录聚合值含整棵子树（a.bin 300K + deep/b.bin 200K，实际 %r）" % (sub_bytes,))
        ok(obj.get("cacheSubtreeFiles") == 2,
           "子目录聚合文件数为 2（实际 %r）" % (obj.get("cacheSubtreeFiles"),))
        ok(obj.get("cacheHit") is True, "已缓存目录命中（node(for:) 非空）")
        ok(obj.get("cacheMiss") is True, "未缓存目录正确未命中")
        ok(obj.get("cacheInvalidated") is True, "invalidate(subtree:) 清掉整棵子树缓存")
        ok(obj.get("cacheEvicted") is True, "节点数超上限时 LRU 淘汰（evictions ≥ 4）")
        est = obj.get("cacheEstimatedBytes")
        cap = obj.get("cacheMaxBytes")
        ok(is_num(est) and is_num(cap) and est <= cap,
           "估算内存不超上限（%r ≤ %r）" % (est, cap))
    elif expect == "scan":
        ok(obj.get("mode") == "disk-scan", 'mode 必须为 "disk-scan"（实际：%r）' % (obj.get("mode"),))
        ok(obj.get("ok") is True, "scan 自报 ok=true（error：%r）" % (obj.get("error"),))
        files = obj.get("files")
        ok(is_num(files) and int(files) == 2,
           "扫描文件数为 2（两个 1MB 文件；符号链接不计，实际 %r）" % (files,))
        total = obj.get("bytes")
        ok(is_num(total) and 1.5 * MB <= total <= 3 * MB,
           "扫描总量约 2MB（实际 %r；allocated size 允许少量对齐差异）" % (total,))
        ok(obj.get("truncated") is False, "样本量远小于上限，不应 truncated（实际 %r）" % (obj.get("truncated"),))
        top = obj.get("top")
        ok(isinstance(top, list) and len(top) == 2, "top 列表含 2 项（实际 %r）" % (top,))
        if isinstance(top, list):
            names = sorted(str(entry.get("name")) for entry in top if isinstance(entry, dict))
            ok(names == ["a.bin", "b.bin"] or names == ["payload-a.bin", "payload-b.bin"],
               "top 列出两个真实文件名（实际 %r）" % (names,))
            if is_num(total):
                ok(sum(entry.get("bytes", 0) for entry in top if isinstance(entry, dict)) == total,
                   "top 各项之和等于总量（%r vs %r）" % (top, total))
        ok(bool(obj.get("scannedPath")), "输出含解析后的 scannedPath（实际 %r）" % (obj.get("scannedPath"),))
        ok(not obj.get("error"), "scan 无错误（error=%r）" % (obj.get("error"),))
    elif expect == "cache-ui":
        ok(obj.get("mode") == "disk-cache", 'mode 必须为 "disk-cache"（实际：%r）' % (obj.get("mode"),))
        ok(obj.get("ok") is True, "生产路径自报 ok=true（error/实际：%r）" % (obj.get("error"),))
        ok(is_num(obj.get("rootEntries")) and obj.get("rootEntries") >= 2,
           "根目录列出 ≥2 项（实际 %r）" % (obj.get("rootEntries"),))
        ok(is_num(obj.get("alphaEntries")) and obj.get("alphaEntries") >= 2,
           "下钻 Alpha 后列出其子项（实际 %r）" % (obj.get("alphaEntries"),))
        ok(obj.get("drillFromCache") is True,
           "首次下钻即命中缓存（扫描根目录时已缓存子树聚合）")
        ok(obj.get("backFromCache") is True, "返回上一级命中缓存，不重扫")
        ok(is_num(obj.get("drillMs")) and obj.get("drillMs") <= 200,
           "下钻耗时 ≤200ms（实际 %r ms）" % (obj.get("drillMs"),))
        ok(is_num(obj.get("backMs")) and obj.get("backMs") <= 200,
           "返回耗时 ≤200ms（实际 %r ms）" % (obj.get("backMs"),))
        ok(obj.get("rescannedFromCache") is False,
           "显式重新扫描失效缓存后不再标「来自缓存」")
        ok(obj.get("rescanEntries") == obj.get("rootEntries"),
           "重扫结果与首次一致（%r vs %r）" % (obj.get("rescanEntries"), obj.get("rootEntries")))
        ok(is_num(obj.get("cacheHits")) and obj.get("cacheHits") >= 2,
           "缓存命中计数 ≥2（实际 %r）" % (obj.get("cacheHits"),))
        ok(obj.get("cacheClearedOnLeave") is True, "离开分区释放整棵缓存")
    else:
        ok(False, "未知期望类型：%s" % expect)

    print("[INFO] 原始自测输出：%s" % raw.strip()[-400:])
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())