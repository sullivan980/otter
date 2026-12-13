#!/bin/bash
# T9 · 更新检查：OTTER_SELFTEST=update（file:// fixture + 纯逻辑，不联网、不替换应用）
#
# 覆盖：
#   语义版本比较（补零相等 / 1.2.10 > 1.2.9 / v 前缀 / 旧版本）；
#   update.json 与 GitHub Releases API 两种形状解析；
#   缺 version / 非 JSON 必须报错；
#   远端判定 available / upToDate / failure；
#   下载只认 https；自动安装只认 GitHub 域名。
set -o pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
source "$DIR/lib.sh"

echo "== OTTER_SELFTEST=update（版本比较 / 更新源解析 / 远端判定 / 下载白名单） =="
t5_require_bin
if t5_run_selftest update 60; then
  t5_check_output "update" "$DIR/checks/update_check.py" "$T5_ST_OUT"
fi
echo "  输出摘要：$(tail -2 "$T5_ST_OUT" 2>/dev/null | tr '\n' ' ')"

t5_summary "update 自测"
exit $?
