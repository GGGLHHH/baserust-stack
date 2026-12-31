#!/usr/bin/env bash
# 项目钩子的测试(见 scripts/prod/README.md「项目钩子」):
#   - lib.sh:部署目录里有 compose.project.yml 时 COMPOSE / COMPOSE_HINT / 镜像清单带上它,没有时和原来一字不差;
#     换版本时它跟着那一版走(退回没有它的版本,部署目录里的就删掉);清理旧版本时项目镜像一起清
#   - build.sh:project-images 里的镜像和自家镜像一样构建、打 tag、导出,compose.project.yml 里的第三方镜像一起导出,
#     compose.project.yml 进部署包、tag 占位换成这一版的;没有钩子文件时部署包和原来一样;钩子写错时在构建之前停下
# 只写临时目录,不碰本机的 .env.prod / prod-secrets / prod/。镜像都带 brsph<进程号> 前缀,结束时(含失败)删掉;不起容器。
#   bash scripts/tests/project-hooks.test.sh        要 docker、openssl;Git Bash 也行
# 服务器上真起容器的部分(部署、回滚到没有它的版本)在 deploy-lifecycle.test.sh。
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
STACK="$PWD"
N="brsph$$"
WORK="$(mktemp -d)"
cleanup() {
  for img in $(docker image ls --format '{{.Repository}}:{{.Tag}}' --filter "reference=$N-*"); do docker image rm "$img" >/dev/null 2>&1 || true; done
  rm -rf "$WORK"
}
trap cleanup EXIT

fails=0
check() { if [ "$2" = "$3" ]; then echo "  ok   $1"; else echo "  FAIL $1:期望 [$2],实际 [$3]"; fails=$((fails + 1)); fi; }
exists() { if [ -e "$1" ]; then echo yes; else echo no; fi; }
has() { if grep -q -e "$1" "$2" 2>/dev/null; then echo yes; else echo no; fi; }
image_exists() { if docker image inspect "$1" >/dev/null 2>&1; then echo yes; else echo no; fi; }
words() { tr '\n' ' ' | sed 's/ $//'; }

export ENV_PROD="$WORK/.env.prod" PROD_SECRETS="$WORK/secrets" PROD_OUT="$WORK/out" PROJECT_HOOKS_DIR="$WORK/hooks"
H="$PROJECT_HOOKS_DIR"
mkdir -p "$H" "$WORK/ctx"
# 例子:转码服务(自己构建的镜像)+ 一个第三方镜像 + 媒体主密钥
echo 'MEDIA_KEY_SECRET={{random_hex:64}}' >"$H/project.env.template"
cat >"$H/compose.project.yml" <<EOF
services:
  transcoder:
    image: \${COMPOSE_PROJECT_NAME:-baserust}-transcoder:\${TRANSCODER_IMAGE_TAG:-latest}
    pull_policy: never
    environment:
      MEDIA_KEY_SECRET: \${MEDIA_KEY_SECRET:?}
  cache:
    image: "$N-cache:1.0"
EOF
printf 'transcoder %s %s   # 极小的测试镜像\n' "$WORK/ctx/Dockerfile.transcoder" "$WORK/ctx" >"$H/project-images"
echo hello >"$WORK/ctx/hello.txt"
printf 'FROM scratch\nCOPY hello.txt /\n' >"$WORK/ctx/Dockerfile.transcoder"
bash scripts/prod/init.sh --name "$N" >/dev/null
# 第三方镜像:本机已有的不会去拉,拿一个极小的镜像打上名字
docker build -q --platform linux/amd64 -t "$N-cache:1.0" -f "$WORK/ctx/Dockerfile.transcoder" "$WORK/ctx" >/dev/null

# 在目录 $1 里 source lib.sh、load_project,再 eval $2
lib() { (cd "$1" && . "$STACK/scripts/prod/lib.sh" && load_project && eval "$2"); }
# 一版配置的目录(结构同部署包,内容只要 compose 能解析)。$1=目录 $2=yes / no:带不带 compose.project.yml $3=项目镜像的 tag
mk_release() {
  mkdir -p "$1/keys" "$1/scripts/initdb"
  sed -E 's/\$\{(APP|MIGRATE|WEB)_IMAGE_TAG:-latest\}/t0/' baserust/docker-compose.prod.yml >"$1/docker-compose.prod.yml"
  sed -E 's/\$\{WEB_IMAGE_TAG:-latest\}/t0/' deploy/prod/compose.web.yml >"$1/compose.web.yml"
  cp "$ENV_PROD" "$1/.env"
  touch "$1/nginx.conf" "$1/seed.prod.toml" "$1/keys/prod-ed25519.pem" "$1/keys/prod-ed25519.pub.pem" "$1/scripts/initdb/00.sh"
  echo "package: $(basename "$1")" >"$1/VERSION"
  if [ "$2" = yes ]; then sed "s/\${TRANSCODER_IMAGE_TAG:-latest}/$3/" "$H/compose.project.yml" >"$1/compose.project.yml"; fi
}
BASE_HINT="docker compose -p $N -f docker-compose.prod.yml -f compose.web.yml"

echo "▶ lib.sh"
D="$WORK/deploy"; R="$D/releases"
mk_release "$R/plain" no
mk_release "$R/hooked" yes t1
check "没有 compose.project.yml:命令和原来一样" "$BASE_HINT" "$(lib "$R/plain" 'echo "$COMPOSE_HINT"')"
check "没有 compose.project.yml:没有项目服务" "" "$(lib "$R/plain" project_services)"
check "有:COMPOSE 带上它" "$BASE_HINT -f compose.project.yml" "$(lib "$R/hooked" 'echo "${COMPOSE[*]}"')"
check "有:打印给人的命令也带上" "$BASE_HINT -f compose.project.yml" "$(lib "$R/hooked" 'echo "$COMPOSE_HINT"')"
check "有:项目服务是它新加的那几个" "cache transcoder" "$(lib "$R/hooked" project_services | words)"
check "这一版的镜像清单带上项目镜像和第三方镜像" "$N-cache:1.0 $N-transcoder:t1" "$(lib "$R/plain" 'release_images "$R/hooked"' | grep "^$N-[ct]" | words)"
check "没有它的那一版:清单里没有" "" "$(lib "$R/hooked" 'release_images "$R/plain"' | { grep "^$N-[ct]" || true; } | words)"

# 换版本:copy_release 是部署、回滚、恢复共用的那一步
mkdir -p "$D"
(cd "$D" && . "$STACK/scripts/prod/lib.sh" && copy_release releases/hooked .)
check "装上有它的版本:部署目录里有" yes "$(exists "$D/compose.project.yml")"
(cd "$D" && . "$STACK/scripts/prod/lib.sh" && copy_release releases/plain .)
check "退回没有它的版本:部署目录里的删掉了" no "$(exists "$D/compose.project.yml")"
check "退回之后的命令不带它" "$BASE_HINT" "$(lib "$D" 'echo "$COMPOSE_HINT"')"

# 清理旧版本:项目镜像按名字一起清,留着的版本还在用的不动
id="$(docker image inspect -f '{{.Id}}' "$N-cache:1.0")"
docker tag "$id" "$N-transcoder:t1"
docker tag "$id" "$N-transcoder:t2"
mk_release "$R/newer" yes t2
touch -d '-2 hours' "$R/plain/.deployed"; touch -d '-1 hour' "$R/hooked/.deployed"
echo newer >"$R/.current"
(cd "$D" && . "$STACK/scripts/prod/lib.sh" && load_project && KEEP_RELEASES=2 && finish_release)
check "只留 2 版" "hooked newer" "$(find "$R" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort | words)"
check "留着的版本用到的项目镜像还在" "yes yes" "$(image_exists "$N-transcoder:t1") $(image_exists "$N-transcoder:t2")"
(cd "$D" && . "$STACK/scripts/prod/lib.sh" && load_project && KEEP_RELEASES=1 && finish_release)
check "清掉的版本用到的项目镜像一起删了" "no yes" "$(image_exists "$N-transcoder:t1") $(image_exists "$N-transcoder:t2")"
check "第三方镜像不删" yes "$(image_exists "$N-cache:1.0")"

echo "▶ lib.sh:服务器自己的地址"
fill() { # $1=ip 命令的输出 $2=.env 的内容。输出填好的 .env,失败输出原因
  printf '%s\n' "$2" >"$WORK/fill.env"
  (. "$STACK/scripts/prod/lib.sh"; eval "ip() { echo '$1'; }"; fill_server_ip "$WORK/fill.env" >/dev/null 2>"$WORK/fill.err") || { grep -o '认不出' "$WORK/fill.err"; return 0; }
  tr '\n' '|' <"$WORK/fill.env"
}
check "占位换成出网网卡的地址,注释不动" "# {{server_ip}} 说明|A=10.128.0.2|B=10.128.0.2:53|C=x|" \
  "$(fill '1.1.1.1 via 10.128.0.1 dev ens4 src 10.128.0.2 uid 0' '# {{server_ip}} 说明
A={{server_ip}}
B={{server_ip}}:53
C=x')"
check "没有占位就不查,查不到也不报错" "A=1.2.3.4|" "$(fill '' 'A=1.2.3.4')"
check "认不出地址时停下" 认不出 "$(fill '' 'A={{server_ip}}')"

# ── build.sh ───────────────────────────────────────────
# 底座的服务装作已经导出过(只构建项目镜像,不用等 Rust 编译):app / migrate / web 是假 tag,第三方是 compose 里的版本
mkdir -p "$PROD_OUT/images"
for svc in app migrate web; do echo "$N-$svc:${svc}0000000000 sha256:0" >"$PROD_OUT/images/$N-$svc.id"; done
for repo in postgres nginx pgsty/minio nats redis; do
  ref="$(sed -n "s#^ *image: *\($repo:[^ ]*\).*#\1#p" baserust/docker-compose.prod.yml | head -n 1)"
  echo "$ref sha256:0" >"$PROD_OUT/images/$(echo "$repo" | tr '/' '_').id"
done
# GitHub Actions 的机器在海外,国内镜像站拉不动:在那里走官方源;本机照默认(国内源)。
build() { BUILD_MIRROR="${BUILD_MIRROR:-${GITHUB_ACTIONS:+official}}" bash scripts/prod/build.sh "$@" >"$WORK/out.txt" 2>&1; }
build_ok() { build "$@" || { echo "  FAIL build.sh $*:"; sed 's/^/    | /' "$WORK/out.txt"; exit 1; }; }
unpack() { # 把 $PROD_OUT 里的 .run 解到 $WORK/pkg,输出包目录
  local run
  run="$(ls "$PROD_OUT"/*.run)"
  rm -rf "$WORK/pkg"; mkdir -p "$WORK/pkg"
  tail -n +"$(awk '/^__PAYLOAD__$/ { print NR + 1; exit }' "$run")" "$run" | tar -x -C "$WORK/pkg"
  echo "$WORK/pkg/$(ls "$WORK/pkg")"
}

echo "▶ build.sh:有项目钩子"
printf 'postgres logs\n' >"$H/project-data"
check "project-data 不能用底座自己的目录名" "1 yes" "$(build transcoder && echo 0 || echo 1) $(grep -q 'postgres 是底座自己的' "$WORK/out.txt" && echo yes || echo no)"
printf '# 说明\nmedia cache\n' >"$H/project-data"
build_ok transcoder "$N-cache"
tag="$(cut -d' ' -f1 "$PROD_OUT/images/$N-transcoder.id")"; tag="${tag##*:}"
check "项目镜像的 tag 是镜像 ID 的前 12 位" yes "$([[ "$tag" =~ ^[0-9a-f]{12}$ ]] && echo yes || echo no)"
check "项目镜像打了这个 tag" yes "$(image_exists "$N-transcoder:$tag")"
check "项目镜像、第三方镜像都导出了" "yes yes" "$(exists "$PROD_OUT/images/$N-transcoder.tar.gz") $(exists "$PROD_OUT/images/$N-cache.tar.gz")"
check "要上传的 update/ 里也有" "yes yes" "$(exists "$PROD_OUT/update/images/$N-transcoder.tar.gz") $(exists "$PROD_OUT/update/images/$N-cache.tar.gz")"
check "导出的是那个 tag" yes "$(grep -q "$N-transcoder:$tag" <<<"$(gzip -dc "$PROD_OUT/images/$N-transcoder.tar.gz" | tar -xO manifest.json)" && echo yes || echo no)"
P="$(unpack)"
check "compose.project.yml 进了部署包" yes "$(exists "$P/compose.project.yml")"
check "project-data 进了部署包" same "$(cmp -s "$H/project-data" "$P/project-data" && echo same)"
check "包里的项目镜像写成这一版的 tag" "yes no" "$(has "transcoder:$tag\$" "$P/compose.project.yml") $(has 'TRANSCODER_IMAGE_TAG' "$P/compose.project.yml")"
check "底座镜像沿用上次导出的 tag" yes "$(has '-app:app0000000000$' "$P/docker-compose.prod.yml")"
check "VERSION 里有项目镜像" "yes yes" "$(has "^image transcoder: $N-transcoder:$tag " "$P/VERSION") $(has "^image $N-cache: $N-cache:1.0 " "$P/VERSION")"
check "包里的 compose 能解析,用的是这一版的镜像" "$N-cache:1.0 $N-transcoder:$tag" "$(lib "$P" 'release_images .' | grep "^$N-[ct]" | words)"
first_id="$(cat "$PROD_OUT/images/$N-transcoder.id")"
echo changed >"$WORK/ctx/hello.txt"
build_ok transcoder "$N-cache"
check "改了项目镜像的内容:换了新 tag,本机的旧 tag 删掉" "yes no" "$([ "$first_id" != "$(cat "$PROD_OUT/images/$N-transcoder.id")" ] && echo yes || echo no) $(image_exists "$N-transcoder:$tag")"

echo "▶ build.sh:没有项目钩子时和原来一样"
mkdir -p "$WORK/no-hooks"
PROJECT_HOOKS_DIR="$WORK/no-hooks" build_ok nats
P="$(unpack)"
check "包里没有 compose.project.yml" no "$(exists "$P/compose.project.yml")"
check "docker-compose.prod.yml = 原文件只换了 tag 占位" same "$(sed -e 's/\${APP_IMAGE_TAG:-latest}/app0000000000/' -e 's/\${MIGRATE_IMAGE_TAG:-latest}/migrate0000000000/' baserust/docker-compose.prod.yml | cmp -s - "$P/docker-compose.prod.yml" && echo same || echo differs)"
check "compose.web.yml = 原文件只换了 tag 占位" same "$(sed 's/\${WEB_IMAGE_TAG:-latest}/web0000000000/' deploy/prod/compose.web.yml | cmp -s - "$P/compose.web.yml" && echo same || echo differs)"
check "VERSION 里只有底座的 8 个镜像" "app migrate web postgres nginx minio nats redis" "$(sed -n 's/^image \([^:]*\):.*/\1/p' "$P/VERSION" | words)"
check "部署包的文件清单不变" "VERSION backup.sh compose.web.yml deploy.sh docker-compose.prod.yml host-report.sh keys lib.sh nginx.conf restore.sh rollback.sh scripts seed.prod.toml" \
  "$(ls "$P" | LC_ALL=C sort | words)"

echo "▶ build.sh:钩子写错,在构建之前停下"
bad_hooks() { # $1=说明 $2=期望报错里有的字 $3=怎么改坏(在 $B 里执行的命令)
  local rc=0
  B="$WORK/bad"; rm -rf "$B"; cp -R "$H" "$B"
  eval "$3"
  PROJECT_HOOKS_DIR="$B" build transcoder || rc=$?
  check "$1" "1 yes" "$rc $(has "$2" "$WORK/out.txt")"
}
bad_hooks "project-images 少一列" '要写成「服务名 Dockerfile 构建上下文' 'echo "worker $WORK/ctx/Dockerfile.transcoder" >>"$B/project-images"'
bad_hooks "项目镜像和底座的服务重名" '已经有了' 'echo "app $WORK/ctx/Dockerfile.transcoder $WORK/ctx" >>"$B/project-images"'
bad_hooks "compose.project.yml 里没用上项目镜像的 tag 占位" 'TRANSCODER_IMAGE_TAG:-latest' 'sed -i "s/\\\${TRANSCODER_IMAGE_TAG:-latest}/latest/" "$B/compose.project.yml"'
bad_hooks "有 project-images 却没有 compose.project.yml" '却没有' 'rm "$B/compose.project.yml"'
bad_hooks "第三方镜像没写固定版本" '固定版本' 'printf "  redis:\n    image: redis:latest\n" >>"$B/compose.project.yml"'
bad_hooks ".env.prod 缺项目的配置项" 'add-missing' 'echo "TRANSCODER_TOKEN={{random:16}}" >>"$B/project.env.template"'

echo
if [ "$fails" -gt 0 ]; then echo "❌ $fails 项不通过"; exit 1; fi
echo "✅ 全部通过"
