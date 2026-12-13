#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""OTTER_SELFTEST=update 输出断言（更新检查 / 安装白名单；纯逻辑 + file:// fixture，不联网）。

断言口径：
- 语义版本比较：补零相等、多位号 1.2.10 > 1.2.9、v/V 前缀、旧版本判定；
- update.json 解析：version / dmg / page / notes 四个字段都要落位；
- 兼容 GitHub Releases API 形状（tag_name + assets[].browser_download_url）；
- 缺 version 或非 JSON 必须报错，不能被当成「已是最新」；
- 远端判定：9.9.9 > 0.31.0 → available，0.30.0 → upToDate，坏 JSON → failure；
- 下载只认 https（http 直接拒）；
- 自动安装只允许 GitHub 域名（防任意地址替换应用），其它 host 必须拒。
"""
import json
import sys

REQUIRED_CHECKS = [
    "compare_minor", "compare_patch", "compare_equal", "compare_older",
    "compare_multi_digit", "compare_v_prefix",
    "parse_version", "parse_dmg", "parse_page", "parse_notes",
    "parse_api_version", "parse_api_asset",
    "parse_rejects_missing_version", "parse_rejects_non_json",
    "current_version_override",
    "feed_reports_available", "feed_reports_uptodate", "feed_reports_failure",
    "download_rejects_http",
    "trusted_github", "trusted_raw", "reject_other_host",
]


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
        print("[FAIL] update 自测输出不是合法 JSON；原始输出末尾：")
        print(raw[-400:])
        return 1

    ok(obj.get("mode") == "update", 'mode 必须为 "update"（实际：%r）' % (obj.get("mode"),))
    ok(obj.get("ok") is True, "fixture 自报 ok=true（info：%r）" % (obj.get("info"),))

    checks = obj.get("checks") or {}
    ok(isinstance(checks, dict) and len(checks) >= 20,
       "断言条目 >= 20（实际 %d）" % (len(checks) if isinstance(checks, dict) else -1))

    missing = [k for k in REQUIRED_CHECKS if k not in checks]
    ok(not missing, "关键断言齐全（缺：%r）" % (missing,))

    failed = sorted(k for k, v in checks.items() if v is not True)
    ok(not failed, "所有断言为 true（失败项：%r）" % (failed,))

    info = obj.get("info") or {}
    ok(info.get("checks_failed") == 0, "checks_failed = 0（实际 %r）" % (info.get("checks_failed"),))
    ok(info.get("fixture_version") == "9.9.9",
       "fixture 版本解析为 9.9.9（实际 %r）" % (info.get("fixture_version"),))

    print("[INFO] 原始自测输出：%s" % raw.strip()[-400:])
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
