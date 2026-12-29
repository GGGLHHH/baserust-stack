#!/usr/bin/env bash
# 脚本和配置的静态检查(CI 的 check job、本机 just check 都是它)。要 docker、openssl;本机没装 shellcheck 就用容器里的。
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
HOST_PWD="$(pwd -W 2>/dev/null || pwd)"   # 给 docker -v 用:Git Bash 下要 Windows 写法

step() { echo; echo "▶ $*"; }

step "shellcheck"
# -x:跟进 source 的文件
scripts=(scripts/*.sh scripts/prod/*.sh scripts/tests/*.sh baserust/scripts/*.sh baserust/scripts/initdb/*.sh baserust/scripts/tests/*.sh)
if command -v shellcheck >/dev/null; then
  shellcheck -x -S warning "${scripts[@]}"
else
  # MSYS_NO_PATHCONV:Git Bash 别把容器里的路径改写成 Windows 路径
  MSYS_NO_PATHCONV=1 docker run --rm -v "$HOST_PWD:/mnt" -w /mnt koalaman/shellcheck:stable -x -S warning "${scripts[@]}"
fi
echo "  ✓ ${#scripts[@]} 个脚本"

step "nginx 配置:deploy/nginx.conf = baserust/nginx.conf + 「location / → web」"
bash scripts/check-nginx-drift.sh

step "子模块指针 = baserust/Cargo.lock 锁的提交(打包用子模块源码构建)"
bash scripts/check-git-deps.sh

step "第三方镜像:开发、生产两份 compose 用同一个版本,都不是浮动 tag"
# 开发用的和上线的不是一个版本,本机测过的就不算数;浮动 tag 见 baserust/docker-compose.prod.yml 的文件头。
pinned() { sed -n 's/^ *image: *\([^ ]*\).*/\1/p' "$1" | grep -v '[$]{' | sort -u; }
dev="$(pinned baserust/docker-compose.yml)"
for ref in $(pinned baserust/docker-compose.prod.yml); do
  [[ "$ref" =~ :.*[0-9] ]] || { echo "❌ baserust/docker-compose.prod.yml 的 $ref 没有固定版本" >&2; exit 1; }
  grep -qxF "$ref" <<<"$dev" || { echo "❌ 生产用 $ref,baserust/docker-compose.yml 里不是这个版本" >&2; exit 1; }
  echo "  ✓ $ref"
done

step "开发 compose 能解析"
docker compose config -q

step "生产配置:init.sh 生成的 + 部署包的目录结构,compose 能解析、变量齐全(派生项目连同项目钩子)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
export ENV_PROD="$tmp/.env.prod" PROD_SECRETS="$tmp/secrets"
bash scripts/prod/init.sh --name citest --port 18080 >/dev/null
mkdir "$tmp/pkg"
cp baserust/docker-compose.prod.yml deploy/prod/compose.web.yml "$tmp/pkg/"
# 项目里要人手填的(CHANGE-ME)、部署时才知道的(服务器地址)填一个当地址、名字、密码都说得过去的值
sed -e 's/=CHANGE-ME$/=127.0.0.1/' -e 's/{{server_ip}}/127.0.0.1/g' "$ENV_PROD" >"$tmp/pkg/.env"
pkg="$(cd "$tmp/pkg" && { pwd -W 2>/dev/null || pwd; })"
files=(-f "$pkg/docker-compose.prod.yml" -f "$pkg/compose.web.yml")
# 项目钩子(见 scripts/prod/README.md「项目钩子」):有就一起解析,.env 里也已经有 project.env.template 的配置项
if [ -f deploy/prod/compose.project.yml ]; then
  cp deploy/prod/compose.project.yml "$tmp/pkg/"
  files+=(-f "$pkg/compose.project.yml")
  echo "  带上了 deploy/prod/compose.project.yml"
fi
docker compose -p citest --project-directory "$pkg" "${files[@]}" config -q

echo
echo "✅ 全部通过"
