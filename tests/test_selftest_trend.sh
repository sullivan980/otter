#!/bin/bash
# T5 · OTTER_SELFTEST=trend-fixture 断言（纯逻辑；fixture 只写 /tmp）
#
# 覆盖 P3 趋势外推：已知斜率误差 <10%、平稳序列不输出假天数、
# 40GB 单日尖峰不污染 Theil-Sen 斜率、90 天环形缓冲、purgeable 往返。
set -o pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
source "$DIR/lib.sh"

echo "== OTTER_SELFTEST=trend-fixture（Theil-Sen / MAD 噪声地板 / 尖峰稳健性） =="
t5_require_bin
if t5_run_selftest trend-fixture 90; then
  t5_check_output "trend-fixture" "$DIR/checks/trend_check.py" "$T5_ST_OUT"
fi
echo "  输出摘要：$(tail -2 "$T5_ST_OUT" 2>/dev/null | tr '\n' ' ')"

t5_summary "trend 自测"
exit $?
