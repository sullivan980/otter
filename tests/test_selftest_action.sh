#!/bin/bash
# T7 · D · 告警即处置：OTTER_SELFTEST=action（纯逻辑；不真发通知、不执行处置）
#
# 覆盖：磁盘告警上下文（days-left + TOP3 增长）、CPU 告警上下文（p95 对比 + pid + 持续时长）、
#       内存快照、带参深链解析、冷启动暂存守卫、通知动作只做导航（无直接删除/杀进程）。
set -o pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
source "$DIR/lib.sh"

echo "== OTTER_SELFTEST=action（告警上下文 / 带参深链 / 冷启动守卫 / 动作按钮） =="
t5_require_bin

TIMEOUT=90
if [ -n "$OTTER_SELFTEST_ACTION_TIMEOUT" ]; then TIMEOUT="$OTTER_SELFTEST_ACTION_TIMEOUT"; fi

if t5_run_selftest action "$TIMEOUT"; then
  t5_check_output "action" "$DIR/checks/action_check.py" "$T5_ST_OUT"
fi
echo "  输出摘要：$(tail -2 "$T5_ST_OUT" 2>/dev/null | tr '\n' ' ')"
t5_summary "action 自测"
exit $?