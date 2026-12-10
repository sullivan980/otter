#!/bin/bash
# T5 · OTTER_SELFTEST=alerts 断言（纯逻辑：固定时间轴，不读真实偏好、不发通知、不起 GUI）
#
# 覆盖 D3 告警防抖：持续 N 秒才告警、冷却、回落重置、采样空档保护、reset。
set -o pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
source "$DIR/lib.sh"

echo "== OTTER_SELFTEST=alerts（持续 N 秒才告警 / 冷却 / 回落重置 / 采样空档） =="
t5_require_bin
if t5_run_selftest alerts 60; then
  t5_check_output "alerts" "$DIR/checks/alerts_check.py" "$T5_ST_OUT"
fi
echo "  输出摘要：$(tail -2 "$T5_ST_OUT" 2>/dev/null | tr '\n' ' ')"
t5_summary "alerts 自测"
exit $?