#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""错误路径自测断言（只读 / 只操作 /tmp）。

用法：error_check.py <自测输出文件> <uninstall-empty|disk-missing|unknown-mode>

覆盖仍存在的三条守护路径（插件/trash-empty 已随子系统删除）：
- uninstall-empty：枚举目录为空时返回 ok=false + 明确 error，进程不崩溃；
- disk-missing：扫描不存在目录时 bytes/files=0 + 明确 error；
- unknown-mode：未知 OTTER_SELFTEST 模式返回 ok=false，不静默成功。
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
    expect = sys.argv[2]
    obj, raw = read_json_line(path)
    fails = 0

    def ok(cond, msg):
        nonlocal fails
        print(("[PASS] " if cond else "[FAIL] ") + msg)
        if not cond:
            fails += 1

    if obj is None:
        print("[FAIL] 错误路径自测输出不是合法 JSON；原始输出末尾：")
        print(raw[-400:])
        return 1

    if expect == "uninstall-empty":
        ok(obj.get("mode") == "uninstall", 'mode 必须为 "uninstall"（实际：%r）' % (obj.get("mode"),))
        ok(obj.get("ok") is False, "空目录返回 ok=false（实际 %r）" % (obj.get("ok"),))
        apps = obj.get("apps")
        ok(is_num(apps) and int(apps) == 0, "枚举到 0 个应用（实际 %r）" % (apps,))
        ok(isinstance(obj.get("error"), str) and obj.get("error").strip(),
           "错误信息非空（实际 %r）" % (obj.get("error"),))
    elif expect == "disk-missing":
        ok(obj.get("mode") == "disk-scan", 'mode 必须为 "disk-scan"（实际：%r）' % (obj.get("mode"),))
        ok(obj.get("ok") is False, "不存在目录返回 ok=false（实际 %r）" % (obj.get("ok"),))
        ok(obj.get("bytes") == 0, "不存在目录 bytes=0（实际 %r）" % (obj.get("bytes"),))
        ok(obj.get("files") == 0, "不存在目录 files=0（实际 %r）" % (obj.get("files"),))
        err = obj.get("error")
        ok(isinstance(err, str) and ("不存在" in err or "不是目录" in err),
           "错误信息说明路径问题（实际 %r）" % (err,))
    elif expect == "unknown-mode":
        ok(obj.get("mode") == "otter-unknown-mode",
           'mode 原样回显（实际：%r）' % (obj.get("mode"),))
        ok(obj.get("ok") is False, "未知模式返回 ok=false（实际 %r）" % (obj.get("ok"),))
        err = obj.get("error")
        ok(isinstance(err, str) and "未知" in err, "错误信息说明未知模式（实际 %r）" % (err,))
    else:
        ok(False, "未知期望类型：%s" % expect)

    print("[INFO] 原始自测输出：%s" % raw.strip()[-300:])
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())