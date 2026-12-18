#!/usr/bin/env bash
# 整栈端到端冒烟:用 compose.yaml 构建并起全部服务,对着 nginx 网关跑 e2e/ 的同一组用例,跑完连容器带数据一起清掉。
#   just e2e-stack [playwright 参数]       要 docker、pnpm,Playwright 的浏览器装过(见 README「端到端冒烟测试」)
#   KEEP_STACK=1                          跑完不清,留着看(收掉:docker compose -p <打印的项目名> down -v)
#   E2E_STACK_UP=--no-build               用本机已有的镜像,不重新构建(缺省 --build)
#
# 平时的 just e2e 走「前端 dev server → 内存模式的后端」,不经过 Dockerfile、迁移镜像、SSR 的生产构建,也不经过 nginx 的
# app / idm 分流 —— 那些只有这里和上线时才会真的执行。
# 单独的 compose 项目名和端口:不碰正在用的开发容器和数据卷。端口起点可用 E2E_STACK_PORT 改。
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

PROJECT="$(sed -n 's/^name: //p' compose.yaml)-e2e"
start="${E2E_STACK_PORT:-18700}"
export NGINX_PORT="$start" APP_PORT=$((start + 1)) IDM_PORT=$((start + 2)) PG_PORT=$((start + 3)) MINIO_PORT=$((start + 4)) \
  MINIO_CONSOLE_PORT=$((start + 5)) NATS_PORT=$((start + 6)) DBHUB_PORT=$((start + 7)) \
  REDIS_PORT=$((start + 8))
COMPOSE=(docker compose -p "$PROJECT")
# 不起 dbhub:给 AI 工具连库用的,和业务无关
SERVICES=(nginx web app idm)

[ -z "$("${COMPOSE[@]}" ps -q)" ] || { echo "❌ 上次留下的 $PROJECT 还在跑:看完先 docker compose -p $PROJECT down -v" >&2; exit 1; }
finish() {
  local rc=$?
  if [ "$rc" -ne 0 ]; then "${COMPOSE[@]}" ps -a; "${COMPOSE[@]}" logs --tail=100 migrate app idm web nginx; fi
  if [ -n "${KEEP_STACK:-}" ]; then
    echo "容器留着:http://localhost:$NGINX_PORT;收掉:docker compose -p $PROJECT down -v"
  else
    "${COMPOSE[@]}" down -v --remove-orphans
  fi
  exit "$rc"
}
trap finish EXIT

"${COMPOSE[@]}" up -d "${E2E_STACK_UP:---build}" --wait --wait-timeout 300 "${SERVICES[@]}"
cd e2e
pnpm install --frozen-lockfile
E2E_BASE_URL="http://localhost:$NGINX_PORT" pnpm exec playwright test "$@"
