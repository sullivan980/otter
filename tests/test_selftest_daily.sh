#!/bin/bash
# T9 · 波次F「海獭日报」：OTTER_SELFTEST=daily（fixture 只写 /tmp）
#
# 覆盖：
#   合成 30 天快照 + 24h 哨兵日志 → 双语三行日报槽位填充；
#   缺素材降级（磁盘时间线 / 哨兵日志 / 趋势预测）；
#   20h 节流边界（19h / 19h59m / 20h / 首次）；
#   哨兵日志 200 条环形截断、<50KB 落盘、损坏自愈；
#   日报历史最近 7 条；
#   菜单栏表情态 calm → alert → sleep 切换 + 三态离屏渲染互异且非空白。
set -o pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
source "$DIR/lib.sh"

echo "== OTTER_SELFTEST=daily（模板日报 / 20h 节流 / 200 条环形日志 / 表情态） =="
t5_require_bin
if t5_run_selftest daily 120; then
  t5_check_output "daily" "$DIR/checks/daily_check.py" "$T5_ST_OUT"
fi
echo "  输出摘要：$(tail -2 "$T5_ST_OUT" 2>/dev/null | tr '\n' ' ')"

t5_summary "daily 自测"
exit $?
