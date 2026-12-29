#!/bin/sh
# 把 scripts/git-hooks/ 里的检查钩子安装到当前仓库的 hooks 目录。
# 安装后：merge / rebase / 切回 awe-based 分支会自动跑 6 项必补功能检查。
set -e
cd "$(dirname "$0")/.."

hooks_dir=$(git config --get core.hooksPath 2>/dev/null || true)
if [ -n "$hooks_dir" ]; then
  case "$hooks_dir" in
    /*|[A-Za-z]:[/\\]*) ;;
    *) hooks_dir="$(pwd)/$hooks_dir" ;;
  esac
else
  hooks_dir="$(git rev-parse --git-dir)/hooks"
  case "$hooks_dir" in
    /*|[A-Za-z]:[/\\]*) ;;
    *) hooks_dir="$(pwd)/$hooks_dir" ;;
  esac
fi

mkdir -p "$hooks_dir"
for h in post-merge post-rewrite post-checkout; do
  cp "scripts/git-hooks/$h" "$hooks_dir/$h"
  chmod +x "$hooks_dir/$h"
done
echo "已安装 Awe 同步检查钩子：$hooks_dir（post-merge / post-rewrite / post-checkout）"
