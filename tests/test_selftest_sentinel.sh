#!/bin/bash
# T6 · P2「海獭哨兵」验收：OTTER_SELFTEST=sentinel（纯逻辑回放 + 真实快照/内存实测）
#
# 覆盖：每进程状态字节数、P²/EWMA 精度、学习期静默、基线冻结、top-K 滞回、pid 复用、
#       3σ 阶跃 ≤60s 召回、平稳段/尖峰/下阶跃误报、与静态阈值方案的误报对比。
set -o pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
source "$DIR/lib.sh"

echo "== OTTER_SELFTEST=sentinel（每进程基线 / 学习期 / 阶跃召回 / 误报对比） =="
t5_require_bin
if t5_run_selftest sentinel 120; then
  t5_check_output "sentinel" "$DIR/checks/sentinel_check.py" "$T5_ST_OUT"
fi
echo "  输出摘要：$(tail -2 "$T5_ST_OUT" 2>/dev/null | tr '\n' ' ')"
t5_summary "sentinel 自测"
exit $?
