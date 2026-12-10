#!/bin/bash
# T5 · OTTER_SELFTEST=disk-fixture / disk-scan 断言（只读；fixture 只写 /tmp）
#
# 覆盖 DiskView 的占用统计口径：稀疏文件按实际占用、硬链接去重、符号链接不跟随。
set -o pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
source "$DIR/lib.sh"

echo "== OTTER_SELFTEST=disk-fixture（稀疏/硬链接/符号链接） =="
t5_require_bin
if t5_run_selftest disk-fixture 60; then
  t5_check_output "disk-fixture" "$DIR/checks/disk_check.py" "$T5_ST_OUT" fixture
fi
echo "  输出摘要：$(tail -2 "$T5_ST_OUT" 2>/dev/null | tr '\n' ' ')"

echo
echo "== OTTER_SELFTEST=disk-scan（自建 /tmp 目录，与 du 口径对照） =="
SCAN_DIR="$T5_TMP/disk-scan-fixture"
rm -rf "$SCAN_DIR"
mkdir -p "$SCAN_DIR"
if command -v mkfile >/dev/null 2>&1; then
  mkfile 1m "$SCAN_DIR/a.bin"
  mkfile 1m "$SCAN_DIR/b.bin"
else
  dd if=/dev/zero of="$SCAN_DIR/a.bin" bs=1024 count=1024 >/dev/null 2>&1
  dd if=/dev/zero of="$SCAN_DIR/b.bin" bs=1024 count=1024 >/dev/null 2>&1
fi
ln -s /System "$SCAN_DIR/syslink"
export OTTER_DISK_PATH="$SCAN_DIR"
if t5_run_selftest disk-scan 60; then
  t5_check_output "disk-scan" "$DIR/checks/disk_check.py" "$T5_ST_OUT" scan
fi
unset OTTER_DISK_PATH
echo "  输出摘要：$(tail -2 "$T5_ST_OUT" 2>/dev/null | tr '\n' ' ')"

echo
echo "== OTTER_SELFTEST=disk-cache（下钻缓存生产路径：scan → drill → goUp → rescan） =="
if t5_run_selftest disk-cache 90; then
  t5_check_output "disk-cache" "$DIR/checks/disk_check.py" "$T5_ST_OUT" cache-ui
fi
echo "  输出摘要：$(tail -2 "$T5_ST_OUT" 2>/dev/null | tr '\n' ' ')"

t5_summary "disk 自测"
exit $?
