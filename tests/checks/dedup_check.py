#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""OTTER_SELFTEST=dedup 输出断言（P6 重复大文件三级漏斗；fixture 只写 /tmp）。

数学性质对照：
- S1 按精确字节数分组：内容相等 ⇒ 大小相等 ⇒ 零假阴（3×100MB 真副本必须全找到）；
- S2 首尾 4KB 指纹：同大小不同内容可能同指纹（fixture 故意构造首尾相同），
  必须进入 S3 并被整文件 SHA256 拆开（假阳性=0，s3Splits≥1）；
- S3 全文件确认：所有报告组的字节内容相同；
- 硬链接同 inode 只回收一次（组内 3 路径 / 2 inode，额外占用 0）；
- 稀疏文件按 allocatedSize 算可回收（逻辑 100MB，实际 ~1MB）；
- 10k 个 <1MB 干扰文件不得进入候选；
- 扫描期 footprint < 60MB、S2 IO = 候选数×8KB（40GB/6k 约 48MB 的线性模型）。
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
        print("[FAIL] dedup 自测输出不是合法 JSON；原始输出末尾：")
        print(raw[-400:])
        return 1

    print("[INFO] 原始自测输出：%s" % raw.strip()[-900:])

    ok(obj.get("mode") == "dedup", 'mode 必须为 "dedup"（实际：%r）' % (obj.get("mode"),))
    ok(obj.get("ok") is True, "fixture 自报 ok=true（error：%r）" % (obj.get("error"),))
    ok(not obj.get("error"), "扫描无错误（error=%r）" % (obj.get("error"),))

    # ---- S1：大小分组 / 阈值 ----
    ok(obj.get("scannedFiles") == 10010,
       "枚举到 10010 个普通文件（10k 干扰 + 10 个候选），实际 %r" % (obj.get("scannedFiles"),))
    ok(obj.get("skippedSmall") == 10000,
       "10k 个 <1MB 干扰文件全部被 S1 排除（skippedSmall=%r）" % (obj.get("skippedSmall"),))
    ok(obj.get("candidateFiles") == 10,
       ">1MB 候选 = 10（3 副本 + 2 同大小 + 3 硬链接路径 + 2 稀疏），实际 %r" % (obj.get("candidateFiles"),))
    ok(obj.get("uniqueCandidates") == 9,
       "候选去重后 9 个 inode（同 inode 硬链接只算一次哈希），实际 %r" % (obj.get("uniqueCandidates"),))
    ok(obj.get("sizeGroups") == 2,
       "只对 2 个大小冲突组进入 S2（100MB 组 / 2MB 组），实际 %r" % (obj.get("sizeGroups"),))

    # ---- S2：首尾指纹 IO 与是否进入 S3 ----
    ok(obj.get("s2Files") == 9,
       "S2 对 9 个唯一 inode 各读一次指纹，实际 %r" % (obj.get("s2Files"),))
    ok(obj.get("s2BytesRead") == 9 * 8 * 1024,
       "S2 IO = 9×8KB = 73728B（只读首尾各 4KB；40GB/6k 量级约 48MB），实际 %r"
       % (obj.get("s2BytesRead"),))
    ok(obj.get("s2Subgroups") == 4,
       "S2 分出 4 个指纹子组（100MB 两种内容 / 2MB 两种内容），实际 %r" % (obj.get("s2Subgroups"),))
    ok(obj.get("s3Files") == 9,
       "S3 对 4 个子组里的 9 个文件整文件确认，实际 %r" % (obj.get("s3Files"),))
    ok(obj.get("s3BytesRead") == 5 * 100 * 1024 * 1024 + 4 * 2 * 1024 * 1024,
       "S3 读取 = 5×100MB（3 真副本 + 2 稀疏）+ 4×2MB = 508MB，实际 %r"
       % (obj.get("s3BytesRead"),))
    ok(obj.get("s3Splits") == 1,
       "同大小同首尾指纹的 2 文件被 S3 拆开（S2 假阳性被全量确认归零），实际 %r"
       % (obj.get("s3Splits"),))
    ok(obj.get("s3SplitExercised") is True, "S3 拆分路径确实被执行")

    # ---- 数学性质：零假阴 / 零假阳性 / 跨组唯一 ----
    ok(obj.get("falseNegative") is False, "零假阴：3 个真副本 + 硬链接组 + 稀疏组全部找到")
    ok(obj.get("falsePositive") is False, "零假阳性：内容不同的同大小文件没有进任何组")
    ok(obj.get("dupAllFound") is True, "3 个 100MB 真副本全部在同一组")
    ok(obj.get("dupCount") == 3, "真副本组路径数 = 3（实际 %r）" % (obj.get("dupCount"),))
    ok(obj.get("crossGroupUnique") is True, "一个路径只出现在一个重复组（跨组唯一）")
    ok(obj.get("noSmallInResults") is True, "结果中没有 <1MB 的干扰文件")
    ok(obj.get("unexpectedGroups") is False,
       "重复组总数恰为 3（多余组说明假阳性/漏配）")
    ok(obj.get("groupCount") == 3, "groupCount=3（实际 %r）" % (obj.get("groupCount"),))
    ok(obj.get("duplicateFiles") == obj.get("expectedDupFiles") == 8,
       "命中的重复路径 8 条（3 + 3 硬链接 + 2 稀疏），实际 %r"
       % (obj.get("duplicateFiles"),))

    # ---- 推荐保留 / 勾选数学 ----
    ok(obj.get("keepNewest") is True, "默认推荐保留 mtime 最新者")
    ok(obj.get("selectionDefaultOK") is True, "默认勾选（除保留外）的可回收量 == 组可回收总量")
    ok(obj.get("recommendedBytes") == obj.get("reclaimableBytes"),
       "推荐勾选可回收 %r == 组统计 %r" % (obj.get("recommendedBytes"), obj.get("reclaimableBytes")))
    ok(obj.get("hardlinkSelectionOK") is True,
       "只选硬链接副本回收 0；副本+本体才回收该 inode 的分配字节")

    # ---- 硬链接 ----
    ok(obj.get("hardlinkPaths") == 3,
       "硬链接组含 3 条路径，实际 %r" % (obj.get("hardlinkPaths"),))
    ok(obj.get("hardlinkInodes") == 2,
       "硬链接组只有 2 个不同 inode，实际 %r" % (obj.get("hardlinkInodes"),))
    ok(obj.get("hardlinkExtraZero") is True, "硬链接副本行标 0 额外占用")
    ok(obj.get("hardlinkFileBytes") == 2 * 1024 * 1024, "硬链接组单文件 2MB")
    ok(obj.get("hardlinkReclaimable") == obj.get("hardlinkAllocated"),
       "硬链接组可回收 = 一个 inode 的 allocated（%r），不是按路径数×大小"
       % (obj.get("hardlinkReclaimable"),))

    # ---- 稀疏文件 ----
    ok(obj.get("sparseLogical") == 100 * 1024 * 1024, "稀疏文件逻辑大小 100MB")
    ok(is_num(obj.get("sparseAllocated")) and 0 < obj.get("sparseAllocated") < obj.get("sparseLogical") / 10,
       "稀疏文件实际分配 %r B 远小于逻辑大小" % (obj.get("sparseAllocated"),))
    ok(obj.get("sparseReclaimable") == obj.get("sparseAllocated"),
       "稀疏组可回收按 allocatedSize 口径 = 一个 inode 的分配字节，实际 %r"
       % (obj.get("sparseReclaimable"),))
    ok(obj.get("sparseAllocatedBasis") is True, "稀疏文件 allocatedSize 口径断言成立")

    # ---- 取消 ----
    ok(obj.get("cancelHonored") is True, "在 S3 分块中途取消能立刻返回 cancelled")
    ok(is_num(obj.get("cancelMs")) and obj.get("cancelMs") < 3000,
       "取消耗时 %r ms < 3000ms" % (obj.get("cancelMs"),))

    # ---- 性能口径 ----
    fp_peak = obj.get("footprintPeakMB") if is_num(obj.get("footprintPeakMB")) else -1
    ok(0 < fp_peak <= 60,
       "扫描期 footprint 峰值 %.2f MB < 60MB（RSS 峰值 %.1f MB，含共享框架）"
       % (fp_peak, obj.get("rssPeakMB") if is_num(obj.get("rssPeakMB")) else -1))
    ok(is_num(obj.get("elapsedMs")) and obj.get("elapsedMs") < 8000,
       "fixture 扫描耗时 %r ms < 8s" % (obj.get("elapsedMs"),))
    ok(is_num(obj.get("progressEvents")) and obj.get("progressEvents") > 0,
       "进度回调有输出（阶段/已扫/已读字节）")
    ok(is_num(obj.get("reclaimableBytes")) and obj.get("reclaimableBytes") > 0,
       "可回收字节总和 > 0（%r）" % (obj.get("reclaimableBytes"),))

    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())