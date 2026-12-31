#!/usr/bin/env bash
# deploy.sh / backup.sh / restore.sh / rollback.sh / host-report.sh 共用的函数。只被 source,不单独执行;调用方已 set -euo pipefail。
# 部署时和那几个脚本一起装到部署目录。除 die / step / env_of 外,都要先在部署目录里调 load_project。

die() { echo "❌ $*" >&2; exit 1; }
step() { echo; echo "▶ $*"; }

# 取 .env 里的值,和 compose 读到的一致:去掉回车(Windows 上手改过)、不带引号时的行内注释和尾部空白、成对的引号。
env_of() { # $1=键 $2=文件(缺省 .env)
  sed -n "s/^$1=//p" "${2:-.env}" | tail -n 1 | tr -d '\r' \
    | sed -e '/^["'\'']/!s/[[:space:]]\{1,\}#.*$//' -e 's/[[:space:]]*$//' -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/"
}

need_root_and_docker() {
  [ "$(id -u)" -eq 0 ] || die "要用 root 执行"
  docker info >/dev/null 2>&1 || die "用不了 docker:docker 服务在跑吗?"
}

# 项目钩子:派生项目自己的 compose 叠加层(自己的服务、镜像,见 scripts/prod/README.md「项目钩子」)。底座没有这个文件;
# 部署目录里有它,compose 命令就多叠一层。哪一版有、哪一版没有,随那一版的配置走(见 copy_release)。
PROJECT_COMPOSE=compose.project.yml
PROJECT_DATA=project-data

# 某个配置目录的 compose 文件参数(-f …)。$1=目录(缺省当前目录;是当前目录时写相对路径)
compose_files() {
  local d="${1:-.}" p=
  [ "$d" = . ] || p="$d/"
  printf '%s\n' -f "${p}docker-compose.prod.yml" -f "${p}compose.web.yml"
  [ ! -f "$d/$PROJECT_COMPOSE" ] || printf '%s\n' -f "$p$PROJECT_COMPOSE"
}

# 当前目录是部署目录:设 NAME(compose 项目名)、COMPOSE(命令)、COMPOSE_HINT(打印给人照抄的写法)。
load_project() {
  local f files
  for f in .env docker-compose.prod.yml compose.web.yml; do [ -f "$f" ] || die "$PWD 不是部署目录(缺 $f)"; done
  NAME="$(env_of COMPOSE_PROJECT_NAME)"
  [ -n "$NAME" ] || die "$PWD/.env 里没有 COMPOSE_PROJECT_NAME"
  mapfile -t files < <(compose_files)
  COMPOSE=(docker compose -p "$NAME" "${files[@]}")
  COMPOSE_HINT="docker compose -p $NAME ${files[*]}"
}

# 项目钩子加的服务(compose.project.yml 里新加的,不含它改写的底座服务),每行一个;没有这个文件时什么都不输出。
# 恢复、迁移导出时和 app / idm 一起停:它们可能也在写库、写文件。
project_services() {
  [ -f "$PROJECT_COMPOSE" ] || return 0
  comm -13 <(docker compose -p "$NAME" -f docker-compose.prod.yml -f compose.web.yml config --services | sort) \
           <("${COMPOSE[@]}" config --services | sort)
}

# 项目钩子 project-data 里列的数据目录(data/ 下的),每行「目录 不用备份的路径...」;没有这个文件时什么都不输出。
project_data() { [ ! -f "$PROJECT_DATA" ] || sed -e 's/#.*//' -e 's/\r$//' "$PROJECT_DATA" | awk 'NF'; }

# 把 $1(.env)里的 {{server_ip}} 换成这台服务器出网网卡的 IPv4 地址。要绑一个对外的地址、又不能绑 0.0.0.0 的服务用
# (比如 53 端口:系统自带的 systemd-resolved 占着 127.0.0.53)。云主机的公网 IP 不在网卡上,填的是内网地址,公网流量由云平台转进来。
fill_server_ip() {
  local addr
  grep -q '^[A-Za-z_].*{{server_ip}}' "$1" || return 0
  addr="$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -n 1)"
  [ -n "$addr" ] || die "认不出这台服务器的网卡地址:在本机 .env.prod 里把 {{server_ip}} 换成它的 IPv4 地址,重新打包"
  sed -i "/^#/!s/{{server_ip}}/$addr/g" "$1"
  echo "  这台服务器的地址:$addr($(sed -n "s/^\([A-Za-z_][A-Za-z0-9_]*\)=.*$addr.*/\1/p" "$1" | tr '\n' ' ' | sed 's/ $//'))"
}

start_pg() {
  "${COMPOSE[@]}" up -d --wait --wait-timeout 120 pg || { "${COMPOSE[@]}" logs --tail=50 pg; die "数据库起不来"; }
  # 空库第一次启动,镜像先起一个只听 unix socket 的临时实例跑建库脚本,健康检查那时就通了,随后它会重启。
  # 等听 TCP 的真正那个,否则后面的 SQL 会撞上重启。
  local _
  for _ in $(seq 120); do
    "${COMPOSE[@]}" exec -T pg pg_isready -q -h 127.0.0.1 </dev/null 2>/dev/null && return 0
    sleep 1
  done
  "${COMPOSE[@]}" logs --tail=50 pg; die "数据库起不来"
}

# 恢复导出文件时同时跑几路:一半的核(网站还在跑),最多 4 路,再多不会更快。RESTORE_JOBS=<几路> 自己定。
restore_jobs() {
  local jobs="${RESTORE_JOBS:-}" half=$(($(nproc) / 2))
  [ -n "$jobs" ] || jobs=$((half < 1 ? 1 : half > 4 ? 4 : half))
  [[ "$jobs" =~ ^[1-9][0-9]*$ ]] || die "RESTORE_JOBS 要是正整数:$jobs"
  echo "$jobs"
}

# 以超级用户跑标准输入里的 SQL,每行一条结果,出错即停。$1=库名(缺省 POSTGRES_DB)
# shellcheck disable=SC2120  # 参数由 restore.sh 传
pg_sql() {
  "${COMPOSE[@]}" exec -T pg sh -c \
    'exec psql -X -q -At -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "${1:-$POSTGRES_DB}" -v idm="${IDM_DB_USER:-idm}"' sh "$@"
}

# 每张业务表的精确行数,每行「schema.表|行数」。备份时记下、恢复后逐表核对。
# shellcheck disable=SC2034  # backup.sh / restore.sh 用
COUNT_TABLES_SQL="
select format('select %L, count(*) from %I.%I', table_schema || '.' || table_name, table_schema, table_name)
from information_schema.tables
where table_type = 'BASE TABLE' and table_schema not in ('pg_catalog', 'information_schema')
order by 1 \\gexec"

# ── 给后台监控页的记录 ─────────────────────────────────
# 应用只读地挂着这个目录(HOST_REPORT_DIR):host.json 由 host-report.sh 每分钟写一份,备份、发版的结果在这里各记一行。
# 里面没有密码;脚本的 umask 是 077,而容器里的应用不是 root,所以要另外放开读权限。
HOST_REPORT=data/host-report
prepare_host_report() { mkdir -p "$HOST_REPORT"; chmod 755 "$HOST_REPORT"; }

utc() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ; }   # $1=时间戳

# 转成 JSON 字符串(带引号);换行和控制字符换成空格,最多 300 个字。
json_string() { printf '%s' "$1" | tr '\000-\037' ' ' | cut -c1-300 | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/^/"/' -e 's/$/"/'; }

# 往记录里加一行,只留最近 200 行。记不上不影响正事。$1=文件名 $2=一行 JSON
record_event() {
  local file="$HOST_REPORT/$1"
  { prepare_host_report && { tail -n 199 "$file" 2>/dev/null || true; echo "$2"; } >"$file.new" && chmod 644 "$file.new" && mv "$file.new" "$file"; } \
    || echo "  ⚠️ 没能记进 $file(后台监控页会少这一条)" >&2
}
record_release() { # $1=release | rollback
  record_event releases.jsonl "{\"at\":\"$(utc "$(date +%s)")\",\"kind\":\"$1\",\"label\":$(json_string "$(sed -n 's/^stack: \([^ ]*\).*/\1/p' VERSION)")}"
}

backup_directory() { local dir="${BACKUP_DIR:-$(env_of BACKUP_DIR)}"; echo "${dir:-/opt/$NAME-backup}"; }
backup_schedule() { local at; at="$(env_of BACKUP_TIME)"; echo "${at:-03:30}"; }   # HH:MM,或者 off

# ── 版本目录 ───────────────────────────────────────────
# releases/<包名>/ 存每一版的配置(compose、.env、nginx、密钥、建库脚本、VERSION,不含镜像);compose 里自家镜像的 tag 是
# 那一版的指纹,所以换回一份配置就是换回一版程序。.current 记当前是哪一版;目录里有 .deployed 的是部署成功过的。
RELEASES=releases
KEEP_RELEASES="${DEPLOY_KEEP_RELEASES:-3}"   # 连当前这版在内留几版
RELEASE_FILES=(docker-compose.prod.yml compose.web.yml nginx.conf VERSION .env seed.prod.toml)
# 可有可无的(项目钩子):这一版有就带上,没有就删掉目标里的 —— 退回没有它的版本时,部署目录里不能留着新版本的那份。
OPTIONAL_RELEASE_FILES=("$PROJECT_COMPOSE" "$PROJECT_DATA")

# 把一套配置从 $1 复制到 $2(部署包 → 版本目录、版本目录 → 部署目录)。
copy_release() {
  local f
  mkdir -p "$2/keys" "$2/scripts/initdb"
  for f in "${RELEASE_FILES[@]}"; do cp "$1/$f" "$2/$f"; done
  for f in "${OPTIONAL_RELEASE_FILES[@]}"; do
    if [ -f "$1/$f" ]; then cp "$1/$f" "$2/$f"; else rm -f "$2/$f"; fi
  done
  cp "$1/keys/prod-ed25519.pem" "$1/keys/prod-ed25519.pub.pem" "$2/keys/"
  # 不能删了目录重建:pg 容器挂载的是这个目录本身,删掉后容器里看到的是已删除的旧目录(空的)。只换里面的文件。
  find "$2/scripts/initdb" -mindepth 1 -delete
  cp -R "$1/scripts/initdb/." "$2/scripts/initdb/"
  chmod 600 "$2/.env" "$2/seed.prod.toml" "$2/keys/prod-ed25519.pem"
}

# 把 releases/$1 装成当前版本。
install_release() {
  copy_release "$RELEASES/$1" .
  echo "$1" >"$RELEASES/.current"
  mkdir -p data/postgres data/minio data/nats data/redis
  prepare_host_report
  project_data | while read -r dir _; do mkdir -p "data/$dir"; done
  # app / idm 容器以 uid 10001 运行:私钥和超管账号文件只给它读,公钥谁都能读。
  chown 10001:10001 keys/prod-ed25519.pem seed.prod.toml
  chmod 644 keys/prod-ed25519.pub.pem nginx.conf
  chmod -R a+rX scripts/initdb   # pg 容器的 initdb 要读
  # 要可执行:不可执行的 .sh 会被 initdb 入口 source 进它自己的 shell(set -eu 会带进去),可执行的才单独跑。
  chmod a+x scripts/initdb/*.sh
  load_project
}

current_release() { cat "$RELEASES/.current" 2>/dev/null || true; }

# 部署成功过的版本,新的在前。
good_releases() {
  local d
  for d in "$RELEASES"/*/; do
    if [ -e "$d.deployed" ]; then echo "$(stat -c %Y "$d.deployed") $(basename "$d")"; fi
  done | sort -rn | cut -d' ' -f2-
}

# 某一版的 compose 用到的全部镜像。$1=配置目录
release_images() {
  local files
  mapfile -t files < <(compose_files "$1")
  docker compose -p "$NAME" --project-directory "$1" "${files[@]}" config --images | sort -u
}

# 镜像都在本机才动手:缺一个就停在这里,不等到换了一半才发现,也不去连 Docker Hub。$1=配置目录 $2=缺了怎么办
require_images() {
  local images img missing=()
  images="$(release_images "$1")" || die "compose 配置解析失败($1)"
  for img in $images; do docker image inspect "$img" >/dev/null 2>&1 || missing+=("$img"); done
  [ "${#missing[@]}" -eq 0 ] || die "本机缺镜像:${missing[*]}
   $2"
}

# 部署成功后的收尾:记下这一版可用,多出来的旧版本连同它们的自家镜像一起删掉。
# 只按名字删本项目的镜像,不用 docker image prune(那是全机范围的,会清掉同机别的项目的镜像)。
# 自家镜像 = 底座的 app / migrate / web,加上各版 compose 里以「项目名-」开头的(项目钩子的镜像,如 <项目名>-transcoder)。
# 第三方镜像不删:同机别的项目可能在用。
finish_release() {
  local cur keep name repo img used repos
  cur="$(current_release)"
  # 删目录之前先记下各版用到的自家镜像:要清掉的那几版里可能有现在已经不用的项目镜像
  repos="$(for name in "$RELEASES"/*/; do release_images "${name%/}" 2>/dev/null || true; done \
    | sed -n "s#^\($NAME-[a-z0-9-]*\):.*#\1#p"; printf '%s\n' "$NAME-app" "$NAME-migrate" "$NAME-web")"
  touch "$RELEASES/$cur/.deployed"
  # 没部署成功过的(中途失败的包)不占名额,直接清掉
  keep=" $cur $({ good_releases | grep -vxF "$cur" || true; } | awk -v n="$((KEEP_RELEASES - 1))" 'NR <= n' | tr '\n' ' ') "
  for name in "$RELEASES"/*/; do
    name="$(basename "$name")"
    case "$keep" in *" $name "*) ;; *) rm -rf "${RELEASES:?}/$name" ;; esac
  done
  used="$(for name in $keep; do release_images "$RELEASES/$name"; done)" || return 0
  for repo in $(sort -u <<<"$repos"); do
    docker image ls --format '{{.Repository}}:{{.Tag}}' "$repo" | while read -r img; do
      grep -qxF "$img" <<<"$used" || docker image rm "$img" >/dev/null 2>&1 || true
    done
  done
}

# ── 迁移 ───────────────────────────────────────────────
# 某一版的 migrate 镜像。$1=配置目录
migrate_image() { release_images "$1" | grep "^$NAME-migrate:"; }

# 某个 migrate 镜像里有哪些迁移(migrations/<schema>/<编号>_*.up.sql),每行「<schema> <编号>」。$1=镜像
known_migrations() {
  docker run --rm --network none --entrypoint sh "$1" -c 'cd migrations && ls -d */*.up.sql' \
    | sed -E 's#^([^/]+)/0*([0-9]+)_.*#\1 \2#' | sort -u
}

# 库里已经执行过的(各 schema 的 _sqlx_migrations),写法同上,编号从大到小;还没建表的 schema 什么都不输出。$1=schema
applied_migrations() {
  local role
  role="$(env_of "$(tr '[:lower:]' '[:upper:]' <<<"$1")_DB_USER")"; role="${role:-$1}"
  echo "select format('select %L || version from %I._sqlx_migrations order by version desc', '$1 ', '$role') where to_regclass(format('%I._sqlx_migrations', '$role')) is not null \\gexec" | pg_sql
}

# 上次部署跑到一半断开的话(SSH 断了、按了 Ctrl-C),它的迁移容器可能还在跑:等它结束,别在它跑到一半时备份、再起一个。
wait_for_running_migration() {
  local id
  for id in $(docker ps -q --filter "label=com.docker.compose.project=$NAME" --filter label=com.docker.compose.service=migrate); do
    echo "  上次的迁移还在跑,等它结束(看进度:docker logs -f $id)"
    docker wait "$id" >/dev/null 2>&1 || true
  done
}

# 可能在写库的容器(id):app、idm,和底座以外的(项目钩子的服务,包括上一版有、这一版已经去掉的)。
database_writers() {
  local others id service
  others="$(docker compose -p "$NAME" -f docker-compose.prod.yml -f compose.web.yml config --services | grep -vxE 'app|idm')"
  docker ps --filter "label=com.docker.compose.project=$NAME" --filter label=com.docker.compose.oneoff=False \
    --format '{{.ID}} {{.Label "com.docker.compose.service"}}' | while read -r id service; do
    grep -qxF "$service" <<<"$others" || echo "$id"
  done
}

# 迁移跑着的时候隔一会儿说一声;有人占着锁(开着的 psql、正在导出的备份)就说出是谁 —— 迁移会一直等,不说的话看着像卡死了。
# 只看迁移自己在等谁(按迁移容器的地址认):反过来别人在等迁移时(正好赶上每日备份),不能叫人去断迁移。
report_migration_progress() {
  local started=$SECONDS migration
  while sleep "${DEPLOY_PROGRESS_SECONDS:-60}" >/dev/null 2>&1 && kill -0 $$ 2>/dev/null; do
    echo "  … 迁移跑了 $((SECONDS - started)) 秒"
    migration="$(docker ps -q --filter "label=com.docker.compose.project=$NAME" --filter label=com.docker.compose.service=migrate \
      | xargs -r docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' 2>/dev/null | xargs || true)"
    [[ "$migration" =~ ^[0-9.\ ]+$ ]] || continue
    { echo "\\set migration '$migration'"; cat <<'SQL'; } | pg_sql 2>/dev/null || true
select format('    在等别人放开锁:pid %s(%s,%s 起的事务)%s。确认能断就执行 select pg_terminate_backend(%s)', holder.pid,
              coalesce(nullif(holder.application_name, ''), holder.usename), to_char(holder.xact_start, 'HH24:MI:SS'),
              left(regexp_replace(holder.query, '\s+', ' ', 'g'), 80), holder.pid)
from pg_stat_activity waiting
cross join lateral unnest(pg_blocking_pids(waiting.pid)) as blocker (pid)
join pg_stat_activity holder on holder.pid = blocker.pid
where waiting.datname = current_database() and waiting.client_addr = any (string_to_array(:'migration', ' ')::inet[]);
SQL
  done
}

# 有没执行过的迁移就先停掉写库的服务、单独跑完,再起服务。没有就什么都不做,不多停。
#
# 不留给后面的 up 去跑:它等几分钟就算失败,而数据多时光建索引就可能超过。超时之后迁移自己会接着跑完,可等着它的 app、nginx
# 没人再启动,网站就一直停着。要停写库的服务:迁移一条一条提交,跑到一半时的结构新旧两版都认不得。
#
# 失败时不去把旧容器起回来:这时新的配置、密钥、数据库密码都已经装上了,旧容器连不上库,或者内存里是一份、文件是另一份。
# 停着、说清楚,由 rollback.sh 整套换回去。
run_pending_migrations() {
  local image known schema applied now writers interrupted='' progress left
  wait_for_running_migration
  image="$(migrate_image .)" || die "这一版的 compose 里没有 migrate 镜像"
  known="$(known_migrations "$image")" || die "读不出这一版的迁移列表"
  all_applied() { for schema in $(cut -d' ' -f1 <<<"$known" | sort -u); do applied_migrations "$schema" || exit 1; done | sort; }
  pending() { comm -23 <(echo "$known") <(echo "$1"); }   # $1=已经执行过的
  applied="$(all_applied)" || die "读不出已执行的迁移"
  [ -n "$(pending "$applied")" ] || return 0

  writers="$(database_writers)" || die "看不出哪些服务在跑"
  trap 'interrupted=1' INT   # 按了 Ctrl-C 也走到下面把话说清楚
  if [ -z "$writers" ]; then
    step "跑 $(pending "$applied" | wc -l) 条新迁移(别断开)"
  else
    step "跑 $(pending "$applied" | wc -l) 条新迁移(写库的服务先停掉,网站从现在起不能访问;数据多时要几分钟,别断开)"
    # shellcheck disable=SC2086  # 容器 id 不含空白
    docker stop $writers >/dev/null || die "停服务时出错或者被打断了,网站可能已经停了。迁移还没开始:重新执行一次刚才的命令,会接着往下走。${START_FAILED_HINT:-}"
  fi
  report_migration_progress &
  progress=$!
  if "${COMPOSE[@]}" run --rm --no-deps -T migrate 2>&1 | sed 's/^/  /'; then left=0; else left=1; fi
  kill "$progress" 2>/dev/null || true
  wait "$progress" 2>/dev/null || true
  trap - INT
  [ "$left" != 0 ] || return 0

  wait_for_running_migration
  now="$(all_applied)" || die "迁移没跑完,也读不出执行了几条。网站现在停着。${START_FAILED_HINT:-}"
  left="$(pending "$now")"
  [ -n "$left" ] || return 0   # 中断的只是这一头,容器自己跑完了
  left="执行了 $(comm -13 <(echo "$applied") <(echo "$now") | wc -l) 条,还差 $(wc -l <<<"$left") 条"
  if [ -n "$interrupted" ]; then
    die "迁移被中断了:$left。网站现在停着。重新执行一次刚才的命令,会从没执行的那条接着跑。${START_FAILED_HINT:-}"
  fi
  die "迁移失败(上面是报错):$left。网站现在停着。修好迁移重新打包部署,会从没执行的那条接着跑。${START_FAILED_HINT:-}"
}

# ── 起服务 ─────────────────────────────────────────────
# 库是不是多租户之前的结构(idm 里有账号表、还没有成员关系表)。看结构,不看 search 读模型是不是空的 ——
# 服务一起来投影器就会往成员索引写行(有人注册、seed 加成员),「空表」判据就失效了。
REBUILD_MARK=.pending-rebuild-search
is_single_tenant_db() {
  [ "$(pg_sql <<'SQL'
select to_regclass(format('%I.users', :'idm')) is not null
   and to_regclass(format('%I.tenant_members', :'idm')) is null;
SQL
  )" = t ]
}

# 从多租户之前的版本升级:先停 app / idm 并留标记。
#   - 迁移(开 RLS、改属主)期间旧版本还在服务的话,读到空、写入被拒,还会注册出没有组织成员关系的账号
#     (旧版本不建成员关系,回填之后也补不上)。后面的 up 会把它们以新版本拉起来。
#   - 标记让服务起来后跑一次 rebuild_search,成功才删;中途失败标记留着,下次部署接着回填(那时库已经是新结构,
#     靠结构判断不出来了)。
stop_if_single_tenant() {
  is_single_tenant_db || return 0
  echo "  从多租户之前的版本升级:先停 app / idm(迁移完成、新版本起来之前不对外服务),部署完回填 search 读模型"
  : >"$REBUILD_MARK"
  "${COMPOSE[@]}" stop app idm || die "停 app / idm 失败"
}

# 迁移之前把数据库账号对齐到 .env(.env 是密码的唯一来源)。可重复执行。
prepare_roles() {
  # 脚本从标准输入喂进去,不依赖 pg 容器里的挂载(升级时挂载可能还是旧内容)。
  # 00:各 schema 的 role。initdb 只在空卷首次启动时跑;老卷上后来新加的 schema(如 ops)靠这一步补上。
  "${COMPOSE[@]}" exec -T pg bash -s < scripts/initdb/00-roles-schemas.sh 2>&1 \
    | { grep -Ev '^(NOTICE|ALTER ROLE|CREATE SCHEMA)' || true; } | sed 's/^/  /' || die "补齐 role 失败"
  # 10:多租户账号拆分(**必须在迁移之前**):app / content / search 各拆成 owner(迁移、拥有表)/ 运行时(只有 DML,
  # 受 RLS 约束)/ system(BYPASSRLS)。老库里表归运行时账号,这里转给 owner;数据不动。
  "${COMPOSE[@]}" exec -T pg bash -s < scripts/initdb/10-tenancy-roles.sh 2>&1 \
    | { grep -Ev '^(NOTICE|BEGIN|COMMIT|ALTER |CREATE (SCHEMA|ROLE|TABLE)|GRANT|REVOKE)' || true; } | sed 's/^/  /' || die "拆分数据库账号失败"
  # 超级用户的密码:postgres 镜像只在建库时设它,之后改了 .env 不会生效(容器内走本地 trust,看不出来)。
  "${COMPOSE[@]}" exec -T pg sh -c \
    'psql -X -q -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" -v pw="$POSTGRES_PASSWORD"' <<'SQL' || die "重设数据库超级用户密码失败"
select format('alter role %I with password %L', current_user, :'pw') where :'pw' <> '' \gexec
SQL
}

# 单文件挂载的配置(nginx.conf、密钥、超管账号):内容变了 compose 看不出来,不会重建容器、新配置就不生效。
# 所以自己记下上次部署成功时的指纹,变了就重建用到它的服务。
MOUNT_STAMP=.deployed-mounts.sha256
mount_stamps() {
  echo "nginx $(sha256sum <nginx.conf | cut -d' ' -f1)"
  echo "app $(sha256sum <keys/prod-ed25519.pub.pem | cut -d' ' -f1)"
  echo "idm $(cat keys/prod-ed25519.pem keys/prod-ed25519.pub.pem seed.prod.toml | sha256sum | cut -d' ' -f1)"
}

# 等多久算起不来(秒)。迁移不算在里面,它单独跑。
WAIT_SECONDS="${DEPLOY_WAIT_SECONDS:-300}"
# 部署、恢复、回滚开头就查:等迁移跑完才发现写错,网站已经停了。
check_wait_seconds() { [[ "$WAIT_SECONDS" =~ ^[1-9][0-9]{0,4}$ ]] || die "DEPLOY_WAIT_SECONDS 要是 1 到 99999 的整数:$WAIT_SECONDS"; }
up_or_die() {
  "${COMPOSE[@]}" up -d --remove-orphans --wait --wait-timeout "$WAIT_SECONDS" "$@" && return 0
  "${COMPOSE[@]}" ps -a
  # shellcheck disable=SC2046  # 服务名不含空白
  "${COMPOSE[@]}" logs --tail=80 migrate app idm web nginx $(project_services 2>/dev/null) || true
  die "启动失败(上面是状态和日志)${START_FAILED_HINT:-}"
}

# 起整栈:先跑完新迁移,再起服务、等健康检查(up 里还会跑一遍 migrate,没有新的,一两秒),回填读模型,最后经网关真的请求一遍。
start_stack() {
  local svc id stamps changed=() recreate=()
  declare -A before
  stamps="$(mount_stamps)"
  for svc in nginx app idm; do
    grep -qxF "$(grep "^$svc " <<<"$stamps")" "$MOUNT_STAMP" 2>/dev/null || changed+=("$svc")
    before[$svc]="$("${COMPOSE[@]}" ps -aq "$svc" 2>/dev/null || true)"
  done
  id="${before[nginx]}"
  # nginx 部署前就起不来(挂载指着已经不在的旧文件之类)时,up 只会把同一个容器再拉起来,要重建。正常停掉的(exited)不用
  case "$([ -z "$id" ] || docker inspect -f '{{.State.Status}}' "$id" 2>/dev/null)" in ""|running|exited) ;; *) changed+=(nginx) ;; esac

  run_pending_migrations
  step "启动全部服务,等健康检查"
  up_or_die
  # up 已经重建过的(镜像、环境变量也变了)挂的就是新内容,不用再来一次
  for svc in $(printf '%s\n' ${changed[@]+"${changed[@]}"} | sort -u); do
    id="${before[$svc]}"
    if [ -n "$id" ] && [ "$("${COMPOSE[@]}" ps -aq "$svc")" = "$id" ]; then recreate+=("$svc"); fi
  done
  if [ "${#recreate[@]}" -gt 0 ]; then
    echo "  重建 ${recreate[*]}(挂载的配置有变化,或之前没在跑)"
    up_or_die --force-recreate --no-deps "${recreate[@]}"
  fi
  rebuild_search_if_needed
  check_gateway
  purge_cdn
  echo "$stamps" >"$MOUNT_STAMP"
}

# 从多租户之前的版本升级时,search 迁移 0003 建出的租户成员索引是空的(账号目录也只有旧投影的内容),投影器只处理
# 之后的新事件:要用 rebuild_search 从 idm + profile 的当前状态全量回填一次(幂等;投影漂移时也可以手动跑)。
# 用 docker-compose.prod.yml 里专门的一次性服务 rebuild-search(同一镜像):它单独拿 idm / app / search 三个库的
# 地址和账号。不能借 app 服务的环境跑 —— 常驻的 app 容器里没有 idm、search 的密码(最小权限)。
rebuild_search_if_needed() {
  step "search 读模型"
  if [ ! -e "$REBUILD_MARK" ] && [ "${DEPLOY_REBUILD_SEARCH:-}" != 1 ]; then
    echo "  不需要回填,跳过(要强制回填:DEPLOY_REBUILD_SEARCH=1)"
    return 0
  fi
  echo "  回填账号目录 / 成员索引(rebuild_search)"
  "${COMPOSE[@]}" run --rm --no-deps -T rebuild-search 2>&1 | sed 's/^/  /' \
    || die "rebuild_search 失败(服务已启动,但后台成员列表 / 账号列表可能缺人)。排查后重新部署会自动再跑;
  也可以在 $PWD 手动跑(成功后删掉 $PWD/$REBUILD_MARK):
  $COMPOSE_HINT run --rm --no-deps -T rebuild-search"
  rm -f "$REBUILD_MARK"
}

# 健康检查各看各的容器;这里从 nginx 往里走一遍整条链路(app、idm、前端),上游不通、分流配错都在这里露馅。
check_gateway() {
  local path code i
  step "经网关请求一遍"
  for path in /health / /api/v1/frontend/auth/me; do
    for i in 1 2 3 4 5 6 7 8 9 10; do
      code="$("${COMPOSE[@]}" exec -T nginx curl -s -o /dev/null -m 10 -w '%{http_code}' "http://127.0.0.1$path" </dev/null || true)"
      case "$path $code" in
        "/api/"*" 401") break ;;                       # 没登录:idm 应答了
        "/api/"*) ;;
        *" 2"??|*" 3"??) break ;;
      esac
      code=
      [ "$i" = 10 ] || sleep 1
    done
    if [ -z "$code" ]; then
      "${COMPOSE[@]}" logs --tail=40 nginx app idm web || true
      die "经 nginx 请求 $path 不通(容器都报健康,但链路不通):看上面的日志${START_FAILED_HINT:-}"
    fi
    echo "  ✓ $path → $code"
  done
}

# 部署后清一次 CDN 里的公开页面:旧页面引用的 JS 文件在新版本里已经没了。放在链路验过之后 —— 早清的话,源站重启那几秒
# CDN 手里就没有能兜底的旧页面。app 容器里配了 CDN_PURGE_TAG(项目钩子给)和 Cloudflare 凭据才清;清不掉只提醒,
# 缓存自己会过期。凭据从 curl 的标准输入给,不出现在进程列表里。
purge_cdn() {
  "${COMPOSE[@]}" exec -T app sh -c '[ -n "${CDN_PURGE_TAG:-}" ] && [ -n "${CLOUDFLARE_ZONE_ID:-}" ] && [ -n "${CLOUDFLARE_API_TOKEN:-}" ]' </dev/null 2>/dev/null || return 0
  step "清 CDN 里的公开页面"
  if "${COMPOSE[@]}" exec -T app sh -c '
    printf "header = \"Authorization: Bearer %s\"\n" "$CLOUDFLARE_API_TOKEN" | curl -fsS -K - -o /dev/null -m 15 --retry 3 --retry-all-errors \
      -H "Content-Type: application/json" -d "{\"tags\":[\"$CDN_PURGE_TAG\"]}" \
      "https://api.cloudflare.com/client/v4/zones/$CLOUDFLARE_ZONE_ID/purge_cache"' </dev/null; then
    echo "  ✓ 已清"
  else
    echo "  ⚠️ 没清成,旧页面最多再留两分钟" >&2
  fi
}

# ── Redis ──────────────────────────────────────────────
# 库换成另一个时间点之后,Redis 里的缓存、计数对不上了:清空,由程序重新取。已发出的短信验证码一起作废(重发就行)。
# 要在写 Redis 的服务都停掉之后调,否则清空之后又会写进旧数据。
reset_redis() {
  "${COMPOSE[@]}" stop redis || die "停 redis 失败"
  mkdir -p data/redis
  find data/redis -mindepth 1 -delete
}

# ── JetStream ──────────────────────────────────────────
# 库换成另一个时间点之后,NATS 里的 JetStream 数据必须作废:里面还有「那个时间点之后」的事件,会被投影器写进读模型;
# 而发件箱(outbox 表)的编号退回去重新分配,和那些事件的编号撞在一起。
# 它不用备份,能从库里重建:发件箱的行发布后只盖 published_at,再留 7 天才清理,和流的保留时长一样 —— 流里有的,
# 备份的发件箱里都有。清空之后把最近 7 天发布过的行改回「没发布」(没发布的不会被清理),relay 会按原顺序重发一遍;底座的消费者都按编号去重,重复收到没有副作用。
# 这样「已发布、下游还没消费」的事件也不会丢。项目自己加的消费者同样要能重复收(JetStream 本来就是至少一次)。
reset_jetstream() {
  "${COMPOSE[@]}" stop nats || die "停 nats 失败"
  mkdir -p data/nats
  find data/nats -mindepth 1 -delete
  pg_sql <<'SQL' || die "重置发件箱失败"
select format('update %1$I.outbox set published_at = null where published_at > (select max(greatest(created_at, published_at)) from %1$I.outbox) - interval ''7 days''', table_schema)
from information_schema.columns where table_name = 'outbox' and column_name = 'published_at' \gexec
SQL
}
