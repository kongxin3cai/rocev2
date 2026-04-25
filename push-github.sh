#!/usr/bin/env bash
# One-shot: create GitHub repo (if missing) and push main.
# Usage:
#   export GH_TOKEN=ghp_xxxx   # PAT: "repo" scope, or fine-grained repo write
#   ./push-github.sh [owner] [repo]
# Defaults: owner from API, repo = rdma-rxe
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT"

if [[ -z "${GH_TOKEN:-}" ]]; then
	echo "缺少 GH_TOKEN。在终端执行（勿把 Token 提交进 git）：" >&2
	echo "  export GH_TOKEN=你的GitHub_Personal_Access_Token" >&2
	echo "  $0 [owner] [repo]" >&2
	exit 1
fi

OWNER="${1:-}"
REPO="${2:-rdma-rxe}"

hdr=(-H "Authorization: Bearer ${GH_TOKEN}" -H "Accept: application/vnd.github+json" -H "X-GitHub-Api-Version: 2022-11-28")

if [[ -z "$OWNER" ]]; then
	OWNER="$(curl -fsS "${hdr[@]}" https://api.github.com/user | python3 -c "import sys,json; print(json.load(sys.stdin)['login'])")"
fi

if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
	echo "当前目录不是 git 仓库" >&2
	exit 1
fi

if ! git show-ref --verify --quiet refs/heads/main; then
	echo "需要 main 分支" >&2
	exit 1
fi

code="$(curl -sS -o /dev/null -w "%{http_code}" "${hdr[@]}" "https://api.github.com/repos/${OWNER}/${REPO}")"
if [[ "$code" == "200" ]]; then
	echo "远程仓库已存在: https://github.com/${OWNER}/${REPO}"
elif [[ "$code" == "404" ]]; then
	echo "创建仓库 ${OWNER}/${REPO} ..."
	curl -fsS "${hdr[@]}" -X POST https://api.github.com/user/repos \
		-d "{\"name\":\"${REPO}\",\"private\":false,\"auto_init\":false}" >/dev/null
	echo "已创建: https://github.com/${OWNER}/${REPO}"
else
	echo "查询仓库失败 HTTP $code" >&2
	exit 1
fi

if git remote get-url origin >/dev/null 2>&1; then
	git remote set-url origin "https://github.com/${OWNER}/${REPO}.git"
else
	git remote add origin "https://github.com/${OWNER}/${REPO}.git"
fi

git push "https://${GH_TOKEN}@github.com/${OWNER}/${REPO}.git" main:main
git remote set-url origin "https://github.com/${OWNER}/${REPO}.git"

echo "完成: https://github.com/${OWNER}/${REPO}"
