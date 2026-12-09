#!/bin/bash
# T5 · OTTER_SELFTEST=uninstall-fixture（/tmp 假 app + 假 home，验证移入系统废纸篓）
#
# 需要触摸废纸篓，直启会被 DSH 沙箱/TCC 拒绝；这里用 LaunchServices 启动一个
# 带 LSEnvironment 的临时 .app 副本（见 tests/lib.sh t5_open_selftest）。
set -o pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
source "$DIR/lib.sh"

echo "== OTTER_SELFTEST=uninstall-fixture（枚举 → 扫描 → 移入废纸篓） =="
t5_require_bin

OUT="$T5_TMP/uninstall-fixture.json"
TIMEOUT=120
if [ -n "$OTTER_SELFTEST_UNINSTALL_FIXTURE_TIMEOUT" ]; then TIMEOUT="$OTTER_SELFTEST_UNINSTALL_FIXTURE_TIMEOUT"; fi

if t5_open_selftest uninstall-fixture "$OUT" "$TIMEOUT"; then
  t5_check_output "uninstall-fixture" "$DIR/checks/uninstall_fixture_check.py" "$T5_ST_OUT"
fi
echo "  输出摘要：$(tail -2 "$T5_ST_OUT" 2>/dev/null | tr '\n' ' ')"
t5_summary "uninstall-fixture 自测"
exit $?
