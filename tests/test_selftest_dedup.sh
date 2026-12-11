#!/bin/bash
# T8 · P6 重复大文件三级漏斗：OTTER_SELFTEST=dedup（fixture 只写 /tmp）
#
# 覆盖：
#   S1 大小分组（>1MB 阈值、10k 小文件排除、构造性零假阴）
#   S2 首尾 4KB 指纹（同大小不同内容先同指纹，S3 必须拆开）
#   S3 全文件 SHA256（假阳性=0）
#   硬链接 0 额外占用 / 稀疏文件 allocatedSize 口径 / 推荐保留 mtime 最新者 /
#   勾选可回收数学 / 取消 / 扫描期 footprint。
set -o pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
source "$DIR/lib.sh"

echo "== OTTER_SELFTEST=dedup（三级漏斗：S1 大小 / S2 首尾指纹 / S3 全量确认） =="
t5_require_bin

TIMEOUT=240
if [ -n "$OTTER_SELFTEST_DEDUP_TIMEOUT" ]; then TIMEOUT="$OTTER_SELFTEST_DEDUP_TIMEOUT"; fi

if t5_run_selftest dedup "$TIMEOUT"; then
  t5_check_output "dedup" "$DIR/checks/dedup_check.py" "$T5_ST_OUT"
fi
echo "  输出摘要：$(tail -2 "$T5_ST_OUT" 2>/dev/null | tr '\n' ' ')"

t5_summary "dedup 自测"
exit $?