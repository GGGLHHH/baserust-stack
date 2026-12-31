#!/usr/bin/env bash
# 生产部署脚本的全流程测试:老部署升级 → 升级(带迁移、换密码)→ 回滚 → 备份 → 破坏 → 恢复,全部在真容器上跑。
#   sudo bash scripts/tests/deploy-lifecycle.test.sh        要 root、docker(compose ≥ 2.20)、GNU 的 cp / find(Linux)
#   LIFECYCLE_DIR=<目录>   工作目录(缺省 mktemp)。在「挂了 docker.sock 的容器」里跑时要指定:宿主机和容器里路径相同的目录
#
# compose 文件、nginx 配置、建库脚本、postgres / minio / nats / redis / nginx 都是生产用的那一份;只有自家镜像(app / migrate / web)
# 换成几行的桩 —— 这里测的是部署脚本,不是业务程序,不用等十几分钟的 Rust 编译。
# 桩的版本号从 /health 和首页能读出来,用来确认「现在跑的是哪一版」。容器、网络、镜像都带 brslc<进程号> 前缀,结束时(含失败)删掉。
#
# 覆盖:
#   1. 没有版本目录的老部署(:latest 镜像、.env 里没有 NGINX_BIND)升级:现状存成一版、先备份库、端口绑定不变、能退回去;
#      数据库容器不重建(部署脚本不改它的运行参数)
#   2. 带迁移的升级:直接回滚会被拦下并给出 revert 命令;照着做能退;也能连库一起退回升级前的备份
#   3. 换了数据库密码和 JWT 密钥的升级:密码真的生效(含超级用户),挂载密钥的容器重建
#   4. 备份:在线、没变的文件和上一份共用、按份数清理、失败不留半成品也不动旧备份
#   5. 恢复:库、文件回到备份那一刻,补上优化器统计,JetStream 清空、最近 7 天的事件重发;损坏的备份被拒、现有数据不动;
#      以前 gzip 压的备份照样能恢复
#   6. 缺镜像的包、迁移在真数据上报错的包在动手之前被拒;起不来的版本部署失败并能退回;迁移比等服务的时限还慢照样部署成功,
#      失败时停住、说清楚执行了几条,同时换了密码和密钥也能一条命令退回去;有人占着锁时说出是谁;上次断开的部署留下的迁移还在跑就等它
#   7. 项目钩子:compose.project.yml 加的服务和镜像、project.env.template 的密钥随部署起来;回滚到没有它的版本时服务撤掉;
#      project-data 里的目录跟着备份、恢复
#   8. 旧服务器导出 → 导入(migrate-export.sh / migrate-import.sh),项目服务一起停、一起起
#   9. 底座后来加的迁移编号比项目自己的小:回滚不给 revert 命令(会先退掉项目自己的表),只能连库一起退
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STACK="$(cd "$HERE/../.." && pwd)"
[ "$(id -u)" -eq 0 ] || { echo "要 root(部署脚本要求)"; exit 1; }

N="brslc$$"
WORK="${LIFECYCLE_DIR:-$(mktemp -d)}/$N"
D="$WORK/deploy"
BK="$WORK/backup"
PORT="${LIFECYCLE_PORT:-18581}"
COMPOSE=(docker compose -p "$N" --project-directory "$D" -f "$D/docker-compose.prod.yml" -f "$D/compose.web.yml")
mkdir -p "$WORK"
rehearsal_left() { docker "$@" --filter "label=com.docker.compose.project=$N-rehearsal"; }   # 试跑迁移的临时库留下的东西;$@=ps -aq 之类
cleanup() {
  for id in $(docker ps -aq --filter "label=com.docker.compose.project=$N") $(rehearsal_left ps -aq); do docker rm -f -v "$id" >/dev/null 2>&1 || true; done
  for id in $(rehearsal_left volume ls -q); do docker volume rm "$id" >/dev/null 2>&1 || true; done
  docker network rm "${N}_default" "$N-rehearsal_default" >/dev/null 2>&1 || true
  for img in $(docker image ls --format '{{.Repository}}:{{.Tag}}' --filter "reference=$N-*"); do docker image rm "$img" >/dev/null 2>&1 || true; done
  rm -rf "$WORK"
}
trap cleanup EXIT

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
out_has() { if grep -q -e "$1" "$WORK/out"; then echo yes; else echo no; fi; }
exists() { if [ -e "$1" ]; then echo yes; else echo no; fi; }
pinned() { sed -n "s#^ *image: *\($1:[^ ]*\).*#\1#p" "$STACK/baserust/docker-compose.prod.yml" | head -n 1; }

# ── 桩镜像 ─────────────────────────────────────────────
NGINX="$(pinned nginx)"; POSTGRES="$(pinned postgres)"
# $1=版本号 $2=tag $4=web 的首页状态码 $3=比 v0 多带哪些迁移:no | yes(加一列)| bad(加一列,再来一条在真数据上会报错的)|
# fail(只有报错的那条)| slow(加一列,要 40 秒)| own(项目自己的 1000 号)| own+yes(1000 号,和底座后来加的 2 号)
build_images() {
  local c="$WORK/ctx-$1"
  mkdir -p "$c/migrations/app" "$c/migrations/idm"
  cat >"$c/app.conf" <<EOF
events {}
http { server { listen 8080;
  location /api/ { default_type application/json; return 401 '{"code":"unauthorized","error":"stub"}'; }
  location / { return 200 '$1'; } } }
EOF
  cat >"$c/web.conf" <<EOF
events {}
http { server { listen 3000; location / { return $4 '$1'; } } }
EOF
  printf '#!/bin/sh\nexec nginx -g "daemon off;"\n' >"$c/idm"
  printf '#!/bin/sh\necho "rebuild_search stub"\n' >"$c/rebuild_search"
  printf '#!/bin/sh\nexec curl -fsS -o /dev/null http://127.0.0.1:3000/\n' >"$c/node"
  cat >"$c/migrations/app/0001_init.up.sql" <<'SQL'
create table widgets (id int primary key, name text not null);
create table outbox (id bigserial primary key, created_at timestamptz not null default now(), published_at timestamptz);
SQL
  echo 'drop table outbox; drop table widgets;' >"$c/migrations/app/0001_init.down.sql"
  cat >"$c/migrations/idm/0001_init.up.sql" <<'SQL'
create table users (id int primary key);
create table tenant_members (user_id int);
SQL
  echo 'drop table tenant_members; drop table users;' >"$c/migrations/idm/0001_init.down.sql"
  case "$3" in yes|bad|slow|own+yes)
    echo "alter table widgets add column price int not null default 7;$([ "$3" != slow ] || echo ' select pg_sleep(40);')" >"$c/migrations/app/0002_price.up.sql"
    echo "alter table widgets drop column price;" >"$c/migrations/app/0002_price.down.sql" ;;
  esac
  case "$3" in bad|fail) echo "alter table widgets add constraint only_one check (id < 2);" >"$c/migrations/app/0003_bad.up.sql" ;; esac
  case "$3" in own*)
    echo "create table orders (id int primary key);" >"$c/migrations/app/1000_orders.up.sql"
    echo "drop table orders;" >"$c/migrations/app/1000_orders.down.sql" ;;
  esac
  # 照 sqlx migrate 的行为:跑没执行过的;库里有这个镜像不认识的编号就报错退出
  cat >"$c/migrate.sh" <<'SH'
#!/bin/sh
set -eu
action="${1:-run}"; only="${2:-}"
for s in app idm; do
  [ -z "$only" ] || [ "$only" = "$s" ] || continue
  case "$s" in
    app) export PGUSER=app_owner PGPASSWORD="$APP_DB_OWNER_PASSWORD" ;;
    idm) export PGUSER=idm PGPASSWORD="$IDM_DB_PASSWORD" ;;
  esac
  q() { psql -X -qAt -v ON_ERROR_STOP=1 -h pg -d "$POSTGRES_DB" "$@"; }
  q -c 'create table if not exists _sqlx_migrations (version bigint primary key, description text not null, installed_on timestamptz not null default now(), success boolean not null, checksum bytea not null, execution_time bigint not null)' 2>/dev/null
  if [ "$action" = revert ]; then
    v="$(q -c 'select max(version) from _sqlx_migrations')"
    q -1 -f "$(ls migrations/$s/*.down.sql | grep "/0*${v}_")" -c "delete from _sqlx_migrations where version = $v"
    continue
  fi
  for v in $(q -c 'select version from _sqlx_migrations'); do
    ls migrations/$s/*.up.sql | grep -q "/0*${v}_" || { echo "migration $v was previously applied but is missing" >&2; exit 1; }
  done
  for f in migrations/$s/*.up.sql; do
    v="$(basename "$f" | sed 's/^0*\([0-9]*\)_.*/\1/')"
    [ -z "$(q -c "select 1 from _sqlx_migrations where version = $v")" ] || continue
    q -1 -f "$f" -c "insert into _sqlx_migrations values ($v, 'x', now(), true, '', 0)"
  done
done
SH
  chmod +x "$c/idm" "$c/rebuild_search" "$c/node" "$c/migrate.sh"
  docker build -q -t "$N-app:$2" -f - "$c" >/dev/null <<EOF
FROM $NGINX
COPY app.conf /etc/nginx/nginx.conf
COPY idm rebuild_search /usr/local/bin/
EOF
  docker build -q -t "$N-web:$2" -f - "$c" >/dev/null <<EOF
FROM $NGINX
COPY web.conf /etc/nginx/nginx.conf
COPY node /nodejs/bin/node
EOF
  docker build -q -t "$N-migrate:$2" -f - "$c" >/dev/null <<EOF
FROM $POSTGRES
WORKDIR /w
COPY migrations migrations
COPY migrate.sh /migrate.sh
ENTRYPOINT ["/migrate.sh"]
EOF
}

# ── 部署包(目录结构同 build.sh 打出来的)──────────────
export ENV_PROD="$WORK/.env.prod" PROD_SECRETS="$WORK/secrets"
HOOKS="$WORK/hooks"   # 项目钩子(第 7 步之前是空的:前面几步是没有钩子的底座)
mkdir -p "$HOOKS"
export PROJECT_HOOKS_DIR="$HOOKS"
make_pkg() { # $1=版本号 $2=镜像 tag $3=项目镜像的 tag(给了就带上项目钩子的 compose.project.yml)
  local p="$WORK/pkg-$1" f
  rm -rf "$p"
  mkdir -p "$p/keys" "$p/scripts"
  for f in baserust/docker-compose.prod.yml deploy/prod/compose.web.yml; do
    sed -E "s/\\$\{(APP|MIGRATE|WEB)_IMAGE_TAG:-latest\}/$2/" "$STACK/$f" >"$p/$(basename "$f")"
  done
  cp "$STACK/deploy/nginx.conf" "$p/"
  cp "$ENV_PROD" "$p/.env"
  cp "$PROD_SECRETS"/keys/* "$p/keys/"
  cp "$PROD_SECRETS/seed.prod.toml" "$p/"
  cp -R "$STACK/baserust/scripts/initdb" "$p/scripts/initdb"
  cp "$STACK"/scripts/prod/{deploy,lib,backup,restore,rollback,host-report}.sh "$p/"
  printf 'package: %s\nstack: %s\n' "$1" "$1" >"$p/VERSION"
  if [ -n "${3:-}" ]; then sed "s/\${TRANSCODER_IMAGE_TAG:-latest}/$3/" "$HOOKS/compose.project.yml" >"$p/compose.project.yml"; cp "$HOOKS/project-data" "$p/"; fi
}
deploy() { run "$1" env DEPLOY_DIR="$D" bash "$WORK/pkg-$2/deploy.sh"; }

# ── 观察 ───────────────────────────────────────────────
sql() { "${COMPOSE[@]}" exec -T pg sh -c 'psql -X -qAt -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "$1"' sh "$1" </dev/null; }
through_gateway() { "${COMPOSE[@]}" exec -T nginx curl -s -m 5 "http://127.0.0.1$1" </dev/null; }
running() { echo "$(through_gateway /health) $(through_gateway /)"; }   # 「app 的版本 web 的版本」
mc() { "${COMPOSE[@]}" exec -T minio sh -c 'mc alias set l http://127.0.0.1:9000 "$MINIO_ROOT_USER" "$MINIO_ROOT_PASSWORD" >/dev/null && '"$1" </dev/null; }
put() { mc "printf %s '$2' | mc pipe -q l/content/$1 >/dev/null"; }
get() { mc "mc cat l/content/$1" 2>/dev/null || echo missing; }
cid() { "${COMPOSE[@]}" ps -q "$1"; }
# 项目钩子的服务:上面的 COMPOSE 不带 compose.project.yml,按标签找。输出容器状态,没有容器就是空的
svc_state() { docker ps -a --filter "label=com.docker.compose.project=$N" --filter "label=com.docker.compose.service=$1" --format '{{.State}}'; }
backups() { find "$BK" -mindepth 1 -maxdepth 1 -name '[0-9]*' -printf '%f\n' 2>/dev/null | { grep -E -e "$1" || true; } | sort; }
BEFORE='-before-deploy$'; DAILY='^[0-9]+-[0-9]+$'
last_backup() { backups "$1" | tail -n 1; }

echo "▶ 准备(桩镜像、配置)"
build_images v0 latest no 200
build_images v1 t1 no 200
(cd "$STACK" && bash scripts/prod/init.sh --name "$N" --port "$PORT" >/dev/null)
printf 'BACKUP_TIME=off\nBACKUP_DIR=%s\nBACKUP_KEEP=2\n' "$BK" >>"$ENV_PROD"

echo "▶ 1. 老部署(没有版本目录、:latest 镜像、没有 NGINX_BIND)升级"
make_pkg old latest
mkdir -p "$D"
(cd "$WORK/pkg-old" && cp -R docker-compose.prod.yml compose.web.yml nginx.conf keys scripts seed.prod.toml VERSION "$D/" && grep -v '^NGINX_BIND=' .env >"$D/.env")
run 0 "${COMPOSE[@]}" up -d --wait --wait-timeout 180
check "老部署在跑" "v0 v0" "$(running)"
sql "insert into app.widgets values (1, 'a'), (2, 'b');
     insert into app.outbox (published_at) values (now() - interval '30 days'), (now() - interval '2 days'), (now())" >/dev/null
put keep.txt hello
sed -i '/^NGINX_BIND=/d' "$ENV_PROD"
pg_before="$(cid pg)"
make_pkg v1 t1
deploy 0 v1
check "跑的是 v1" "v1 v1" "$(running)"
check "数据库容器还是原来那个" "$pg_before" "$(cid pg)"
check "app / idm 的文件描述符上限抬高了" "65536 65536" "$(for s in app idm; do "${COMPOSE[@]}" exec -T "$s" sh -c 'ulimit -n' </dev/null; done | tr '\n' ' ' | sed 's/ $//')"
check "升级前自动备份了库" 1 "$(backups "$BEFORE" | wc -l)"
check "没有 NGINX_BIND 时保持绑所有网卡(没指定地址)" "" "$(docker inspect -f '{{(index (index .HostConfig.PortBindings "80/tcp") 0).HostIp}}' "$(cid nginx)")"
check "提示端口和代理层数的风险" yes "$(out_has 'NGINX_BIND=127.0.0.1')"
check "部署目录只给 root 进" 700 "$(stat -c %a "$D")"
check "老部署存成了一版" yes "$(exists "$D/releases/old/.deployed")"
check "存档里的镜像不再是 :latest" 0 "$(grep -vh '^ *#' "$D"/releases/old/*.yml | grep -c -- '-\(app\|migrate\|web\):latest' || true)"
check "数据还在" "2 hello" "$(sql 'select count(*) from app.widgets') $(get keep.txt)"
HR="$D/data/host-report"
host() { sql "select ('$(cat "$HR/host.json")'::jsonb) #>> '{$1}'"; }
check "收集了一份服务器状况,应用的容器里读得到" yes "$(case "$("${COMPOSE[@]}" exec -T -u 10001 app cat /host-report/host.json </dev/null)" in *'"cpu_count"'*) echo yes ;; *) echo no ;; esac)"
check "常驻的容器都在,都在跑;一次性的不在" "app idm minio nats nginx pg redis web|running" \
  "$(sql "select string_agg(c->>'name', ' ' order by c->>'name') || '|' || string_agg(distinct c->>'state', ' ') from jsonb_array_elements('$(cat "$HR/host.json")'::jsonb->'containers') c")"
check "磁盘有数" yes "$([ "$(host disk,total_bytes)" -gt 0 ] && [ "$(host disk_usage,2,bytes)" -gt 0 ] && echo yes || echo no)"
check "记了发版" release "$(tail -n 1 "$HR/releases.jsonl" | sed 's/.*"kind":"\([a-z]*\)".*/\1/')"
check "升级前的那份备份记了一笔" '"scope":"database_only" "succeeded":true' "$(tail -n 1 "$HR/backups.jsonl" | grep -o '"scope":"[a-z_]*"\|"succeeded":[a-z]*' | tr '\n' ' ' | sed 's/ $//')"
run 0 bash "$D/rollback.sh"
check "退回老部署" "v0 v0" "$(running)"
check "记了退回" rollback "$(tail -n 1 "$HR/releases.jsonl" | sed 's/.*"kind":"\([a-z]*\)".*/\1/')"
run 0 bash "$D/rollback.sh" v1
check "指名再回到 v1" "v1 v1" "$(running)"

echo "▶ 2 + 3. 带迁移、换了数据库密码和 JWT 密钥的升级"
echo "NGINX_BIND=127.0.0.1" >>"$ENV_PROD"
make_pkg v1b t1
deploy 0 v1b
check "NGINX_BIND=127.0.0.1 生效" "127.0.0.1" "$(docker inspect -f '{{(index (index .HostConfig.PortBindings "80/tcp") 0).HostIp}}' "$(cid nginx)")"
pg_before="$(cid pg)"; idm_before="$(cid idm)"
(cd "$STACK" && bash scripts/prod/init.sh --rotate jwt >/dev/null)
make_pkg v1c t1
deploy 0 v1c
check "没有新迁移:不试跑" no "$(out_has '试跑')"
check "只换 JWT 密钥:idm 重建了" no "$([ "$idm_before" = "$(cid idm)" ] && echo yes || echo no)"
check "只换 JWT 密钥:数据库没动" "$pg_before" "$(cid pg)"
idm_before="$(cid idm)"
deploy 0 v1c
check "什么都没变再部署:idm 不重建" "$idm_before" "$(cid idm)"
(cd "$STACK" && bash scripts/prod/init.sh --rotate db >/dev/null && bash scripts/prod/init.sh --rotate minio >/dev/null)
build_images v2 t2 yes 200   # 用到时才建:部署成功后会清掉没有哪一版在用的自家镜像
make_pkg v2 t2
deploy 0 v2
check "跑的是 v2" "v2 v2" "$(running)"
check "有新迁移:先在备份上试跑过" yes "$(out_has '试跑这一版的迁移')"
check "迁移执行了" 7 "$(sql 'select max(price) from app.widgets')"
pw="$(sed -n 's/^POSTGRES_PASSWORD=//p' "$ENV_PROD")"
check "超级用户的新密码生效" 1 "$("${COMPOSE[@]}" exec -T -e PGPASSWORD="$pw" pg sh -c 'psql -X -h "$(hostname -i | cut -d" " -f1)" -U "$POSTGRES_USER" -d "$POSTGRES_DB" -qAt -c "select 1"' </dev/null)"
check "换了 MinIO 账号,原来的文件还读得出" hello "$(get keep.txt)"
check "旧版本只留最近 3 版" 3 "$(find "$D/releases" -mindepth 1 -maxdepth 1 -type d | wc -l)"
check "清掉的版本,镜像一起删了" 0 "$(docker image ls -q --filter "reference=$N-app:latest" | wc -l)"

run 1 bash "$D/rollback.sh"
check "直接回滚被拦下:给出 revert 命令" yes "$(out_has 'migrate revert app   # 执行 1 次')"
check "拦下之后 v2 照常在跑" "v2 v2" "$(running)"
run 0 "${COMPOSE[@]}" stop app idm
run 0 "${COMPOSE[@]}" run --rm --no-deps -T migrate revert app
run 0 bash "$D/rollback.sh"
check "revert 之后能退回 v1" "v1 v1" "$(running)"
check "数据还在" 2 "$(sql 'select count(*) from app.widgets')"
deploy 0 v2
sql "insert into app.widgets values (3, 'after-upgrade')" >/dev/null
run 0 bash "$D/rollback.sh" v1c --restore "$BK/$(last_backup "$BEFORE")"
check "连库一起退:程序是 v1" "v1 v1" "$(running)"
check "连库一起退:升级后写的行没了,新加的列也没了" "2 0" "$(sql "select (select count(*) from app.widgets) || ' ' || (select count(*) from information_schema.columns where table_name = 'widgets' and column_name = 'price')")"

echo "▶ 4. 备份"
put gone.txt bye
run 0 bash "$D/backup.sh"
first="$(last_backup "$DAILY")"
check "文件也备份了" yes "$(exists "$BK/$first/minio/content/keep.txt/xl.meta")"
check "导出用 zstd 压" zstd "$("${COMPOSE[@]}" exec -T pg pg_restore -l <"$BK/$first/db.dump" | sed -n 's/^; *Compression: //p')"
check "备份目录只给 root 进" 700 "$(stat -c %a "$BK")"
check "备份的结果记了一笔" '"scope":"full" "succeeded":true' "$(tail -n 1 "$HR/backups.jsonl" | grep -o '"scope":"[a-z_]*"\|"succeeded":[a-z]*' | tr '\n' ' ' | sed 's/ $//')"
mc 'mc rm -q l/content/gone.txt >/dev/null'
put new.txt new
sleep 1
run 0 bash "$D/backup.sh"
second="$(last_backup "$DAILY")"
check "没变的文件和上一份是同一份(硬链接)" "$(stat -c %i "$BK/$first/minio/content/keep.txt/xl.meta")" "$(stat -c %i "$BK/$second/minio/content/keep.txt/xl.meta")"
check "删掉的文件:新的一份里没有,旧的一份里还在" "no yes" "$(exists "$BK/$second/minio/content/gone.txt") $(exists "$BK/$first/minio/content/gone.txt/xl.meta")"
sleep 1
run 0 bash "$D/backup.sh" --db-only --tag manual
before="$(backups . | tr '\n' ' ')"
run 0 "${COMPOSE[@]}" stop pg
run 1 bash "$D/backup.sh"
run 0 "${COMPOSE[@]}" start pg
check "失败也记,带着原因" '"succeeded":false,"error":"数据库没在跑"}' "$(tail -n 1 "$HR/backups.jsonl" | sed 's/.*"succeeded"/"succeeded"/')"
check "数据库没在跑:备份失败,已有的一份没少,没有半成品" "$before 0" "$(backups . | tr '\n' ' ') $(find "$BK" -maxdepth 1 -name '.partial-*' | wc -l)"
until sql 'select 1' >/dev/null 2>&1; do sleep 0.5; done
sql "create table app.broken (x int)" >/dev/null
sleep 1
run 0 bash "$D/backup.sh"
check "日常备份只留 2 份,最旧的清掉" "$second $(last_backup "$DAILY") " "$(backups "$DAILY" | tr '\n' ' ')"
check "别的类别不受影响" 1 "$(backups '-manual$' | wc -l)"

echo "▶ 5. 破坏 → 恢复"
good="$BK/$(last_backup "$DAILY")"
sql "truncate app.widgets; drop table app.broken; insert into app.outbox (published_at) values (now())" >/dev/null
mc 'mc rm -q l/content/keep.txt >/dev/null'
put late.txt late
touch "$D/data/nats/marker"
"${COMPOSE[@]}" exec -T redis redis-cli set stale 1 >/dev/null </dev/null
cp -a "$good" "$WORK/bad"
printf 'x' | dd of="$WORK/bad/db.dump" bs=1 seek=2000 conv=notrunc status=none
app_before="$(cid app)"
run 1 bash "$D/restore.sh" "$WORK/bad" --yes
check "损坏的备份被拒" yes "$(out_has '校验和不对')"
run 1 bash "$D/restore.sh" "$good"
check "没输入项目名确认:不动" yes "$(out_has '没确认')"
run 1 env RESTORE_JOBS=abc bash "$D/restore.sh" "$good" --yes
check "RESTORE_JOBS 写错了:说清楚,不动" yes "$(out_has 'RESTORE_JOBS 要是正整数')"
check "拒绝之后服务还在跑,没重启过" "$app_before v1 v1" "$(cid app) $(running)"
run 0 env RESTORE_JOBS=2 bash "$D/restore.sh" "$good" --yes
check "库回到备份那一刻" "2 0" "$(sql "select (select count(*) from app.widgets) || ' ' || (select count(*) from app.broken)")"
check "文件回到备份那一刻" "hello new missing" "$(get keep.txt) $(get new.txt) $(get late.txt)"
check "JetStream 清空了" no "$(exists "$D/data/nats/marker")"
check "Redis 清空了" "" "$("${COMPOSE[@]}" exec -T redis redis-cli get stale </dev/null)"
check "最近 7 天发布过的事件改回未发布,更早的不动" "2 1" "$(sql "select count(*) filter (where published_at is null) || ' ' || count(*) filter (where published_at is not null) from app.outbox")"
check "恢复前的旧数据留着" "t yes" "$(sql "select count(*) = 1 from pg_database where datname like '%_before_restore'") $(exists "$D/data/minio.before-restore")"
check "服务起来了" "v1 v1" "$(running)"
check "优化器统计补上了" t "$(sql "select count(*) > 0 from pg_stats where schemaname = 'app' and tablename = 'widgets'")"
run 0 bash "$D/restore.sh" --list
check "能列出备份" yes "$(out_has "$good")"
cp -a "$good" "$WORK/gzip"   # 以前的备份:pg_dump 缺省的 gzip
"${COMPOSE[@]}" exec -T pg sh -c 'exec pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Fc' >"$WORK/gzip/db.dump" </dev/null
rm "$WORK/gzip/SHA256SUMS"
sql "truncate app.widgets" >/dev/null
run 0 env RESTORE_JOBS=1 bash "$D/restore.sh" "$WORK/gzip" --yes --db-only
check "以前 gzip 压的备份照样能恢复(单线程)" "2 v1 v1" "$(sql 'select count(*) from app.widgets') $(running)"
check "没有校验和的备份:提醒没法确认文件没坏" yes "$(out_has '没有 SHA256SUMS')"

echo "▶ 6. 缺镜像的包、起不来的版本"
make_pkg vmissing nosuchtag
app_before="$(cid app)"
deploy 1 vmissing
check "缺镜像:说明缺哪个" yes "$(out_has "本机缺镜像.*$N-app:nosuchtag")"
check "缺镜像:现有服务没动" "$app_before v1c" "$(cid app) $(cat "$D/releases/.current")"
build_images vbad tbad bad 200
make_pkg vbad tbad
deploy 1 vbad
check "迁移在真数据上报错:说明没通过、是哪一条" "yes yes" "$(out_has '迁移没通过') $(out_has 'only_one')"
check "迁移在真数据上报错:现有服务没动" "$app_before v1 v1 v1c no" "$(cid app) $(running) $(cat "$D/releases/.current") $(exists "$D/releases/vbad")"
check "迁移在真数据上报错:库没动,前面那条能过的也没留下" "1 0" "$(sql "select (select count(*) from app._sqlx_migrations) || ' ' || (select count(*) from information_schema.columns where table_name = 'widgets' and column_name = 'price')")"
check "试跑的临时库删干净了" "" "$(rehearsal_left ps -aq)$(rehearsal_left volume ls -q)$(rehearsal_left network ls -q)"
build_images v3 t3 yes 500
make_pkg v3 t3
run 1 env DEPLOY_DIR="$D" DEPLOY_SKIP_REHEARSAL=1 bash "$WORK/pkg-v3/deploy.sh"
check "DEPLOY_SKIP_REHEARSAL=1:不试跑" no "$(out_has '试跑')"
check "首页 500 的版本:部署失败,提示怎么退" yes "$(out_has 'rollback.sh')"
run 0 "${COMPOSE[@]}" run --rm --no-deps -T migrate revert app
run 0 bash "$D/rollback.sh"
check "退回上一个好的版本" "v1 v1" "$(running)"
unrehearsed() { run "$1" env DEPLOY_DIR="$D" DEPLOY_SKIP_REHEARSAL=1 DEPLOY_WAIT_SECONDS=30 bash "$WORK/pkg-$2/deploy.sh"; }
build_images vslow tslow slow 200
make_pkg vslow tslow
app_before="$(cid app)"
for wrong in abc 0 99999999999999999999; do
  run 1 env DEPLOY_DIR="$D" DEPLOY_WAIT_SECONDS="$wrong" bash "$WORK/pkg-vslow/deploy.sh"
  check "DEPLOY_WAIT_SECONDS=$wrong:什么都没动就停下" "yes $app_before" "$(out_has 'DEPLOY_WAIT_SECONDS 要是') $(cid app)"
done
run 0 env DEPLOY_WAIT_SECONDS=abc bash "$D/rollback.sh" --list
# 占着锁,等迁移真的来等它了,再多占 10 秒(最多占 3 分钟)。前面换过密码,这次部署会重建数据库容器,连接断了就重新占
until sql "do \$\$ begin
  lock table app.widgets in access share mode;
  for i in 1..180 loop
    perform pg_stat_clear_snapshot();
    exit when exists (select from pg_stat_activity where wait_event_type = 'Lock' and query like '%alter table widgets%');
    perform pg_sleep(1);
  end loop;
  perform pg_sleep(10);
end \$\$" >/dev/null 2>&1; do sleep 1; done && sql "select count(*) from app.widgets" >"$WORK/waited" &   # 放开之后反过来等迁移
run 0 env DEPLOY_DIR="$D" DEPLOY_SKIP_BACKUP=1 DEPLOY_WAIT_SECONDS=30 DEPLOY_PROGRESS_SECONDS=4 bash "$WORK/pkg-vslow/deploy.sh"
wait
check "迁移比等服务的时限还慢:照样部署成功" "vslow vslow 7" "$(running) $(sql 'select max(price) from app.widgets')"
check "别人在等迁移:等到迁移做完,不叫人去断迁移" "2 0" "$(cat "$WORK/waited") $(grep '在等别人放开锁' "$WORK/out" | grep -vc 'lock table app.widgets')"
check "迁移在等锁:说出在等谁" "yes yes" "$(out_has '在等别人放开锁:pid') $(out_has 'lock table app.widgets in access share mode')"
run 0 "${COMPOSE[@]}" stop app idm
run 0 "${COMPOSE[@]}" run --rm --no-deps -T migrate revert app
run 0 bash "$D/rollback.sh"
check "退回 v1" "v1 v1" "$(running)"
build_images vfail tfail fail 200
(cd "$STACK" && bash scripts/prod/init.sh --rotate db >/dev/null && bash scripts/prod/init.sh --rotate jwt >/dev/null)
make_pkg vfail tfail
unrehearsed 1 vfail
check "一条都没执行就失败:说清楚,app / idm 停着" "yes yes 0" "$(out_has 'only_one') $(out_has '执行了 0 条,还差 1 条。网站现在停着') $("${COMPOSE[@]}" ps -q --status running app idm | wc -l)"
run 0 bash "$D/rollback.sh"
check "同时换了数据库密码和 JWT 密钥,也能一条命令退回去" "v1 v1 v1c" "$(running) $(cat "$D/releases/.current")"
app_pw="$("${COMPOSE[@]}" exec -T app printenv APP_DB_PASSWORD </dev/null)"
check "app 手里的密码连得上库" 1 "$("${COMPOSE[@]}" exec -T -e PGPASSWORD="$app_pw" pg sh -c 'psql -X -h "$(hostname -i | cut -d" " -f1)" -U app -d "$POSTGRES_DB" -qAt -c "select 1"' </dev/null)"
build_images vbad tbad bad 200
make_pkg vbad tbad
unrehearsed 1 vbad
check "做到一半失败:说清楚执行了几条,app / idm 停着" "yes 0" "$(out_has '执行了 1 条,还差 1 条') $("${COMPOSE[@]}" ps -q --status running app idm | wc -l)"
run 0 "${COMPOSE[@]}" run --rm --no-deps -T migrate revert app
run 0 bash "$D/rollback.sh"
check "退掉执行过的那条就能回滚" "v1 v1" "$(running)"
leftover="$("${COMPOSE[@]}" run -d --rm --no-deps --entrypoint sleep migrate 15 2>/dev/null | tail -n 1)"
deploy 0 v1c
check "上次断开的部署留下的迁移还在跑:等它结束再往下走" "yes " "$(out_has '上次的迁移还在跑') $(docker ps -q --filter "id=$leftover")"

echo "▶ 7. 项目钩子:自己的服务、镜像、密钥"
echo 'MEDIA_KEY_SECRET={{random_hex:64}}' >"$HOOKS/project.env.template"
cat >"$HOOKS/compose.project.yml" <<'EOF'
services:
  transcoder:
    image: ${COMPOSE_PROJECT_NAME:-baserust}-transcoder:${TRANSCODER_IMAGE_TAG:-latest}
    pull_policy: never
    restart: unless-stopped
    environment:
      MEDIA_KEY_SECRET: ${MEDIA_KEY_SECRET:?}
    volumes:
      - ./data/media:/media
    depends_on:
      pg: { condition: service_healthy }
EOF
printf '# 转码服务的数据\nmedia cache tmp/part\n' >"$HOOKS/project-data"
(cd "$STACK" && bash scripts/prod/init.sh --add-missing >"$WORK/out")
check "init.sh --add-missing 补上项目的密钥" yes "$(out_has '补上了 1 项:MEDIA_KEY_SECRET')"
docker build -q -t "$N-transcoder:t4" - >/dev/null <<EOF
FROM $NGINX
EOF
make_pkg v4 t1 t4
deploy 0 v4
check "项目服务起来了" running "$(svc_state transcoder)"
check "项目的密钥传进去了" "$(sed -n 's/^MEDIA_KEY_SECRET=//p' "$ENV_PROD")" \
  "$(docker exec "$(docker ps -q --filter "label=com.docker.compose.project=$N" --filter label=com.docker.compose.service=transcoder)" printenv MEDIA_KEY_SECRET)"
check "部署目录、版本目录里都有 compose.project.yml" "yes yes" "$(exists "$D/compose.project.yml") $(exists "$D/releases/v4/compose.project.yml")"
check "打印的 compose 命令带上它" yes "$(out_has 'compose.web.yml -f compose.project.yml ps')"
check "底座的服务照常" "v1 v1" "$(running)"
run 0 bash "$D/rollback.sh"
check "退回没有它的版本(v1c):项目服务撤掉了" "v1c " "$(cat "$D/releases/.current") $(svc_state transcoder)"
check "退回没有它的版本:部署目录里的 compose.project.yml 删掉了" no "$(exists "$D/compose.project.yml")"
check "退回之后底座的服务照常" "v1 v1" "$(running)"
run 0 bash "$D/rollback.sh" v4
check "指名回到 v4:项目服务回来了" running "$(svc_state transcoder)"
media() { cat "$D/data/media/$1" 2>/dev/null || echo missing; }
mkdir -p "$D/data/media/cache" "$D/data/media/tmp/part"
echo one >"$D/data/media/a.txt"; echo x >"$D/data/media/cache/c"; echo x >"$D/data/media/tmp/part/p"
run 0 bash "$D/backup.sh"
media_backup="$BK/$(last_backup "$DAILY")"
check "项目的数据目录也备份了,不用备份的不在里面" "./ ./a.txt ./tmp/" "$(tar -tzf "$media_backup/media.tar.gz" | sort | tr '\n' ' ' | sed 's/ $//')"
echo two >"$D/data/media/a.txt"; echo late >"$D/data/media/late.txt"
run 0 bash "$D/restore.sh" "$media_backup" --yes --db-only
check "只恢复库时不动它" "two late" "$(media a.txt) $(media late.txt)"
run 0 bash "$D/restore.sh" "$media_backup" --yes --files-only
check "跟着文件一起恢复,恢复前的留着" "one missing two" "$(media a.txt) $(media late.txt) $(cat "$D/data/media.before-restore/a.txt")"
check "恢复之后项目服务在跑,看到的是恢复出来的" "running one" "$(svc_state transcoder) $(docker exec "$(docker ps -q --filter "label=com.docker.compose.project=$N" --filter label=com.docker.compose.service=transcoder)" cat /media/a.txt)"

build_images vfail tfail fail 200
make_pkg vfail tfail   # 这一版去掉了项目服务,上一版的还在跑
unrehearsed 1 vfail
check "跑迁移前把上一版的项目服务也停掉" exited "$(svc_state transcoder)"
run 0 bash "$D/rollback.sh"
check "退回去:项目服务也回来了" "v4 running" "$(cat "$D/releases/.current") $(svc_state transcoder)"

echo "▶ 8. 换服务器:导出 → 导入"
cp "$STACK"/scripts/prod/migrate-*.sh "$WORK/"
run 0 env MIGRATE_OUT="$WORK/migrate" bash "$WORK/migrate-export.sh" "$D"
check "导出后服务保持停止(项目服务也停)" " exited" "$(cid app) $(svc_state transcoder)"
mv "$WORK/migrate/$N-data.tar" "$WORK/"
run 0 "${COMPOSE[@]}" up -d --wait --wait-timeout 180
sql "truncate app.widgets" >/dev/null
mc 'mc rm -q l/content/keep.txt >/dev/null'
echo three >"$D/data/media/a.txt"
run 0 bash "$WORK/migrate-import.sh" "$D"
check "导入后数据回来了" "2 hello v1 v1" "$(sql 'select count(*) from app.widgets') $(get keep.txt) $(running)"
check "导入后项目服务也起来了" running "$(svc_state transcoder)"
check "项目的数据目录也搬过来了" one "$(media a.txt)"

echo "▶ 9. 底座后来加的迁移,编号比项目自己的小"
build_images v5 t5 own 200
make_pkg v5 t5
deploy 0 v5
sql "insert into app.orders values (1)" >/dev/null
build_images v6 t6 own+yes 200
make_pkg v6 t6
deploy 0 v6
check "跑的是 v6" "v6 v6 7" "$(running) $(sql 'select max(price) from app.widgets')"
run 1 bash "$D/rollback.sh"
check "回滚被拦下:不给 revert 命令,说清楚为什么" "no yes" "$(out_has 'run --rm --no-deps -T migrate revert') $(out_has '多出来的 app/2 编号比那一版自己的迁移小')"
run 0 bash "$D/rollback.sh" v5 --restore "$BK/$(last_backup "$BEFORE")"
check "连库一起退:项目自己的表和数据都在" "v5 v5 1" "$(running) $(sql 'select count(*) from app.orders')"

echo
if [ "$fails" -gt 0 ]; then echo "❌ $fails 项不通过"; exit 1; fi
echo "✅ 全部通过"
