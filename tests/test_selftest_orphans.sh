#!/bin/bash
# T5 · OTTER_SELFTEST=orphans-fixture 断言（只读；fixture 只写 /tmp）
#
# 覆盖 D4 孤儿残留反向扫描的分级口径：
#   · 可匹配（bundleId / 名称 / TeamID+group 前缀）→ 排除；
#   · 不可匹配 → 高置信度（默认勾选）；
#   · 系统前缀（com.apple.* / org.cups.*）→ 低置信度（默认不勾选）。
# 只做扫描分级断言，不触碰废纸篓（删除路径复用卸载分区的 trashDetailed，已由 uninstall-fixture 覆盖）。
set -o pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
source "$DIR/lib.sh"

echo "== OTTER_SELFTEST=orphans-fixture（可匹配 / 不可匹配 / 系统前缀三类分级） =="
t5_require_bin

TIMEOUT=120
if [ -n "$OTTER_SELFTEST_ORPHANS_TIMEOUT" ]; then TIMEOUT="$OTTER_SELFTEST_ORPHANS_TIMEOUT"; fi

T0="$(t5_now_ms)"
if t5_run_selftest orphans-fixture "$TIMEOUT"; then
  T1="$(t5_now_ms)"
  echo "  扫描耗时 $((T1 - T0)) ms"
  t5_check_output "orphans-fixture" "$DIR/checks/orphans_check.py" "$T5_ST_OUT"
fi
echo "  输出摘要：$(tail -2 "$T5_ST_OUT" 2>/dev/null | tr '\n' ' ')"
t5_summary "orphans-fixture 自测"
exit $?