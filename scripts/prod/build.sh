#!/usr/bin/env bash
# 本机打离线部署包:构建自家镜像(linux/amd64),和第三方镜像一起导出;部署包和镜像分开放在 prod/ 下。
#
#   ./scripts/prod/build.sh              构建全部,只导出和上次导出相比有变化的镜像
#   ./scripts/prod/build.sh app web      只构建并导出指定的服务(服务名见下面的 SERVICES,加上项目钩子里的)
#   ./scripts/prod/build.sh --all        构建并导出全部(新服务器首次部署用)
#   BUILD_MIRROR=official ./scripts/prod/build.sh   不走国内源(默认走:Docker Hub / gcr.io / Debian / crates.io / npm)
#
# 产物(都在 prod/,已在 .gitignore):
#   <项目名>-deploy_<时间>.run   部署包:生产配置 + 密钥 + deploy.sh,不含镜像。每次都重新生成
#   images/<镜像>.tar.gz         每个镜像一个文件,文件名固定,新导出的覆盖旧的
#   images/<镜像>.id             上次导出的镜像名(带 tag)和镜像 ID,用来判断下次有没有变化
#   sourcemaps/<前端版本>/        浏览器端的 sourcemap,还原线上前端错误的调用栈用;只留在本机,不进部署包
#   update/                      这次要传到服务器的全部东西:这次的 .run + 这次新导出的镜像(硬链接,不多占磁盘)
#   migrate-export.sh / migrate-import.sh   换服务器时的数据迁移脚本
# 升级时把 update/ 整个传到服务器的一个空目录,进去执行 bash <项目名>-deploy_<时间>.run。
# 自家镜像的 tag 是镜像 ID 的前 12 位,打包时写进包里的 compose:服务器上每一版各有各的镜像,能退回上一版,缺了会当场报错。
# 第三方镜像(postgres / nginx / minio / nats / redis)也一起导出:服务器不用连 Docker Hub。版本取自 docker-compose.prod.yml。
# 包里的 .env 来自本机 .env.prod(含全部生产密钥),只在本机和服务器之间传,别外传。
# 项目钩子(派生项目自己的服务、镜像,底座里没有;见 scripts/prod/README.md「项目钩子」),在 deploy/prod/ 下:
#   compose.project.yml   进部署包,叠在两份 compose 之上;里面自家镜像的 tag 占位照样换成这一版的,第三方镜像一起导出
#   project-images        项目自己构建的镜像,每行「服务名 Dockerfile 构建上下文 [target]」,和自家镜像一样构建、打 tag、导出
#   project-data          项目服务存在 data/ 下的目录,每行「目录 不用备份的路径...」,进部署包,备份、恢复、换服务器都带上
#   PROJECT_HOOKS_DIR=<目录>   换个地方找这几个文件(测试用)
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

die() { echo "❌ $*" >&2; exit 1; }

# 每个服务一列:KINDS 是来源(build = 自家构建,pull = 第三方镜像);build 的再看构建上下文、Dockerfile、
# Dockerfile 的 target(空 = 最后一个阶段)。REFS 是第三方镜像的名字(从 compose 里取)。
# 自家镜像名读到项目名后才定(IMAGES):<项目名>-<服务名>,和 compose 里的 image: 一致。
COMPOSE_PROD=baserust/docker-compose.prod.yml
COMPOSE_WEB=deploy/prod/compose.web.yml
SERVICES=(app migrate web postgres nginx minio nats redis)
KINDS=(build build build pull pull pull pull pull)
CONTEXTS=(baserust baserust basereact "" "" "" "" "")
DOCKERFILES=(baserust/Dockerfile baserust/Dockerfile basereact/Dockerfile "" "" "" "" "")
BUILD_TARGETS=(runtime migrate runner "" "" "" "" "")
REFS=()
for svc in "${SERVICES[@]}"; do
  case "$svc" in app|migrate|web) REFS+=(""); continue ;; minio) repo=pgsty/minio ;; *) repo="$svc" ;; esac
  ref="$(sed -n "s#^ *image: *\($repo:[^ ]*\).*#\1#p" "$COMPOSE_PROD" | sort -u)"
  [ "$(wc -w <<<"$ref")" -eq 1 ] || die "$COMPOSE_PROD 里 $repo 的镜像应当正好是一个固定版本,现在是:${ref:-没有}"
  REFS+=("$ref")
done

# 自家镜像在 compose 里的 tag 占位:${<服务名大写,横线换下划线>_IMAGE_TAG:-latest},打包时换成这一版的 tag。
tag_var() { echo "$(tr 'a-z-' 'A-Z_' <<<"$1")_IMAGE_TAG"; }

# ── 项目钩子 ───────────────────────────────────────────
HOOKS="${PROJECT_HOOKS_DIR:-deploy/prod}"
COMPOSE_PROJECT="$HOOKS/compose.project.yml"
PROJECT_IMAGES="$HOOKS/project-images"
if [ -f "$HOOKS/project-data" ]; then
  while read -r dir _; do
    [[ "$dir" =~ ^[a-z][a-z0-9-]*$ ]] || die "$HOOKS/project-data:目录名只能用小写字母、数字和横线,且以字母开头:$dir"
    case "$dir" in postgres|minio|nats|redis|db) die "$HOOKS/project-data:$dir 是底座自己的,换个名字" ;; esac
  done < <(sed -e 's/#.*//' -e 's/\r$//' "$HOOKS/project-data" | awk 'NF')
fi
if [ -f "$PROJECT_IMAGES" ]; then
  [ -f "$COMPOSE_PROJECT" ] || die "有 $PROJECT_IMAGES,却没有 $COMPOSE_PROJECT:项目镜像要在那里面用上"
  n=0
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    line="${line%$'\r'}"; line="${line%%#*}"
    read -r svc df ctx target extra <<<"$line" || true
    [ -n "${svc:-}" ] || continue
    [ -n "${ctx:-}" ] && [ -z "${extra:-}" ] || die "$PROJECT_IMAGES 第 $n 行要写成「服务名 Dockerfile 构建上下文 [target]」:$line"
    [[ "$svc" =~ ^[a-z][a-z0-9-]*$ ]] || die "$PROJECT_IMAGES 第 $n 行:服务名只能用小写字母、数字和横线,且以字母开头:$svc"
    case " ${SERVICES[*]} " in *" $svc "*) die "$PROJECT_IMAGES 第 $n 行:服务 $svc 已经有了(和底座的重名,或者写了两遍)" ;; esac
    [ -f "$df" ] || die "$PROJECT_IMAGES 第 $n 行:没有 Dockerfile $df(路径从总仓库根目录算)"
    [ -d "$ctx" ] || die "$PROJECT_IMAGES 第 $n 行:没有构建上下文目录 $ctx(路径从总仓库根目录算)"
    grep -qF "\${$(tag_var "$svc"):-latest}" "$COMPOSE_PROJECT" \
      || die "$COMPOSE_PROJECT 里没用到 $svc 的镜像:要写成 image: \${COMPOSE_PROJECT_NAME:-baserust}-$svc:\${$(tag_var "$svc"):-latest}"
    SERVICES+=("$svc"); KINDS+=(build); CONTEXTS+=("$ctx"); DOCKERFILES+=("$df"); BUILD_TARGETS+=("${target:-}"); REFS+=("")
  done <"$PROJECT_IMAGES"
fi
# compose.project.yml 里写死的镜像(不带 ${…} 的 image:)是第三方镜像,和底座的第三方镜像一样一起导出。
# 服务名(build.sh <服务名> 用)取镜像名的最后一段:redis:7.4.1-alpine → redis。和底座用同一个镜像的不再算一遍。
if [ -f "$COMPOSE_PROJECT" ]; then
  for ref in $(sed -n "s/^ *image: *[\"']\{0,1\}\([^ \"']*\).*/\1/p" "$COMPOSE_PROJECT" | tr -d '\r' | { grep -v '[$]{' || true; } | sort -u); do
    [[ "$ref" =~ :.*[0-9] ]] || die "$COMPOSE_PROJECT 里的 $ref 要写成固定版本(如 redis:7.4.1-alpine),不能不写或写 latest"
    case " ${REFS[*]} " in *" $ref "*) continue ;; esac
    svc="${ref%:*}"; svc="${svc##*/}"
    case " ${SERVICES[*]} " in *" $svc "*) die "$COMPOSE_PROJECT 的第三方镜像 $ref 和已有的服务 $svc 重名(同一个镜像换了版本?和底座用同一个版本)" ;; esac
    SERVICES+=("$svc"); KINDS+=(pull); CONTEXTS+=(""); DOCKERFILES+=(""); BUILD_TARGETS+=(""); REFS+=("$ref")
  done
fi

index_of() {
  local i
  for i in "${!SERVICES[@]}"; do
    [ "${SERVICES[$i]}" = "$1" ] && { echo "$i"; return; }
  done
  die "没有服务 $1(可选:${SERVICES[*]})"
}

# ── 参数 ───────────────────────────────────────────────
MODE=changed   # changed:导出有变化的 / all:全部导出 / pick:导出指定的
PICKED=()
for arg in "$@"; do
  case "$arg" in
    --all) MODE=all ;;
    -h|--help) awk 'NR > 1 && !/^#/ { exit } NR > 1 { sub(/^# ?/, ""); print }' "$0"; exit 0 ;;
    -*) die "不认识的参数 $arg(用 --help 看用法)" ;;
    *) index_of "$arg" >/dev/null; PICKED+=("$arg") ;;
  esac
done
if [ "${#PICKED[@]}" -gt 0 ]; then
  [ "$MODE" = all ] && die "--all 和指定服务不能一起用"
  MODE=pick
  TARGETS=("${PICKED[@]}")
else
  TARGETS=("${SERVICES[@]}")
fi

ENV_PROD="${ENV_PROD:-.env.prod}"
SECRETS="${PROD_SECRETS:-prod-secrets}"
OUT_DIR="${PROD_OUT:-prod}"
[ -f "$ENV_PROD" ] || die "缺 $ENV_PROD:先执行 ./scripts/prod/init.sh 生成生产配置"
grep -Eq '^[A-Za-z_][A-Za-z0-9_]*=.*CHANGE-ME' "$ENV_PROD" && die "$ENV_PROD 里还有 CHANGE-ME 没改"
for f in "$SECRETS/keys/prod-ed25519.pem" "$SECRETS/keys/prod-ed25519.pub.pem" "$SECRETS/seed.prod.toml"; do
  [ -f "$f" ] || die "缺 $f:先执行 ./scripts/prod/init.sh"
done
NAME="$(sed -n 's/^COMPOSE_PROJECT_NAME=//p' "$ENV_PROD" | tail -n 1 | tr -d '\r' | sed -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/")"
[ -n "$NAME" ] || die "$ENV_PROD 里没有 COMPOSE_PROJECT_NAME"
# 底座后来加的、没有它 compose 起不来的配置项:老的 .env.prod 里没有,在这里就停下
grep -q '^REDIS_PASSWORD=.' "$ENV_PROD" || die "$ENV_PROD 缺 REDIS_PASSWORD:先 ./scripts/prod/init.sh --add-missing(只补缺的,已有的不动)"
# 项目钩子的配置项(project.env.template)要先补进 .env.prod:漏了 compose 起不来,在这里就停下
if [ -f "$HOOKS/project.env.template" ]; then
  for key in $(sed -n 's/^\([A-Za-z_][A-Za-z0-9_]*\)=.*/\1/p' "$HOOKS/project.env.template"); do
    grep -q "^$key=" "$ENV_PROD" || die "$ENV_PROD 缺 $key(项目的 $HOOKS/project.env.template 里有):先 ./scripts/prod/init.sh --add-missing"
  done
fi
# 自家镜像带项目名:同一台服务器上的多个项目各载各的,不会互相覆盖同名镜像。
# :latest 只是本机构建时的名字,导出前换成按镜像 ID 起的 tag。
IMAGES=()
for i in "${!SERVICES[@]}"; do
  if [ "${KINDS[$i]}" = build ]; then IMAGES+=("$NAME-${SERVICES[$i]}:latest"); else IMAGES+=("${REFS[$i]}"); fi
done

IMG_DIR="$OUT_DIR/images"
UPD_DIR="$OUT_DIR/update"
mkdir -p "$IMG_DIR"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE" "$IMG_DIR"/*.tar.gz.tmp' EXIT

# ── 国内源 ─────────────────────────────────────────────
# 默认走国内源(Docker Hub、gcr.io、Debian、crates.io、npm 在国内都不稳)。BUILD_MIRROR=official 走官方源。
# Dockerfile 里这些都是可选 build arg,不传就是官方源;直接 docker build 不受影响。
BUILD_ARGS=()
CN=
if [ "${BUILD_MIRROR:-cn}" = cn ]; then
  CN=1
  BUILD_ARGS=(
    --build-arg APT_MIRROR=http://mirrors.aliyun.com
    --build-arg CARGO_MIRROR=sparse+https://rsproxy.cn/index/
    --build-arg NPM_REGISTRY=https://registry.npmmirror.com
  )
fi

# 镜像本地没有就拉:国内源模式下从镜像站拉下来再打上原名,FROM / compose 都用原名。
# 已经有的不重新拉,保持基础镜像稳定,构建缓存才命中得上。第三方镜像的版本写死在 compose 里,升级 = 改那里;
# Dockerfile 的基础镜像(rust / debian / node / distroless)tag 会跟着出安全更新,要吃到就先 docker image rm 它。
ensure_image() {
  local ref="$1" src
  docker image inspect "$ref" >/dev/null 2>&1 && return 0
  if [ -z "$CN" ]; then
    docker pull -q --platform linux/amd64 "$ref" >/dev/null || die "拉不到 $ref"
    echo "  ↓ $ref"
    return 0
  fi
  local candidates=()
  case "$ref" in
    gcr.io/*) candidates=("m.daocloud.io/$ref") ;;
    */*)      candidates=("docker.m.daocloud.io/$ref" "docker.1ms.run/$ref") ;;
    *)        candidates=("docker.m.daocloud.io/library/$ref" "docker.1ms.run/library/$ref") ;;
  esac
  for src in "${candidates[@]}"; do
    if docker pull -q --platform linux/amd64 "$src" >/dev/null 2>&1; then
      docker tag "$src" "$ref" && docker image rm "$src" >/dev/null
      echo "  ↓ $ref(来自 ${src%%/*})"
      return 0
    fi
  done
  die "拉不到 $ref(试过:${candidates[*]})"
}

echo "═══ 打包 $NAME(模式:$MODE,源:$([ -n "$CN" ] && echo 国内 || echo 官方))═══"

# ── 基础镜像 + 第三方镜像 ──────────────────────────────
# Dockerfile 里要从外面来的镜像:跳过 FROM 的 --platform 之类的参数、内置的空镜像 scratch、前面阶段的名字、带变量的
from_images() { # $1=Dockerfile
  awk '{ sub(/\r$/, "") } toupper($1) == "FROM" {
    i = 2; while ($i ~ /^--/) i++
    if ($i != "scratch" && !($i in stage) && $i !~ /\$/) print $i
    if (toupper($(i + 1)) == "AS") stage[$(i + 2)] = 1
  }' "$1" | sort -u
}

echo "▶ 准备基础镜像"
BUILD_DFS=()     # 这次要构建的服务用到的 Dockerfile
NEED_GIT_DEPS=   # 有没有要在 baserust 里构建的
for svc in "${TARGETS[@]}"; do
  i="$(index_of "$svc")"
  [ "${KINDS[$i]}" = build ] || continue
  BUILD_DFS+=("${DOCKERFILES[$i]}")
  if [ "${CONTEXTS[$i]}" = baserust ]; then NEED_GIT_DEPS=1; fi
done
for df in $(printf '%s\n' ${BUILD_DFS[@]+"${BUILD_DFS[@]}"} | sort -u); do
  for ref in $(from_images "$df"); do ensure_image "$ref"; done
done

# ── git 依赖的本地源码 ─────────────────────────────────
# baserust 依赖的 idm / content 在 Cargo.toml 里按 GitHub tag 引用;构建时改用本地子模块
# (git archive 出当前提交的干净源码,不带 target/ 和未提交的改动),不用连 GitHub。
# 先核对:子模块的提交号必须等于 baserust/Cargo.lock 里记的,否则构建出来的不是锁定的版本(CI 也跑这个检查)。
# 只在这次要构建 baserust 里的镜像时做。
GIT_DEP_ARGS=()
if [ -n "$NEED_GIT_DEPS" ]; then
  bash scripts/check-git-deps.sh >/dev/null || die "子模块和 baserust/Cargo.lock 对不上(见上)"
  for dep in idm:rust-idm content:rust-content; do
    crate="${dep%%:*}"; sub="${dep#*:}"
    mkdir -p "$STAGE/src-$crate"
    git -C "$sub" archive --format=tar HEAD | tar -x -C "$STAGE/src-$crate"
    GIT_DEP_ARGS+=(--build-context "$crate-src=$STAGE/src-$crate")
  done
fi

# ── 构建 / 拉取 ────────────────────────────────────────
for svc in "${TARGETS[@]}"; do
  i="$(index_of "$svc")"
  img="${IMAGES[$i]}"
  if [ "${KINDS[$i]}" = pull ]; then
    ensure_image "$img"
    continue
  fi
  ctx="${CONTEXTS[$i]}"; target="${BUILD_TARGETS[$i]}"
  echo "▶ 构建 $svc → $img($ctx${target:+,target $target};Rust 首次编译要十几分钟)"
  extra=()
  if [ "$ctx" = baserust ]; then extra=(${GIT_DEP_ARGS[@]+"${GIT_DEP_ARGS[@]}"}); fi
  # 前端错误上报带的版本号 = 前端仓库的提交号(有未提交的改动加 -dirty)
  if [ "$ctx" = basereact ]; then
    release="$(git -C basereact rev-parse --short HEAD)"
    [ -z "$(git -C basereact status --porcelain)" ] || release="$release-dirty"
    extra=(--build-arg "APP_RELEASE=$release")
  fi
  # --provenance=false:默认附带的构建来源信息里有时间戳,内容一样的镜像每次构建 ID 都不同,「没变化就不导出」就失效了。
  build=(docker build --platform linux/amd64 --provenance=false -f "${DOCKERFILES[$i]}" ${BUILD_ARGS[@]+"${BUILD_ARGS[@]}"} ${extra[@]+"${extra[@]}"})
  DOCKER_BUILDKIT=1 "${build[@]}" ${target:+--target "$target"} -t "$img" "$ctx"
  # sourcemap 和镜像出自同一次构建(参数相同,命中缓存,只是把文件导出来);按前端版本号归档,错误日志里的 release 就是它。
  if [ "$svc" = web ]; then
    maps="$OUT_DIR/sourcemaps/$release"
    rm -rf "$maps"
    mkdir -p "$maps"
    DOCKER_BUILDKIT=1 "${build[@]}" --target sourcemaps --output "type=local,dest=$maps" "$ctx"
    echo "  sourcemap → $maps($(find "$maps" -name '*.map' | wc -l | tr -d ' ') 个)"
  fi
done

# ── 导出 ───────────────────────────────────────────────
id_file() { echo "$IMG_DIR/$(echo "${1%%:*}" | tr '/' '_').id"; }   # $1=镜像名
EXPORTED=()
REPLACED=()
EXPORTED_IDS=()   # 导出成功的「镜像名 镜像 ID」:整个包做完(update/ 装好)才记下,中途失败下次会重新导出
for svc in "${TARGETS[@]}"; do
  i="$(index_of "$svc")"
  img="${IMAGES[$i]}"
  arch="$(docker image inspect -f '{{.Architecture}}' "$img")" || die "没找到镜像 $img"
  [ "$arch" = amd64 ] || die "$img 是 $arch,服务器要 amd64"

  file="$(echo "${img%%:*}" | tr '/' '_')"
  base="$IMG_DIR/$file"
  id="$(docker image inspect -f '{{.Id}}' "$img")"
  if [ "${KINDS[$i]}" = build ]; then
    hex="${id#sha256:}"
    img="${img%%:*}:${hex:0:12}"
    docker tag "$id" "$img"
    IMAGES[i]="$img"
  fi
  # 比镜像名也比 ID:名字(版本号)变了、内容没变时也要重新导出,否则服务器上没有新名字的镜像
  if [ "$MODE" = changed ] && [ -f "$base.tar.gz" ] && [ "$(cat "$base.id" 2>/dev/null)" = "$img $id" ]; then
    echo "  = $svc 没变化,跳过"
    continue
  fi
  echo "  ↓ 导出 $svc → $base.tar.gz"
  # gzip:docker load 原生能解,服务器不依赖额外工具。先写临时文件再改名:中途失败不留半截文件。
  docker save "$img" | gzip -1 > "$base.tar.gz.tmp"
  mv -f "$base.tar.gz.tmp" "$base.tar.gz"
  # 被这一版顶替的自家镜像 tag:包做完就删,不然本机每打一次包就多留一份镜像
  old="$(cut -d' ' -f1 "$base.id" 2>/dev/null || true)"
  if [ "${KINDS[$i]}" = build ] && [[ "$old" = *:* ]] && [ "$old" != "$img" ]; then REPLACED+=("$old"); fi
  rm -f "$base.id"
  EXPORTED+=("$base.tar.gz")
  EXPORTED_IDS+=("$img $id")
done
# 只构建了指定的几个时,其余的沿用上次导出的那一版(服务器上应当就是它)
for i in "${!SERVICES[@]}"; do
  case " ${TARGETS[*]} " in *" ${SERVICES[$i]} "*) continue ;; esac
  last="$(cut -d' ' -f1 "$(id_file "${IMAGES[$i]}")" 2>/dev/null || true)"
  [[ "$last" = *:* ]] || die "没有 ${SERVICES[$i]} 的导出记录,不知道服务器上是哪一版:先完整打一次包(./scripts/prod/build.sh)"
  [ "${KINDS[$i]}" = build ] || [ "$last" = "${IMAGES[$i]}" ] || die "${SERVICES[$i]} 的版本变了(${IMAGES[$i]}),上次导出的是 $last:把它一起带上,或者完整打一次包"
  IMAGES[i]="$last"
done

# ── 部署包(只有配置、密钥和脚本)──────────────────────
PKG_NAME="$NAME-deploy_$(date +%Y%m%d_%H%M%S)"
PKG="$STAGE/$PKG_NAME"
mkdir -p "$PKG/keys" "$PKG/scripts"
echo "▶ 收集部署文件"
# compose 里自家镜像的 tag 占位换成这一版的 tag(写成字面量,不放 .env,原因见 docker-compose.prod.yml 的文件头)。
# 项目钩子的 compose.project.yml 也一样,项目镜像的占位按服务名(见 tag_var)。
TAG_SEDS=()
for i in "${!SERVICES[@]}"; do
  [ "${KINDS[$i]}" = build ] || continue
  TAG_SEDS+=(-e "s/\${$(tag_var "${SERVICES[$i]}"):-latest}/${IMAGES[$i]##*:}/")
done
PKG_COMPOSE=("$COMPOSE_PROD" "$COMPOSE_WEB")
[ ! -f "$COMPOSE_PROJECT" ] || PKG_COMPOSE+=("$COMPOSE_PROJECT")
for f in "${PKG_COMPOSE[@]}"; do
  sed "${TAG_SEDS[@]}" "$f" > "$PKG/$(basename "$f")"
done
# 注释以外还有 _IMAGE_TAG 或 :latest,就是 compose 里的写法变了、上面没换到
if (cd "$PKG" && grep -vhE '^ *#' "${PKG_COMPOSE[@]##*/}") | grep -E '_IMAGE_TAG|:latest'; then die "compose 里有没换成固定版本的镜像(见上)"; fi
cp deploy/nginx.conf "$PKG/nginx.conf"
[ ! -f "$HOOKS/project-data" ] || cp "$HOOKS/project-data" "$PKG/project-data"
cp "$ENV_PROD" "$PKG/.env"
cp "$SECRETS/keys/prod-ed25519.pem" "$SECRETS/keys/prod-ed25519.pub.pem" "$PKG/keys/"
cp "$SECRETS/seed.prod.toml" "$PKG/seed.prod.toml"
cp -R baserust/scripts/initdb "$PKG/scripts/initdb"
cp scripts/prod/{deploy,lib,backup,restore,rollback,host-report}.sh "$PKG/"
chmod 600 "$PKG/.env" "$PKG/keys/prod-ed25519.pem" "$PKG/seed.prod.toml"
chmod +x "$PKG"/*.sh
# 版本信息:总仓库与各子模块的提交号;有没提交的改动会标出来(这种包没法从仓库复现)。再加每个镜像的名字和 ID。
{
  echo "package: $PKG_NAME"
  echo "built: $(date '+%Y-%m-%d %H:%M:%S %z')"
  # 未跟踪的文件也算:docker 构建上下文里有它们
  dirty=
  [ -z "$(git status --porcelain --ignore-submodules=dirty -- . ':!prod')" ] || dirty=' (有未提交改动)'
  echo "stack: $(git rev-parse --short HEAD)$dirty"
  git submodule status | while read -r sha path rest; do
    dirty=
    [ -z "$(git -C "$path" status --porcelain 2>/dev/null)" ] || dirty=' (有未提交改动)'
    echo "$path: ${sha#[-+U ]}$dirty"
  done
  for i in "${!SERVICES[@]}"; do
    echo "image ${SERVICES[$i]}: ${IMAGES[$i]} $(docker image inspect -f '{{.Id}}' "${IMAGES[$i]}" 2>/dev/null || cut -d' ' -f2 "$(id_file "${IMAGES[$i]}")")"
  done
} > "$PKG/VERSION"

# 自解压:一段 bash 头 + __PAYLOAD__ 标记行 + tar 原始字节。头部用 tail 从标记的下一行起原样取出 tar。
# 镜像不在包里:头部把包所在目录下的 images/ 交给 deploy.sh。
OUT="$OUT_DIR/$PKG_NAME.run"
cat > "$OUT" <<HEADER
#!/usr/bin/env bash
# $NAME 离线部署包(自解压)。在服务器上执行:bash $PKG_NAME.run
# 镜像文件放在本文件旁边的 images/ 目录下;没有的镜像沿用服务器上已有的。
[ -n "\${BASH_VERSION:-}" ] || exec bash "\$0" "\$@"
set -euo pipefail
umask 077   # 包里是明文 .env 和私钥:解出来的东西只给自己看
SELF="\$(cd "\$(dirname "\$0")" && pwd)/\$(basename "\$0")"
chmod 600 "\$SELF"
WORK="\$(mktemp -d "\$(dirname "\$SELF")/.deploy.XXXX")"
trap 'rm -rf "\$WORK"' EXIT
echo "▶ 解包到 \$WORK"
tail -n +"\$(awk '/^__PAYLOAD__\$/ { print NR + 1; exit }' "\$SELF")" "\$SELF" | tar -x -C "\$WORK"
DEPLOY_UPLOAD_DIR="\$(dirname "\$SELF")" DEPLOY_IMAGES_DIR="\$(dirname "\$SELF")/images" bash "\$WORK/$PKG_NAME/deploy.sh" "\$@"
exit
__PAYLOAD__
HEADER
# 不用管道接 grep -q:开着 pipefail 时,grep 一匹配就退出,前面的 tar 可能吃到 SIGPIPE,整条管道算失败 → 偶发误判成非 GNU tar。
if grep -qi 'gnu tar' <<<"$(tar --version 2>/dev/null)"; then
  tar_own=(--owner=0 --group=0 --numeric-owner --no-xattrs)
else
  tar_own=(--uid 0 --gid 0 --no-xattrs --no-mac-metadata)
fi
COPYFILE_DISABLE=1 tar "${tar_own[@]}" -cf - -C "$STAGE" "$PKG_NAME" >> "$OUT"
chmod 600 "$OUT"   # 含明文 .env 和私钥

find "$OUT_DIR" -maxdepth 1 -name "$NAME-deploy_*.run" ! -name "$PKG_NAME.run" -delete
cp scripts/prod/migrate-export.sh scripts/prod/migrate-import.sh "$OUT_DIR/"

# ── update/:这次要上传的东西 ───────────────────────────
rm -rf "$UPD_DIR"
mkdir -p "$UPD_DIR/images"
cp -p "$OUT" "$UPD_DIR/"
for i in ${EXPORTED[@]+"${!EXPORTED[@]}"}; do
  f="${EXPORTED[$i]}"
  ln "$f" "$UPD_DIR/images/" 2>/dev/null || cp -p "$f" "$UPD_DIR/images/"
  echo "${EXPORTED_IDS[$i]}" > "${f%.tar.gz}.id"
done
for old in ${REPLACED[@]+"${REPLACED[@]}"}; do docker image rm "$old" >/dev/null 2>&1 || true; done

echo
echo "✅ 打包完成($(sed -n 's/^stack: //p' "$PKG/VERSION"))"
echo "  要上传的:$UPD_DIR/ 整个目录($(du -sh "$UPD_DIR" | cut -f1)),服务器上进去执行 bash $PKG_NAME.run"
if [ "${#EXPORTED[@]}" -gt 0 ]; then
  for f in "${EXPORTED[@]}"; do echo "    images/$(basename "$f")($(du -h "$f" | cut -f1))"; done
else
  echo "    镜像都没变化,里面只有 .run"
fi
grep -q '有未提交改动' "$PKG/VERSION" && echo "  ⚠️ 有仓库带着未提交的改动打的包,见包里的 VERSION"
echo "  全部镜像仍在 $IMG_DIR/(下次比较的基准,别删)"
echo "  ⚠️ 部署包里有全部生产密钥和 JWT 私钥,别外传"
