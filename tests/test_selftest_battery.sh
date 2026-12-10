#!/bin/bash
# T5 · OTTER_SELFTEST=battery 断言（IOKit 只读一次）
#
# 覆盖 D7：循环次数 / 最大容量% / 温度（可能不可用）/ 是否充电；无电池机型判 present=false。
set -o pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
source "$DIR/lib.sh"

echo "== OTTER_SELFTEST=battery（按需读取一次 AppleSmartBattery） =="
t5_require_bin
if t5_run_selftest battery 30; then
  t5_check_output "battery" "$DIR/checks/battery_check.py" "$T5_ST_OUT"
fi
echo "  输出摘要：$(tail -2 "$T5_ST_OUT" 2>/dev/null | tr '\n' ' ')"
t5_summary "battery 自测"
exit $?