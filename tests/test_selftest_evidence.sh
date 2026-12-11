#!/bin/bash
# T7 · C · 证据链清理：OTTER_SELFTEST=evidence（只读；fixture 只写 /tmp）
#
# 覆盖：已卸载应用缓存（孤儿）/ 在装应用缓存 / 活跃增长的 DerivedData / 陈旧日志
#       → 置信档、孤儿判定、证据串、默认排序（安全度×体积，可切回纯大小）、
#       低置信默认不勾、证据链开/关扫描耗时增幅。
set -o pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
source "$DIR/lib.sh"

echo "== OTTER_SELFTEST=evidence（证据链：置信档 / 孤儿 / 证据串 / 排序 / 耗时增幅） =="
t5_require_bin

TIMEOUT=180
if [ -n "$OTTER_SELFTEST_EVIDENCE_TIMEOUT" ]; then TIMEOUT="$OTTER_SELFTEST_EVIDENCE_TIMEOUT"; fi

if t5_run_selftest evidence "$TIMEOUT"; then
  t5_check_output "evidence" "$DIR/checks/evidence_check.py" "$T5_ST_OUT"
fi
echo "  输出摘要：$(tail -2 "$T5_ST_OUT" 2>/dev/null | tr '\n' ' ')"
t5_summary "evidence 自测"
exit $?