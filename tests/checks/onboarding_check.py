#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""OTTER_SELFTEST=onboarding 输出断言（纯逻辑，不弹窗口）。

覆盖首启引导的权限状态映射与首启门控：
- FDA：已授权=已开启；未授权但去点过设置=需重启；读不到=未开启；
- 通知 / 登录项状态映射；
- 「跳过→不再弹」与「新会话再弹」；
- 深链与文案完整性。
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
        print("[FAIL] onboarding 自测输出不是合法 JSON；原始输出末尾：")
        print(raw[-400:])
        return 1

    checks = obj.get("checks") or {}
    ok(obj.get("mode") == "onboarding",
       'mode 必须为 "onboarding"（实际：%r）' % (obj.get("mode"),))
    ok(obj.get("ok") is True, "自测整体 ok=true（failures=%r）" % (obj.get("failures"),))
    ok(obj.get("failures") == [], "无失败断言（实际：%r）" % (obj.get("failures"),))
    ok(isinstance(checks, dict) and len(checks) >= 30,
       "断言条目 >= 30（实际：%d）" % (len(checks) if isinstance(checks, dict) else -1))
    ok(all(value is True for value in checks.values()),
       "所有子断言为 true（失败：%r）" % ([k for k, v in checks.items() if v is not True],))

    required = [
        "fdaGranted", "fdaDeniedNotRequested", "fdaDeniedRequestedRestart",
        "fdaUnknownTreatedOff", "notificationAuthorized", "notificationDenied",
        "loginEnabled", "loginNotRegistered", "statusTextGranted", "statusTextRestart",
        "deepLinkPrimary", "deepLinkFallback", "deepLinkShared", "copyComplete",
        "forbiddenWords", "gateFreshShows", "gateFreshCompletedHidden",
        "gateFreshLegacyHidden", "gatePriorInstallHidden", "gateUpgradeHidden", "gateReinstallShows",
        "gateSameInstallDoneHidden", "gateSameInstallNotDoneShows", "gateEnvSkipHidden",
        "priorInstallMarker", "autoCompleteBoth", "autoCompleteNeedsBothFdaOnly", "autoCompleteNeedsBothNotifOnly",
        "notificationsGrantedMapping", "stampRoundTrip", "markCompleted", "resetClears",
    ]
    missing = [key for key in required if key not in checks]
    ok(not missing, "关键断言齐全（缺：%r）" % (missing,))

    ok(obj.get("completed_key") == "otterOnboardingPermissionsDone",
       "完成标记 key 固定（实际：%r）" % (obj.get("completed_key"),))
    ok(obj.get("step_count") == 5, "引导为 5 步（实际：%r）" % (obj.get("step_count"),))
    ok(obj.get("fda_primary_url")
       == "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles",
       "FDA 深链主候选正确（实际：%r）" % (obj.get("fda_primary_url"),))

    print("------------------------------------------------------------")
    if fails:
        print("[FAIL] onboarding 断言失败 %d 项" % fails)
        return 1
    print("[PASS] onboarding 自测全部通过（%d 项）" % len(checks))
    return 0


if __name__ == "__main__":
    sys.exit(main())
