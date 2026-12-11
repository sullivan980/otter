#!/bin/bash
# T6 · P5「自适应采样」验收：
#   1) OTTER_SELFTEST=sampling 纯逻辑/真实测量（公式、分层、缓存、抗抖、计数器）；
#   2) 活体 fire 计数：真起 GUI 进程，用 OTTER_SAMPLING_STATS 落盘计数器，
#      空闲态唤醒间隔与 5s 基线比降幅必须 ≥5×（powermetrics 需 sudo，被沙箱拦，用此口径）。
set -o pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
source "$DIR/lib.sh"

echo "== OTTER_SELFTEST=sampling（自适应节拍 / 分层 / 名缓存 / 抗抖 / 计数器） =="
t5_require_bin
if t5_run_selftest sampling 120; then
  t5_check_output "sampling" "$DIR/checks/sampling_check.py" "$T5_ST_OUT"
fi
echo "  输出摘要：$(tail -2 "$T5_ST_OUT" 2>/dev/null | tr '\n' ' ')"

echo
echo "== 活体 fire 计数（真实 GUI 进程空闲 N 秒） =="
LIVE_SECS="${OTTER_LIVE_SECS:-300}"
STATS="$T5_TMP/sampling-stats.json"
OUT="$T5_TMP/sampling-live.stdout"
rm -f "$STATS"
t5_kill_app
env OTTER_NO_ONBOARD=1 OTTER_SAMPLING_STATS="$STATS" OTTER_SAMPLING_STATS_AFTER="$LIVE_SECS" \
  "$T5_BIN" >"$OUT" 2>&1 &
LIVE_PID=$!
disown "$LIVE_PID" 2>/dev/null || true
if ! t5_wait_process "$LIVE_PID" 5; then
  t5_fail "活体采样：进程启动后 5 秒内退出（见 $OUT）"
else
  echo "  已启动 pid=$LIVE_PID，等待 ${LIVE_SECS}s 后落盘计数器…"
  i=0
  while [ "$i" -lt $((LIVE_SECS + 120)) ]; do
    if [ -s "$STATS" ]; then break; fi
    sleep 1
    i=$((i + 1))
  done
  if [ -s "$STATS" ]; then
    t5_check_output "sampling-live" "$DIR/checks/sampling_live_check.py" "$STATS" 90 "$LIVE_SECS"
  else
    t5_fail "活体采样：${LIVE_SECS}s + 120s 内未写出 $STATS（日志末尾：$(tail -2 "$OUT" 2>/dev/null | tr '\n' ' ')）"
  fi
fi
t5_kill_app
t5_summary "sampling 自测"
exit $?
