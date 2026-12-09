#!/bin/bash
# T5 · OTTER_SELFTEST=clean 原生清理只读预览断言（绝不执行清理/删除/移入废纸篓）
#
# 批 1 后清理语义：普通项移入系统废纸篓（Finder 可恢复），系统缓存提权直删；
# 本测试只调用 preview()，不调用 run()，也不写任何目录。
set -o pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
source "$DIR/lib.sh"

echo "== OTTER_SELFTEST=clean（原生 preview 分类/大小，只读） =="
t5_require_bin

TIMEOUT=180
if [ -n "$OTTER_SELFTEST_CLEAN_TIMEOUT" ]; then TIMEOUT="$OTTER_SELFTEST_CLEAN_TIMEOUT"; fi

T0="$(t5_now_ms)"
if t5_run_selftest clean "$TIMEOUT"; then
  T1="$(t5_now_ms)"
  echo "  预览耗时 $((T1 - T0)) ms"
  t5_check_output "clean" "$DIR/checks/clean_check.py" "$T5_ST_OUT"
fi
echo "  输出摘要：$(tail -2 "$T5_ST_OUT" 2>/dev/null | tr '\n' ' ')"
t5_summary "clean 只读预览自测"
exit $?
