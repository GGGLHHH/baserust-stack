#!/usr/bin/env bash
# 跑 scripts/tests/ 下的全部脚本测试,外加 baserust 的建库、迁移脚本测试。CI 和本机 just test-scripts 都用它。
#   bash scripts/tests/run-all.sh          要 docker、just;Git Bash 也行
# 自己起一个 postgres 容器,结束时(含失败)按 ID 删掉,不碰别的容器。
# deploy-lifecycle.test.sh 要 root 和 Linux 的文件系统:Linux 上不是 root 就用 sudo;Windows / macOS 上跳过并说明。
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
HOST_PWD="$(pwd -W 2>/dev/null || pwd)"

image="$(sed -n 's/^ *image: *\(postgres:[^ ]*\).*/\1/p' baserust/docker-compose.prod.yml | head -n 1)"
pg="$(docker run -d --name "brs-script-test-pg-$$" -e POSTGRES_USER=baserust -e POSTGRES_PASSWORD=baserust -e POSTGRES_DB=baserust "$image")"
trap 'docker rm -f -v "$pg" >/dev/null' EXIT
# 连 TCP 探活:镜像首次初始化时先起一个只听 unix socket 的临时实例,socket 通了不等于真的好了
for _ in $(seq 1 60); do docker exec "$pg" pg_isready -q -h 127.0.0.1 -U baserust && break; sleep 0.5; done

# 这两个要 psql 和 root,在 postgres 镜像里跑,和 pg 容器共用网络
in_pg_image() {
  # MSYS_NO_PATHCONV:Git Bash 别把容器里的路径改写成 Windows 路径
  MSYS_NO_PATHCONV=1 docker run --rm --network "container:$pg" -v "$HOST_PWD:/w" -w /w \
    -e PGHOST=127.0.0.1 -e PGUSER=baserust -e PGPASSWORD=baserust "$image" bash "$1"
}

echo "═══ baserust/scripts/tests/tenancy-roles.test.sh"
in_pg_image baserust/scripts/tests/tenancy-roles.test.sh
echo "═══ baserust/scripts/tests/migrate-memory.test.sh"
bash baserust/scripts/tests/migrate-memory.test.sh
echo "═══ deploy-rebuild-search.test.sh"
in_pg_image scripts/tests/deploy-rebuild-search.test.sh
echo "═══ host-report.test.sh"
in_pg_image scripts/tests/host-report.test.sh
echo "═══ db-ensure-roles.test.sh"
TEST_PG_CONTAINER="$pg" bash scripts/tests/db-ensure-roles.test.sh
echo "═══ init.test.sh"
bash scripts/tests/init.test.sh
echo "═══ project-hooks.test.sh"
bash scripts/tests/project-hooks.test.sh
echo "═══ nginx-gateway.test.sh"
bash scripts/tests/nginx-gateway.test.sh
echo "═══ new-project.test.sh"
if [ -f project.env ]; then
  echo "跳过:测的是用底座起新项目、再同步底座,只在底座里跑(这里有 project.env,是派生项目)"
else
  bash scripts/tests/new-project.test.sh
fi

echo "═══ deploy-lifecycle.test.sh"
if [ "$(uname -s)" != Linux ]; then
  echo "跳过:要在 Linux 上以 root 跑(CI 会跑)。Windows / macOS 上的跑法见 scripts/prod/README.md「测试」"
elif [ "$(id -u)" -eq 0 ]; then
  bash scripts/tests/deploy-lifecycle.test.sh
else
  sudo bash scripts/tests/deploy-lifecycle.test.sh
fi
