#!/bin/bash
# T5 · OTTER_SELFTEST=menubar 菜单栏格式断言（只读，无需 AX 权限）
# 由 MenuBarFormat.selfTestJSON() 生成样例，不启动 GUI、不依赖偏好。
set -o pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
source "$DIR/lib.sh"

echo "== OTTER_SELFTEST=menubar（格式规范：不补零 / 单位 / 空态回退） =="
t5_require_bin
if t5_run_selftest menubar 30; then
  t5_check_output "menubar" "$DIR/checks/menubar_check.py" "$T5_ST_OUT"
fi
echo "  输出摘要：$(tail -2 "$T5_ST_OUT" 2>/dev/null | tr '\n' ' ')"
unset OTTER_SNAPSHOT_DIR
echo
echo "== OTTER_SELFTEST=menubar-image（D17 紧凑合并：真实渲染路径离屏产物） =="
SHOTS="$T5_TMP/menubar-shots"
rm -rf "$SHOTS"
OUT="$T5_TMP/selftest-menubar-image.out"
env OTTER_SELFTEST=menubar-image OTTER_SNAPSHOT_DIR="$SHOTS" perl -e 'alarm shift; exec @ARGV' 60 "$T5_BIN" >"$OUT" 2>"$T5_TMP/selftest-menubar-image.err"
RC=$?
if [ "$RC" -eq 0 ]; then
  T5_ST_OUT="$OUT"
  t5_check_output "menubar-image" "$DIR/checks/menubar_image_check.py" "$OUT"
else
  t5_fail "OTTER_SELFTEST=menubar-image 退出码 $RC（stderr：$(tail -2 "$T5_TMP/selftest-menubar-image.err" 2>/dev/null | tr '\n' ' ')）"
fi
echo "  输出摘要：$(tail -2 "$OUT" 2>/dev/null | tr '\n' ' ')"
t5_summary "menubar 格式"
exit $?
