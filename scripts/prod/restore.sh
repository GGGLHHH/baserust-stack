#!/usr/bin/env bash
# 从备份恢复(backup.sh 的备份目录,或 migrate-export.sh 导出的数据包解开后的目录)。在部署目录里执行。
#
#   bash restore.sh --list                  列出本机的备份
#   bash restore.sh <备份目录>               库 + 文件 + 项目数据(备份里没有的就不动)
#   bash restore.sh <备份目录> --db-only     只恢复库
#   bash restore.sh <备份目录> --files-only  只恢复文件和项目数据
#   --yes                                   不问,直接做(脚本里用)
#   --release <版本名>                       换数据的同时把程序换成 releases/ 下的那一版(rollback.sh --restore 用)
#   RESTORE_JOBS=<几路>                     恢复库时同时跑几路,缺省一半的核、最多 4;1 = 单线程、不另起容器
#
# 顺序:校验备份 → 恢复到一个临时库、逐表核对行数、补上优化器统计,文件复制到临时目录(这时服务还在跑,任何一步不对都停下,现有数据没动)
# → 停 app 等 → 换上恢复出来的库和文件 → 清空 JetStream、让发件箱重发 → 启动、等健康检查、经网关请求一遍。
# 原来的库改名成 <库名>_before_restore、原来的文件留在 data/minio.before-restore(项目钩子 project-data 里的目录同样是 data/<目录>.before-restore),确认没问题后自己删(最后会打印命令)。
# 备份比现在的程序旧:启动时会自动跑迁移补上。备份比程序新:启动会失败,先部署备份时的那一版(备份里的 VERSION)。
[ -n "${BASH_VERSION:-}" ] || exec bash "$0" "$@"
set -euo pipefail
umask 077

cd "$(dirname "${BASH_SOURCE[0]}")"
# shellcheck source=scripts/prod/lib.sh
. ./lib.sh

SRC=; DB=1; FILES=1; YES=; LIST=; RELEASE=
while [ $# -gt 0 ]; do
  case "$1" in
    --list) LIST=1; shift ;;
    --db-only) FILES=; shift ;;
    --files-only) DB=; shift ;;
    --yes) YES=1; shift ;;
    --release) RELEASE="${2:?--release 后面要跟版本名}"; shift 2 ;;
    -h|--help) awk 'NR > 1 && !/^#/ { exit } NR > 1 { sub(/^# ?/, ""); print }' "$0"; exit 0 ;;
    -*) die "不认识的参数 $1(用 --help 看用法)" ;;
    *) [ -z "$SRC" ] || die "只能给一个备份目录"; SRC="$1"; shift ;;
  esac
done
need_root_and_docker
load_project

if [ -n "$LIST" ]; then
  dest="$(env_of BACKUP_DIR)"; dest="${dest:-/opt/$NAME-backup}"
  for d in "$dest"/[0-9]*/; do
    [ -f "$d/db.dump" ] || continue
    what="库"; [ ! -d "$d/minio" ] || what="库 + 文件"
    echo "${d%/}  $what  $(sed -n 's/^package: //p' "$d/VERSION" 2>/dev/null || true)"
  done
  exit 0
fi
check_wait_seconds
[ -n "$SRC" ] || die "缺备份目录:bash restore.sh <备份目录>(--list 列出本机的备份)"
SRC="$(cd "$SRC" 2>/dev/null && pwd -P)" || die "没有这个目录"
FILES_SRC="$SRC/minio"
[ -d "$FILES_SRC" ] || FILES_SRC="$SRC/minio.tar"   # 数据包里是打成 tar 的
if [ -n "$FILES" ] && [ ! -e "$FILES_SRC" ]; then
  [ -n "$DB" ] || die "$SRC 里没有文件备份"
  echo "  这份备份只有库,文件不动"
  FILES=
fi
[ -n "$DB$FILES" ] || die "--db-only 和 --files-only 不能一起用"
# 项目钩子 project-data 里的目录跟着文件走
DATA_DIRS=()
if [ -n "$FILES" ]; then
  while read -r dir _; do [ ! -f "$SRC/$dir.tar.gz" ] || DATA_DIRS+=("$dir"); done < <(project_data)
fi

# ── 校验备份 ───────────────────────────────────────────
step "校验 $SRC"
[ ! -f "$SRC/VERSION" ] || sed -n 's/^/  /p' "$SRC/VERSION"
checked="✓ 完整"
if [ -f "$SRC/SHA256SUMS" ]; then
  (cd "$SRC" && sha256sum --quiet -c SHA256SUMS) || die "校验和不对:备份损坏或没传完整"
else
  checked="⚠️ 没有 SHA256SUMS,没法确认文件没坏:zstd 压的导出坏了几个字节,恢复时不一定报错"
fi
if [ -n "$DB" ]; then
  for f in db.dump counts.txt; do [ -s "$SRC/$f" ] || die "备份不完整:缺 $f"; done
fi
if [ -n "$FILES" ] && [ -f "$SRC/minio.list" ]; then
  (cd "$SRC/minio" && find . -type f -printf '%s %P\n' | LC_ALL=C sort) | cmp -s - "$SRC/minio.list" \
    || die "minio/ 里的文件和清单 minio.list 对不上:备份损坏或没传完整"
fi
need_kb=0
[ -z "$DB" ] || need_kb=$((need_kb + $(du -sk "$SRC/db.dump" | cut -f1) * 10))   # 导出是压缩的,按 10 倍估
[ -z "$FILES" ] || need_kb=$((need_kb + $(du -sk "$FILES_SRC" | cut -f1)))
free_kb="$(df -Pk data | awk 'NR == 2 { print $4 }')"
[ "$free_kb" -gt "$need_kb" ] || die "空间不够:恢复时新旧两份数据同时在,要约 $((need_kb / 1024)) MB,只有 $((free_kb / 1024)) MB"
echo "  $checked"

echo
what=数据库和文件; [ -n "$DB" ] || what=文件; [ -n "$FILES" ] || what=数据库
[ "${#DATA_DIRS[@]}" -eq 0 ] || what="$what(含 ${DATA_DIRS[*]})"
echo "  要把 $NAME($PWD)的$what换成这份备份,备份之后产生的数据会从网站上消失(原来的另存一份)。"
if [ -z "$YES" ]; then
  read -r -p "  确认就输入项目名 $NAME: " answer || true
  [ "${answer:-}" = "$NAME" ] || die "没确认,什么都没改"
fi

# ── 在旁边恢复好(服务还在跑,现有数据不动)────────────
start_pg
PGD="$(pg_sql <<<'select current_database()')"
NEW_DB="${PGD}_restoring"; OLD_DB="${PGD}_before_restore"
NEW_FILES=data/minio.restoring; OLD_FILES=data/minio.before-restore
drop_db() { echo "set client_min_messages = warning; select format('drop database if exists %I with (force)', '$1') \\gexec" | pg_sql postgres; }
rename_db() { echo "select format('alter database %I rename to %I', '$1', '$2') \\gexec" | pg_sql postgres; }
cleanup() { rm -rf "$NEW_FILES" data/*.restoring "${WORK:-}"; [ -z "$DB" ] || drop_db "$NEW_DB" >/dev/null 2>&1 || true; }
trap cleanup EXIT

if [ -n "$DB" ]; then
  jobs="$(restore_jobs)"
  step "恢复到临时库 $NEW_DB(同时跑 $jobs 路)"
  drop_db "$NEW_DB"
  echo "select format('create database %I template template0', '$NEW_DB') \\gexec" | pg_sql postgres
  # role 不在导出里:部署时已按 .env 建好,同名即可。
  hint=
  if [ "$jobs" -eq 1 ]; then
    "${COMPOSE[@]}" exec -T pg sh -c 'exec pg_restore -U "$POSTGRES_USER" -d "$1" --exit-on-error' sh "$NEW_DB" <"$SRC/db.dump"
  else
    # 几路一起跑要能随机读导出文件,标准输入不行:用同一个镜像另起一个一次性容器,只读挂上备份目录,和 pg 容器共用网络
    hint="。不是备份坏了、是另起的容器起不来的话,加 RESTORE_JOBS=1 再来:单线程,不另起容器"
    pg="$("${COMPOSE[@]}" ps -q pg)"
    PGPASSWORD="$(env_of POSTGRES_PASSWORD)" docker run --rm --network "container:$pg" -e PGPASSWORD -v "$SRC:/backup:ro" \
      "$(docker inspect -f '{{.Image}}' "$pg")" \
      pg_restore -h 127.0.0.1 -U "$(env_of POSTGRES_USER)" -d "$NEW_DB" -j "$jobs" --exit-on-error /backup/db.dump
  fi || die "恢复失败,现有数据没动$hint"
  WORK="$(mktemp -d)"
  pg_sql "$NEW_DB" <<<"$COUNT_TABLES_SQL" | LC_ALL=C sort >"$WORK/new"
  LC_ALL=C sort "$SRC/counts.txt" >"$WORK/old"
  diff "$WORK/old" "$WORK/new" || die "行数对不上(左边备份时,右边恢复出来的),现有数据没动"
  echo "  ✓ $(wc -l <"$WORK/new") 张表行数一致"
  # 导出里没有优化器的统计信息。不补的话,换上去之后要等 autovacuum 一张张轮到(大表几分钟到几十分钟),这期间查询会选错执行计划
  step "整理恢复出来的库(优化器统计)"
  "${COMPOSE[@]}" exec -T pg sh -c 'exec vacuumdb -q -U "$POSTGRES_USER" -d "$1" --analyze --jobs="$2"' sh "$NEW_DB" "$jobs" </dev/null \
    || echo "  ⚠️ 没整理成,不影响数据:autovacuum 之后会补,头一阵列表可能慢" >&2
fi
if [ -n "$FILES" ]; then
  step "复制文件到 $NEW_FILES"
  rm -rf "$NEW_FILES"
  if [ -d "$FILES_SRC" ]; then
    cp -a "$FILES_SRC" "$NEW_FILES"
  else
    mkdir "$NEW_FILES"
    tar -C "$NEW_FILES" --strip-components=1 -xf "$FILES_SRC"
  fi
  echo "  ✓ $(find "$NEW_FILES" -type f | wc -l) 个文件"
fi
for dir in ${DATA_DIRS[@]+"${DATA_DIRS[@]}"}; do
  rm -rf "data/$dir.restoring"
  mkdir "data/$dir.restoring"
  tar -C "data/$dir.restoring" -xzf "$SRC/$dir.tar.gz" || die "$dir.tar.gz 解不开,现有数据没动"
done

# ── 换上去 ─────────────────────────────────────────────
step "停 nginx / web / app / idm$(project_services | sed 's#^# / #' | tr -d '\n'),换上恢复出来的数据"
trap - EXIT
# 项目钩子加的服务(project_services)也停:它们可能也在写库、写文件
# shellcheck disable=SC2046  # 服务名不含空白
"${COMPOSE[@]}" stop nginx web app idm $(project_services) || die "停服务失败"
if [ -n "$DB" ]; then
  drop_db "$OLD_DB"
  # 还连着的(手动开的 psql、没停干净的)先断开,否则改不了名
  pg_sql postgres <<<"select pg_terminate_backend(pid) from pg_stat_activity where datname in ('$PGD', '$NEW_DB') and pid <> pg_backend_pid()" >/dev/null
  rename_db "$PGD" "$OLD_DB" || die "改名失败,现有数据没动;服务已停,起回来:$COMPOSE_HINT up -d"
  rename_db "$NEW_DB" "$PGD" || { rename_db "$OLD_DB" "$PGD"; die "改名失败,已改回原来的库;服务已停,起回来:$COMPOSE_HINT up -d"; }
  reset_jetstream
  reset_redis
fi
if [ -n "$FILES" ]; then
  "${COMPOSE[@]}" stop minio || die "停 minio 失败"
  rm -rf "$OLD_FILES"
  mv data/minio "$OLD_FILES"
  mv "$NEW_FILES" data/minio
fi
# 用着它们的项目服务上面已经停了
for dir in ${DATA_DIRS[@]+"${DATA_DIRS[@]}"}; do
  rm -rf "data/$dir.before-restore"
  [ ! -d "data/$dir" ] || mv "data/$dir" "data/$dir.before-restore"
  mv "data/$dir.restoring" "data/$dir"
done
rm -rf "${WORK:-}"

if [ -n "$RELEASE" ]; then
  install_release "$RELEASE"
  start_pg
fi
START_FAILED_HINT="
   数据已经换成备份里的。日志里有 VersionMissing / previously applied:备份比现在的程序新,先部署备份时的那一版(上面的 VERSION)"
if [ -n "$DB" ]; then
  # 备份可能来自多租户之前的版本,账号也可能换过密码:和部署时一样先对齐,再迁移
  stop_if_single_tenant
  prepare_roles
fi
start_stack

echo
echo "✅ 恢复完成"
echo "  现在登录后台看一眼数据、打开一个文件。确认没问题后删掉恢复前的旧数据:"
[ -z "$DB" ] || echo "    $COMPOSE_HINT exec -T pg sh -c 'dropdb -U \"\$POSTGRES_USER\" $OLD_DB'"
[ -z "$FILES" ] || echo "    rm -rf $PWD/$OLD_FILES"
for dir in ${DATA_DIRS[@]+"${DATA_DIRS[@]}"}; do echo "    rm -rf $PWD/data/$dir.before-restore"; done
