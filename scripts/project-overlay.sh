#!/usr/bin/env bash
# 派生项目和底座在几个底座文件上的固定差异(开发端口、compose 项目名、不收依赖升级 PR),集中写在这里。
# new-project.sh(生成项目时)和 sync-base.sh(合并底座时)都 source 它。
#
# 差异写成「底座的文件 → 项目的文件」的过滤器,而不是只在生成时改一次:同步时先把底座的旧版、新版都过一遍同样的过滤器,
# 再和项目的文件三方合并,这些差异在两边就是一样的,不会成为冲突 —— 底座改了端口旁边的行也能自动合上。
# 项目自己对这几个文件的改动照常保留;真改到同一处才会冲突。
#
# 直接执行 = 给已有的项目(在有这个脚本之前生成的,还在用底座的端口)分配一套自己的端口:
#   ./scripts/project-overlay.sh [--port-base <起始端口>]     改完看一眼 git diff,在后端、前端、总仓库各自提交

# 端口表:变量名、底座的默认值、在项目那一段端口里的序号。
PORT_TABLE="
NGINX_PORT 80 0
APP_PORT 6453 1
IDM_PORT 6454 2
PG_PORT 5821 3
MINIO_PORT 9862 4
MINIO_CONSOLE_PORT 9863 5
NATS_PORT 2224 6
DBHUB_PORT 3777 7
BACKEND_DEV_PORT 8137 8
FRONTEND_DEV_PORT 7621 9
E2E_BACKEND_PORT 18237 10
E2E_FRONTEND_PORT 17721 11
REDIS_PORT 2225 12
"

# 有差异的文件。$1=stack / backend / frontend
overlay_files() {
  case "$1" in
    stack) echo compose.yaml .github/dependabot.yml ;;
    # justfile、vite.config.ts 里的是没有 .env 时的兜底值:不一起换,没建 .env 的人会连到底座(或别的项目)的服务上
    backend) echo .env.example justfile .github/dependabot.yml ;;
    frontend) echo .env.example vite.config.ts .github/dependabot.yml ;;
  esac
}

# 标准输入 = 底座的文件,标准输出 = 项目的文件。$1=路径 $2=项目名 $3=项目的 .env.project
overlay_filter() {
  local key base _ port args=()
  case "$1" in
    compose.yaml) sed "s/^name: baserust-stack\$/name: $2-stack/" ;;
    .github/dependabot.yml)
      # 依赖升级在底座做,随 sync-base.sh 过来:项目自己合一份,Cargo.lock / pnpm-lock.yaml 就和底座分叉,下次同步必冲突。
      # 限 0 只停版本升级的 PR,安全漏洞的 PR 不受影响。
      echo "# 项目不单独收依赖升级的 PR(open-pull-requests-limit: 0):升级在底座做,用 scripts/sync-base.sh 合并过来。"
      awk '/^ +open-pull-requests-limit:/ { next } { print } /^  - package-ecosystem:/ { print "    open-pull-requests-limit: 0" }'
      ;;
    *)
      while read -r key base _; do
        [ -n "$key" ] || continue
        port="$(sed -n "s/^$key=//p" "$3" | tail -n 1)"
        [ -n "$port" ] || continue
        if [ "$key" = NGINX_PORT ]; then args+=(-e "s/^NGINX_PORT=80\$/NGINX_PORT=$port/"); continue; fi
        # 只换整个数字;同一行挨着出现两次的也要换到,所以写两遍
        args+=(-e "s/(^|[^0-9])$base([^0-9]|\$)/\\1$port\\2/g" -e "s/(^|[^0-9])$base([^0-9]|\$)/\\1$port\\2/g")
      done <<<"$PORT_TABLE"
      if [ "${#args[@]}" -gt 0 ]; then sed -E "${args[@]}"; else cat; fi
      ;;
  esac
}

# 对工作区里的文件做一遍(文件现在是底座的内容)。$1=仓库目录 $2=stack / backend / frontend $3=项目名 $4=.env.project
overlay_apply() {
  local f tmp
  tmp="$(mktemp)"
  for f in $(overlay_files "$2"); do
    [ -f "$1/$f" ] || continue
    overlay_filter "$f" "$3" "$4" <"$1/$f" >"$tmp"
    cat "$tmp" >"$1/$f"   # 不用 mv:保留原文件的权限
  done
  rm -f "$tmp"
}

# 合并底座时,把有差异的文件重新三方合并一遍(git merge --no-commit 之后、提交之前调)。
# $1=仓库目录 $2=stack / backend / frontend $3=项目名 $4=.env.project $5=底座的提交
overlay_merge() {
  local f base side tmp rev
  base="$(git -C "$1" merge-base HEAD "$5")"
  tmp="$(mktemp -d)"
  for f in $(overlay_files "$2"); do
    # 三边都有这个文件、底座又改过它,才要管
    for rev in "$base" "$5" HEAD; do git -C "$1" cat-file -e "$rev:$f" 2>/dev/null || continue 2; done
    [ "$(git -C "$1" rev-parse "$base:$f")" != "$(git -C "$1" rev-parse "$5:$f")" ] || continue
    for side in "$base" "$5"; do git -C "$1" show "$side:$f" | overlay_filter "$f" "$3" "$4" >"$tmp/$side"; done
    git -C "$1" show "HEAD:$f" >"$tmp/ours"
    if git merge-file -q "$tmp/ours" "$tmp/$base" "$tmp/$5"; then
      cat "$tmp/ours" >"$1/$f"
      git -C "$1" add "$f"
    fi   # 合不上 = 项目自己也改了同一处:留着 git 的冲突标记,由人解决
  done
  rm -rf "$tmp"
}

# 给项目选一段端口的起点(20 个一段)。$1=项目名 $2=放各个项目的目录
# 按项目名算,同一个名字每次都一样;和这个目录里别的项目撞了就往后挪一段。范围在 20000–31999:避开常用端口,
# 也避开系统自动分配给客户端连接的端口(Linux 从 32768 起,Windows 从 49152 起)。
overlay_pick_port_base() {
  local start used
  used="$(cat "$2"/*/.env.project 2>/dev/null | sed -n 's/^PORT_BASE=//p' || true)"
  start=$((20000 + $(printf '%s' "$1" | cksum | cut -d' ' -f1) % 600 * 20))
  while grep -qx "$start" <<<"$used"; do
    start=$((start + 20)); [ "$start" -lt 32000 ] || start=20000
  done
  echo "$start"
}

# 把一段端口写进 .env.project。$1=.env.project 所在目录 $2=起点
overlay_assign_ports() {
  local start="$2" key offset
  {
    echo
    echo "# 本项目的开发端口($start 起的一段,scripts/project-overlay.sh 分配)。NGINX_PORT 是 docker compose 整栈的入口;"
    echo "# BACKEND_DEV_PORT / FRONTEND_DEV_PORT 是本机跑后端 / 前端的端口,后端、前端仓库的 .env.example 和兜底值已经按它改好。"
    echo "PORT_BASE=$start"
    while read -r key _ offset; do [ -z "$key" ] || echo "$key=$((start + offset))"; done <<<"$PORT_TABLE"
  } >>"$1/.env.project"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  set -euo pipefail
  cd "$(dirname "${BASH_SOURCE[0]}")/.."
  START=
  case "${1:-}" in
    "") ;;
    --port-base) START="${2:?--port-base 后面要跟端口}" ;;
    *) awk 'NR > 1 && !/^#/ { exit } NR > 1 { sub(/^# ?/, ""); print }' "$0"; exit 0 ;;
  esac
  [ -f project.env ] || { echo "❌ 没有 project.env:这里是底座本身。底座用默认端口" >&2; exit 1; }
  if grep -q '^PORT_BASE=' .env.project; then echo "❌ 已经分配过端口,见 .env.project" >&2; exit 1; fi
  # shellcheck disable=SC1091
  . ./project.env
  overlay_assign_ports "$PWD" "${START:-$(overlay_pick_port_base "$PROJECT_NAME" ..)}"
  # 只换端口:项目名生成时已经改过,dependabot 由项目自己决定
  overlay_files() { case "$1" in backend) echo .env.example justfile ;; frontend) echo .env.example vite.config.ts ;; esac; }
  overlay_apply baserust backend "$PROJECT_NAME" .env.project
  overlay_apply basereact frontend "$PROJECT_NAME" .env.project
  echo "✅ 分配了 $(sed -n 's/^PORT_BASE=//p' .env.project) 起的一段端口(.env.project),改了后端和前端的默认值"
  echo "  baserust/.env、basereact/.env 是你自己的文件,没动:照新的 .env.example 改里面的端口,再重起容器(just infra)"
fi
