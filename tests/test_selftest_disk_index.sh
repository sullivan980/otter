#!/bin/bash
# T5 · OTTER_SELFTEST=disk-index-fixture 断言（只读；fixture 只写 /tmp）
#
# 覆盖 P1 惰性目录聚合索引：定长记录 + arena、du 口径 0 误差、二次下钻 p95、
# mtime 一致性命中、dirty 惰性重算与回写、损坏/换卷静默重建、原地改写的诚实滞后。
set -o pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
source "$DIR/lib.sh"

echo "== OTTER_SELFTEST=disk-index-fixture（目录索引：构建/命中/重算/损坏重建） =="
t5_require_bin
if t5_run_selftest disk-index-fixture 90; then
  t5_check_output "disk-index-fixture" "$DIR/checks/disk_index_check.py" "$T5_ST_OUT"
fi
echo "  输出摘要：$(tail -2 "$T5_ST_OUT" 2>/dev/null | tr '\n' ' ')"

echo
echo "== OTTER_SELFTEST=disk-index-ui（生产路径：索引命中 → 下钻 → dirty 重算） =="
if t5_run_selftest disk-index-ui 90; then
  t5_check_output "disk-index-ui" "$DIR/checks/disk_index_check.py" "$T5_ST_OUT" ui
fi
echo "  输出摘要：$(tail -2 "$T5_ST_OUT" 2>/dev/null | tr '\n' ' ')"

t5_summary "disk-index 自测"
exit $?
