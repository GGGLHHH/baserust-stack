#!/usr/bin/env bash
# new-project.sh + sync-base.sh 的端到端测试:用本机的裸仓库当远端,起一个项目,再把底座的更新同步进去。
#   bash scripts/tests/new-project.test.sh        (要 git、docker compose;Git Bash 也行)。不碰任何真的远端
#
# 底座是用当前工作区(含没提交的改动)拼出来的;三个库换成只有一个文件的桩仓库(Cargo.lock 里锁的提交号跟着改),跑得快。
#
# 覆盖:
#   1. 生成的项目:compose 项目名、一套自己的开发端口(compose 解析出来的、后端 / 前端的 .env.example、没有 .env 时的兜底值)、
#      不收依赖升级 PR;底座的端口在这些文件里一个不剩
#   2. 自动分到的端口和并排目录里别的项目不撞
#   3. 同步:底座改了端口 / 项目名 / dependabot 旁边甚至同一行的内容,项目也在同样的文件里加过自己的东西 —— 没有冲突,两边的改动都在
#   4. 项目和底座真的改了同一行:停下并列出文件
#   5. 已有的项目(没分配过端口)用 project-overlay.sh 补一套
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STACK="$(cd "$HERE/../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
# 远端地址要写进 git 配置:Git Bash 下用 Windows 写法的路径,git.exe 才认
WORK="$(cd "$WORK" && { pwd -W 2>/dev/null || pwd; })"

export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid
# protocol.file.allow:子模块的远端是本机目录,git 默认不许
export GIT_CONFIG_COUNT=3 GIT_CONFIG_KEY_0=protocol.file.allow GIT_CONFIG_VALUE_0=always \
  GIT_CONFIG_KEY_1=core.autocrlf GIT_CONFIG_VALUE_1=false GIT_CONFIG_KEY_2=commit.gpgsign GIT_CONFIG_VALUE_2=false
# 当前 shell 里的端口变量会盖过 .env 文件,影响 compose 的解析结果
unset NGINX_PORT APP_PORT IDM_PORT PG_PORT MINIO_PORT MINIO_CONSOLE_PORT NATS_PORT REDIS_PORT DBHUB_PORT DEV_BIND COMPOSE_PROJECT_NAME

fails=0
check() { # $1=说明 $2=期望 $3=实际
  if [ "$2" = "$3" ]; then echo "  ok   $1"; else echo "  FAIL $1:期望 [$2],实际 [$3]"; fails=$((fails + 1)); fi
}
run() { # $1=期望的退出码 其余=命令;输出留在 $WORK/out
  local want="$1" rc=0
  shift
  "$@" >"$WORK/out" 2>&1 </dev/null || rc=$?
  if [ "$rc" != "$want" ]; then echo "  FAIL $*:期望退出码 $want,实际 $rc,输出:"; sed 's/^/    | /' "$WORK/out"; exit 1; fi
}

echo "▶ 准备底座的远端"
BASE="$WORK/base-remote"
mkdir -p "$BASE" "$WORK/src"
publish() { # $1=仓库名 $2=分支:把 $WORK/src/$1 的内容提交、推成裸仓库
  git init -q -b "$2" "$WORK/src/$1"
  git -C "$WORK/src/$1" add -A
  git -C "$WORK/src/$1" commit -q -m "base"
  git clone -q --bare "$WORK/src/$1" "$BASE/$1.git"
}
snapshot() { # $1=源目录 $2=仓库名:工作区里会进仓库的文件(含没提交的改动;删掉的跳过)
  mkdir -p "$WORK/src/$2"
  (cd "$1" && git ls-files -co --exclude-standard | while IFS= read -r f; do if [ -f "$f" ]; then printf '%s\0' "$f"; fi; done \
    | tar --null -T - -cf -) | tar -xf - -C "$WORK/src/$2"
}
for lib in rust-idm rust-content cadenza; do
  mkdir -p "$WORK/src/$lib"
  echo "$lib" >"$WORK/src/$lib/README.md"
  publish "$lib" master
done
snapshot "$STACK/baserust" baserust
snapshot "$STACK/basereact" basereact
for dep in idm:rust-idm content:rust-content; do
  sha="$(git -C "$WORK/src/${dep#*:}" rev-parse HEAD)"
  sed -i -E "s|^(source = \"git\+[^\"]*/${dep#*:}\?[^#]*#)[0-9a-f]+\"|\1$sha\"|" "$WORK/src/baserust/Cargo.lock"
done
publish baserust master
publish basereact master
snapshot "$STACK" baserust-stack
rm -f "$WORK/src/baserust-stack/project.env"
git init -q -b main "$WORK/src/baserust-stack"
for sub in baserust basereact rust-idm rust-content cadenza; do
  git -C "$WORK/src/baserust-stack" update-index --add --cacheinfo "160000,$(git -C "$WORK/src/$sub" rev-parse HEAD),$sub"
done
(cd "$WORK/src/baserust-stack" && find . -mindepth 1 -maxdepth 1 ! -name .git -exec git add {} + && git commit -q -m base)
git clone -q --bare "$WORK/src/baserust-stack" "$BASE/baserust-stack.git"
git clone -q --recurse-submodules "$BASE/baserust-stack.git" "$WORK/base"

echo "▶ 1. 起项目"
PROJ="$WORK/proj-remote"
mkdir -p "$PROJ" "$WORK/projects"
for r in shop-stack shop-backend shop-frontend; do git init -q --bare "$PROJ/$r.git"; done
run 0 bash "$WORK/base/scripts/new-project.sh" shop --remote-base "$PROJ" --dir "$WORK/projects/shop-stack"
S="$WORK/projects/shop-stack"
port() { sed -n "s/^$1=//p" "$S/.env.project"; }
check "compose 项目名" "name: shop-stack" "$(grep '^name:' "$S/compose.yaml")"
run 0 env -C "$S" docker compose config
check "compose 解析出来的项目名" "name: shop-stack" "$(grep '^name:' "$WORK/out")"
published() { sed -n 's/^ *published: "\([0-9]*\)"/\1/p' "$WORK/out" | sort -n | tr '\n' ' '; }
check "compose 发布的端口全是项目自己的" \
  "$(for k in NGINX_PORT APP_PORT IDM_PORT PG_PORT MINIO_PORT MINIO_CONSOLE_PORT NATS_PORT REDIS_PORT DBHUB_PORT; do port $k; done | sort -n | tr '\n' ' ')" "$(published)"
check "除 nginx 外都只绑回环" 8 "$(grep -c 'host_ip: 127.0.0.1' "$WORK/out")"
check "后端监听端口" "BIND_ADDR=0.0.0.0:$(port BACKEND_DEV_PORT)" "$(grep '^BIND_ADDR=' "$S/baserust/.env.example")"
check "后端连的数据库端口" 5 "$(grep -c "^[A-Z]*_DB_PORT=$(port PG_PORT)\$" "$S/baserust/.env.example")"
check "前端代理到自己的后端" "BACKEND_ORIGIN=http://localhost:$(port BACKEND_DEV_PORT)" "$(grep '^BACKEND_ORIGIN=' "$S/basereact/.env.example")"
check "没有 .env 时前端也用自己的端口" 2 "$(grep -cE "\?\? ('http://localhost:$(port BACKEND_DEV_PORT)'|$(port FRONTEND_DEV_PORT)\))" "$S/basereact/vite.config.ts")"
check "底座的端口一个不剩" "" "$(cd "$S" && grep -nwE '5821|9862|9863|2224|2225|3777|6453|6454|8137|7621' baserust/.env.example baserust/justfile basereact/.env.example basereact/vite.config.ts || true)"
for f in .github baserust/.github basereact/.github; do
  check "$f 不收依赖升级 PR" "$(grep -c 'package-ecosystem:' "$S/$f/dependabot.yml")" "$(grep -c '^    open-pull-requests-limit: 0$' "$S/$f/dependabot.yml")"
done
check "推上去的和本地一致" "$(git -C "$S" rev-parse HEAD)" "$(git -C "$PROJ/shop-stack.git" rev-parse main)"
check "工作区干净" "" "$(git -C "$S" status --porcelain)"

echo "▶ 2. 端口不和别的项目撞"
pick() { bash -c '. "$1/scripts/project-overlay.sh"; overlay_pick_port_base "$2" "$3"' sh "$STACK" "$1" "$WORK/projects"; }
check "同名的算出来本来是同一段,已被占用就往后挪" $(($(port PORT_BASE) + 20)) "$(pick shop)"
check "没撞的:每次算出来一样" "$(pick other)" "$(pick other)"

echo "▶ 3. 底座更新 → 同步"
# 底座:改端口所在的行、挨着的行,改 dependabot、项目名旁边的注释
b="$WORK/base"
git -C "$b/baserust" switch -q -C master
sed -i -e 's/^BIND_ADDR=0.0.0.0:8137$/BIND_ADDR=127.0.0.1:8137\nBASE_NEW=1/' "$b/baserust/.env.example"
sed -i -e 's/interval: monthly/interval: weekly/' "$b/baserust/.github/dependabot.yml"
git -C "$b/baserust" commit -qam "base: change env and dependabot"
git -C "$b/baserust" push -q origin master
git -C "$b/basereact" switch -q -C master
sed -i -e "s|^\( *\)const backend = .*|\1// 底座加的注释\n&|" "$b/basereact/vite.config.ts"
git -C "$b/basereact" commit -qam "base: touch vite config"
git -C "$b/basereact" push -q origin master
sed -i -e 's/^name: baserust-stack$/# 底座加的注释\n&/' "$b/compose.yaml"
git -C "$b" commit -qam "base: bump"
git -C "$b" push -q origin main
# 项目:在同样的文件里加自己的东西
printf '\nSHOP_KEY=1\n' >>"$S/baserust/.env.example"
git -C "$S/baserust" switch -q -C master
git -C "$S/baserust" commit -qam "shop: own setting"
git -C "$S/baserust" push -q origin master
git -C "$S" commit -qam "shop: bump backend"
run 0 bash "$S/scripts/sync-base.sh" --no-test
check "后端端口那一行:底座的改动 + 项目的端口" "BIND_ADDR=127.0.0.1:$(port BACKEND_DEV_PORT) BASE_NEW=1 SHOP_KEY=1" \
  "$(grep -E '^(BIND_ADDR|BASE_NEW|SHOP_KEY)=' "$S/baserust/.env.example" | tr '\n' ' ' | sed 's/ $//')"
check "dependabot:底座的改动 + 仍然不收 PR" "weekly 0" "$(sed -n 's/^ *interval: //p' "$S/baserust/.github/dependabot.yml" | sort -u) $(sed -n 's/^ *open-pull-requests-limit: //p' "$S/baserust/.github/dependabot.yml" | sort -u)"
check "前端:底座的改动 + 项目的端口" 2 "$(grep -cE "底座加的注释|const backend = .*:$(port BACKEND_DEV_PORT)'" "$S/basereact/vite.config.ts")"
check "总仓库:底座的改动 + 项目名" "# 底座加的注释 name: shop-stack" "$(grep -B1 '^name:' "$S/compose.yaml" | tr '\n' ' ' | sed 's/ $//')"
check "底座的端口没跟着回来" "" "$(cd "$S" && grep -nwE '5821|8137|7621' baserust/.env.example baserust/justfile basereact/.env.example basereact/vite.config.ts || true)"
check "合并都提交了" "" "$(git -C "$S" status --porcelain)"
run 0 bash "$S/scripts/sync-base.sh" --no-test
check "没有新东西时再同步:什么都不做" yes "$(grep -q '总仓库已包含底座' "$WORK/out" && echo yes || echo no)"

echo "▶ 4. 真的改了同一行"
for r in "" baserust basereact; do git -C "$S/$r" switch -q -C main; done
sed -i 's/^RUST_LOG=.*/RUST_LOG=shop/' "$S/baserust/.env.example"
git -C "$S/baserust" commit -qam "shop: log level"
git -C "$S" commit -qam "shop: bump"
for r in "" baserust basereact; do git -C "$S/$r" branch -D "sync/base-$(date +%Y%m%d)" >/dev/null; done
sed -i 's/^RUST_LOG=.*/RUST_LOG=base/' "$b/baserust/.env.example"
git -C "$b/baserust" commit -qam "base: log level"
git -C "$b/baserust" push -q origin master
git -C "$b" commit -qam "base: bump"
git -C "$b" push -q origin main
run 1 bash "$S/scripts/sync-base.sh" --no-test
check "停下并列出冲突的文件" yes "$(grep -q '^     .env.example$' "$WORK/out" && echo yes || echo no)"

echo "▶ 5. 给没分配过端口的老项目补一套"
O="$WORK/projects/old-stack"
git clone -q --recurse-submodules "$BASE/baserust-stack.git" "$O"
echo "PROJECT_NAME=old" >"$O/project.env"
run 0 bash "$O/scripts/project-overlay.sh" --port-base 26000
check "后端、前端、compose 用同一套" "26008 26008 26003" \
  "$(sed -n 's/^BIND_ADDR=.*://p' "$O/baserust/.env.example") $(sed -n 's/^BACKEND_ORIGIN=.*://p' "$O/basereact/.env.example") $(sed -n 's/^PG_PORT=//p' "$O/.env.project")"
run 1 bash "$O/scripts/project-overlay.sh"
check "已经有了就不再分配" yes "$(grep -q '已经分配过' "$WORK/out" && echo yes || echo no)"

echo
if [ "$fails" -gt 0 ]; then echo "❌ $fails 项不通过"; exit 1; fi
echo "✅ 全部通过"
