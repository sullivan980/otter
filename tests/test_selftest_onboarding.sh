#!/bin/bash
# T5 · OTTER_SELFTEST=onboarding 断言（纯逻辑，不弹真窗口）
#
# 覆盖首启权限引导：FDA/通知/登录项状态映射、「刚授权未重启」、
# 「跳过→不再弹 / 新会话再弹」、深链与文案完整性。
set -o pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
source "$DIR/lib.sh"

echo "== OTTER_SELFTEST=onboarding（权限状态映射 / 跳过不再弹 / 深链 / 文案） =="
t5_require_bin

TIMEOUT=60
if [ -n "$OTTER_SELFTEST_ONBOARDING_TIMEOUT" ]; then TIMEOUT="$OTTER_SELFTEST_ONBOARDING_TIMEOUT"; fi

T0="$(t5_now_ms)"
if t5_run_selftest onboarding "$TIMEOUT"; then
  T1="$(t5_now_ms)"
  echo "  自测耗时 $((T1 - T0)) ms"
  t5_check_output "onboarding" "$DIR/checks/onboarding_check.py" "$T5_ST_OUT"
fi
echo "  输出摘要：$(tail -2 "$T5_ST_OUT" 2>/dev/null | tr '\n' ' ')"
t5_summary "onboarding 自测"
exit $?
