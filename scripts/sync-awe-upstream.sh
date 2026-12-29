#!/bin/sh
# 同步 huami1314/Awe 最新 main 到当前分支，合并后自动跑 6 项必补功能检查。
#
# 用法：
#   scripts/sync-awe-upstream.sh               # 拉取上游 main，merge，再自动检查
#   scripts/sync-awe-upstream.sh <分支>        # 指定上游分支
#   scripts/sync-awe-upstream.sh --no-merge    # 只拉取并显示上游新提交
#   scripts/sync-awe-upstream.sh --check-only  # 不联网，只跑 6 项检查
#
# 环境变量：
#   AWE_UPSTREAM_URL  上游仓库地址，默认 https://github.com/huami1314/Awe.git
#   PYTHON            Python 命令，默认自动找 python3 / python
set -e
cd "$(dirname "$0")/.."

UPSTREAM_URL="${AWE_UPSTREAM_URL:-https://github.com/huami1314/Awe.git}"
ARG="${1:-main}"
CHECK_ONLY=0
NO_MERGE=0
case "$ARG" in
  -h|--help)
    sed -n '2,14p' "$0"
    exit 0
    ;;
  --check-only)
    CHECK_ONLY=1
    UPSTREAM_BRANCH=main
    ;;
  --no-merge)
    NO_MERGE=1
    UPSTREAM_BRANCH=main
    ;;
  *)
    UPSTREAM_BRANCH="$ARG"
    ;;
esac

PY="${PYTHON:-}"
if [ -z "$PY" ]; then
  if command -v python3 >/dev/null 2>&1; then PY=python3; else PY=python; fi
fi

if [ "$CHECK_ONLY" = "1" ]; then
  exec "$PY" scripts/awe-sync-check.py
fi

current=$(git branch --show-current)
echo "当前分支：$current"
echo "上游：$UPSTREAM_URL（$UPSTREAM_BRANCH）"
git fetch "$UPSTREAM_URL" "$UPSTREAM_BRANCH"

new_commits=$(git log --oneline HEAD..FETCH_HEAD)
if [ -n "$new_commits" ]; then
  echo ""
  echo "上游新提交："
  echo "$new_commits" | sed 's/^/  /'
else
  echo "上游没有新提交。"
fi

if [ "$NO_MERGE" = "1" ]; then
  exit 0
fi

# 合并期间先跳过 post-merge 钩子，合并完统一跑一次检查
if ! AWE_SYNC_CHECK_SKIP=1 git merge --no-edit --allow-unrelated-histories FETCH_HEAD; then
  echo ""
  echo "⚠️ 合并有冲突：请优先保留 6 项定制功能（见 docs/AWE_SYNC_CHECKLIST.md），"
  echo "   解决后 git add -A && git commit，再运行：$PY scripts/awe-sync-check.py"
  exit 1
fi

echo ""
AWE_SYNC_CHECK_SKIP=1 "$PY" scripts/awe-sync-check.py
