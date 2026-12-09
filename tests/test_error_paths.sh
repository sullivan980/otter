#!/bin/bash
# T5 · 错误路径守护（只读；临时目录只在 /tmp）
#
# 插件系统与 SafeTrashService 已删除，原插件/trash-empty 用例一并废除；
# 这里只保留仍存在子系统的三条守护：
#   1) 卸载枚举目录为空：返回 ok=false + error，不崩溃；
#   2) 磁盘扫描不存在目录：bytes/files=0 + error，不崩溃；
#   3) 未知 OTTER_SELFTEST 模式：ok=false，不静默成功。
set -o pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
source "$DIR/lib.sh"

echo "== 错误路径（全部只读；临时目录 + 不存在路径，不删除任何真实文件） =="
t5_require_bin

# 1) 卸载枚举目录为空
EMPTY_APPS="$T5_TMP/uninstall-empty-apps"
rm -rf "$EMPTY_APPS"
mkdir -p "$EMPTY_APPS"
export OTTER_UNINSTALL_TEST_APPS="$EMPTY_APPS"
export OTTER_UNINSTALL_TEST_HOME="$T5_TMP/uninstall-empty-home"
if t5_run_selftest uninstall 60; then
  t5_check_output "uninstall/空应用目录" "$DIR/checks/error_check.py" "$T5_ST_OUT" uninstall-empty
fi
unset OTTER_UNINSTALL_TEST_APPS
unset OTTER_UNINSTALL_TEST_HOME

# 2) 磁盘扫描不存在目录
export OTTER_DISK_PATH="$T5_TMP/disk-not-exist"
rm -rf "$OTTER_DISK_PATH"
if t5_run_selftest disk-scan 60; then
  t5_check_output "disk/不存在目录" "$DIR/checks/error_check.py" "$T5_ST_OUT" disk-missing
fi
unset OTTER_DISK_PATH

# 3) 未知自测模式
if t5_run_selftest otter-unknown-mode 30; then
  t5_check_output "selftest/未知模式" "$DIR/checks/error_check.py" "$T5_ST_OUT" unknown-mode
fi

t5_summary "错误路径"
exit $?
