#!/usr/bin/env bash
# 在线备份(不停服务):整库导出 + MinIO 文件。部署时装到部署目录,并装好每天自动跑的定时任务;升级前 deploy.sh 也会跑一次(只备份库)。
#
#   bash backup.sh                    库 + 文件
#   bash backup.sh --db-only          只备份库
#   bash backup.sh --tag <名字>       备份目录名加后缀(和日常备份分开计数、分开清理);小写字母、数字、横线
#   bash backup.sh --dir <部署目录>    缺省是本脚本所在目录
#
# 设置在 .env(本机的 .env.prod):BACKUP_DIR(缺省 /opt/<项目名>-backup)、BACKUP_KEEP(每类留几份,缺省 7)、BACKUP_TIME。
# 产出 BACKUP_DIR/<时间>[-<tag>]/:
#   db.dump       整库(pg_dump 自定义格式)
#   counts.txt    同一个快照里各表的行数,恢复后逐表核对
#   minio/        MinIO 的数据目录。没变的文件和上一份备份是同一份(硬链接),只有新增的占空间;每份都能单独恢复、单独删
#   minio.list    文件清单(大小 + 路径)
#   <目录>.tar.gz 项目钩子 project-data 里列的数据目录(没有这个钩子就没有)
#   SHA256SUMS    上面除 minio/ 以外各文件的校验和
#   VERSION       备份时跑的是哪一版
# 先写进 .partial-* 再改名:看得到的备份目录都是完整的。失败时退出码非零、删掉半成品、已有的备份一份都不动;
# 只有这次成功了才清理多出来的旧备份。
# 成没成都记一行到 data/host-report/backups.jsonl,后台监控页的「备份」读它。
#
# 三份数据的时间点:先导库,再复制文件,所以库里引用的文件都在(备份期间新传的文件会多出来,没有害处;恰好在这期间
# 删掉的文件,恢复后那条记录打不开)。NATS 不备份,恢复时从库里的发件箱重建(见 lib.sh 的 reset_jetstream)。
# Redis 不备份(缓存、计数、短信验证码),恢复时清空(见 lib.sh 的 reset_redis)。
# 不含 .env、密钥:它们的来源是打包那台机器上的 .env.prod 和 prod-secrets/,在那边备份。
[ -n "${BASH_VERSION:-}" ] || exec bash "$0" "$@"
set -euo pipefail
umask 077

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=scripts/prod/lib.sh
. "$SELF_DIR/lib.sh"

DIR="$SELF_DIR"; DB_ONLY=; TAG=
while [ $# -gt 0 ]; do
  case "$1" in
    --db-only) DB_ONLY=1; shift ;;
    --tag) TAG="${2:?--tag 后面要跟名字}"; shift 2 ;;
    --dir) DIR="${2:?--dir 后面要跟部署目录}"; shift 2 ;;
    -h|--help) awk 'NR > 1 && !/^#/ { exit } NR > 1 { sub(/^# ?/, ""); print }' "$0"; exit 0 ;;
    *) die "不认识的参数 $1(用 --help 看用法)" ;;
  esac
done
[ -z "$TAG" ] || [[ "$TAG" =~ ^[a-z][a-z0-9-]*$ ]] || die "--tag 只能用小写字母、数字、横线:$TAG"
need_root_and_docker
cd "$DIR" || die "进不去 $DIR"
load_project
DEST="$(backup_directory)"
KEEP="${BACKUP_KEEP:-$(env_of BACKUP_KEEP)}"; KEEP="${KEEP:-7}"
[[ "$DEST" = /* ]] || die "BACKUP_DIR 要写绝对路径:$DEST"
[[ "$KEEP" =~ ^[1-9][0-9]*$ ]] || die "BACKUP_KEEP 要是正整数:$KEEP"

# 从这里起,不管怎么结束都记一笔。原因取最后一次 die 说的话(写进文件:die 可能在子 shell 里)。
STARTED="$(date +%s)"; PARTIAL=; STAMP=
prepare_host_report
REASON="$HOST_REPORT/.backup-error"
rm -f "$REASON"
die() { echo "❌ $*" >&2; echo "$*" >"$REASON"; exit 1; }
finish() {
  local rc=$? scope=full result
  [ -z "$PARTIAL" ] || rm -rf "$PARTIAL"
  [ -z "$DB_ONLY" ] || scope=database_only
  if [ "$rc" -eq 0 ]; then
    result="\"succeeded\":true,\"bytes\":$(du -sk "$DEST/$STAMP" | awk '{ printf "%.0f", $1 * 1024 }')"
  else
    result="\"succeeded\":false,\"error\":$(json_string "$(cat "$REASON" 2>/dev/null || echo "中断了(退出码 $rc)")")"
  fi
  rm -f "$REASON"
  record_event backups.jsonl "{\"at\":\"$(utc "$STARTED")\",\"scope\":\"$scope\",\"duration_secs\":$(($(date +%s) - STARTED)),$result}"
}
trap finish EXIT

mkdir -p "$DEST"
chmod 700 "$DEST"   # 里面是全部业务数据
# 同一时间只跑一个:定时备份和部署前的备份撞上时,后来的等前一个做完
exec 9>"$DEST/.lock"
flock -w 3600 9 || die "等了一小时,另一个备份还没做完($DEST/.lock)"
# 拿到锁之后还在的 .partial-* 是上次被强杀(断电、OOM)留下的
find "$DEST" -mindepth 1 -maxdepth 1 -name '.partial-*' -exec rm -rf {} +

STAMP="$(date +%Y%m%d-%H%M%S)${TAG:+-$TAG}"
[ ! -e "$DEST/$STAMP" ] || die "$DEST/$STAMP 已存在"
PARTIAL="$DEST/.partial-$STAMP"
mkdir "$PARTIAL"

# 同一类备份的目录,新的在前。别的东西(别的 tag、手工放进来的目录)不算,也就不会被清掉。
same_kind() {
  local d
  for d in "$DEST"/[0-9]*/; do
    d="$(basename "$d")"
    if [[ "$d" =~ ^[0-9]{8}-[0-9]{6}(-(.+))?$ ]] && [ "${BASH_REMATCH[2]-}" = "$TAG" ]; then echo "$d"; fi
  done | sort -r
}

step "检查空间($DEST)"
"${COMPOSE[@]}" exec -T pg true </dev/null 2>/dev/null || die "数据库没在跑"
need_kb="$(pg_sql <<<"select pg_database_size(current_database()) / 1024")"
PREV=
if [ -z "$DB_ONLY" ]; then
  PREV="$(same_kind | awk 'NR == 1')"
  # 第一份要装下全部文件;之后只有新增的占空间,按全部的一成估
  files_kb="$(du -sk data/minio | cut -f1)"
  [ -z "$PREV" ] || files_kb=$((files_kb / 10))
  need_kb=$((need_kb + files_kb))
fi
free_kb="$(df -Pk "$DEST" | awk 'NR == 2 { print $4 }')"
[ "$free_kb" -gt "$need_kb" ] || die "空间不够:要约 $((need_kb / 1024)) MB,只有 $((free_kb / 1024)) MB"
echo "  剩 $((free_kb / 1024)) MB,估计最多要 $((need_kb / 1024)) MB"

step "导出数据库"
# 开一个只读事务导出快照,pg_dump 和数行数都用它:服务在写入,不用同一个快照,行数和导出的内容就对不上。
# psql 的标准输出留给 pg_dump 的内容,行数写到容器里的文件,随后取出来。
# nice 写在容器里:定时任务设的优先级管不到 docker exec 起的进程。zstd 比缺省的 gzip 快一倍多,大小差不多。
"${COMPOSE[@]}" exec -T pg sh -c 'exec psql -X -q -At -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB"' >"$PARTIAL/db.dump" <<SQL || die "导出数据库失败"
begin transaction isolation level repeatable read, read only;
select pg_export_snapshot() as snapshot \gset
\setenv BACKUP_SNAPSHOT :snapshot
\! nice -n 19 pg_dump -U "\$POSTGRES_USER" -d "\$POSTGRES_DB" -Fc --compress=zstd --snapshot="\$BACKUP_SNAPSHOT" </dev/null
\if :SHELL_ERROR
  do \$\$ begin raise exception 'pg_dump 失败'; end \$\$;
\endif
\o /tmp/backup-counts.txt
$COUNT_TABLES_SQL
\o
commit;
SQL
"${COMPOSE[@]}" exec -T pg sh -c 'cat /tmp/backup-counts.txt && rm /tmp/backup-counts.txt' >"$PARTIAL/counts.txt" </dev/null || die "取各表行数失败"
"${COMPOSE[@]}" exec -T pg pg_restore -l <"$PARTIAL/db.dump" >/dev/null || die "导出的文件读不出来"
[ -s "$PARTIAL/counts.txt" ] || die "一张表都没有"
echo "  $(wc -l <"$PARTIAL/counts.txt") 张表,$(du -h "$PARTIAL/db.dump" | cut -f1)"

# 复制 MinIO 的数据目录(不经 S3 接口:那样会丢掉 Content-Type 等元数据)。MinIO 写对象是先写临时目录再改名进来,
# 所以在线复制看到的对象都是完整的;临时目录 .minio.sys/tmp 不要。
copy_files() { # $1=目标目录
  local src="$PWD/data/minio" dst="$1" list=(-path ./.minio.sys/tmp -prune -o)
  (cd "$src" && find . "${list[@]}" -type d -print0) | (cd "$dst" && xargs -0 -r mkdir -p) || return 1
  # -u:没变的跳过;--remove-destination:变了的先删再建,不能顺着硬链接改到上一份备份里的同一个文件
  (cd "$src" && find . "${list[@]}" -type f -print0 | xargs -0 -r cp -a -u --remove-destination --parents -t "$dst") || return 1
  # 已经删掉的文件:从硬链接过来的那份里去掉(上一份备份里的还在)
  comm -z -13 <(cd "$src" && find . "${list[@]}" -type f -print0 | LC_ALL=C sort -z) \
              <(cd "$dst" && find . -type f -print0 | LC_ALL=C sort -z) | (cd "$dst" && xargs -0 -r rm -f) || return 1
  # 删空了的目录也去掉,再按源目录把本来就空的(没有文件的桶)补回来
  (cd "$dst" && find . -mindepth 1 -type d -empty -delete) || return 1
  (cd "$src" && find . "${list[@]}" -type d -print0) | (cd "$dst" && xargs -0 -r mkdir -p) || return 1
  mkdir -p "$dst/.minio.sys/tmp"
}

if [ -z "$DB_ONLY" ]; then
  step "复制 MinIO 文件"
  # 不支持硬链接的盘(exFAT、部分网络盘)退回完整复制
  if [ -z "$PREV" ] || ! cp -al "$DEST/$PREV/minio" "$PARTIAL/minio" 2>/dev/null; then
    [ -z "$PREV" ] || echo "  没法和上一份共用文件(备份盘不支持硬链接?),完整复制一份"
    rm -rf "$PARTIAL/minio"
    mkdir "$PARTIAL/minio"
  fi
  # 第一遍时间长,期间有文件被删掉会报「找不到」:再来一遍就好(只补差的)。成功之后也再补一遍,收掉期间的变化。
  ok=0
  for _ in 1 2 3 4 5; do
    if copy_files "$PARTIAL/minio"; then ok=$((ok + 1)); else ok=0; echo "  复制期间文件有变化,再补一遍"; fi
    [ "$ok" -lt 2 ] || break
  done
  [ "$ok" -ge 1 ] || die "复制文件失败(见上面的报错)"
  (cd "$PARTIAL/minio" && find . -type f -printf '%s %P\n' | LC_ALL=C sort) >"$PARTIAL/minio.list"
  echo "  $(wc -l <"$PARTIAL/minio.list") 个文件,$(du -sh "$PARTIAL/minio" | cut -f1)"
fi

sums=(db.dump counts.txt)
[ -n "$DB_ONLY" ] || sums+=(minio.list)
if [ -z "$DB_ONLY" ]; then
  while read -r dir skip; do
    [ -d "data/$dir" ] || continue
    step "复制 data/$dir"
    excludes=(); for path in $skip; do excludes+=("--exclude=./$path"); done
    # tar 返回 1 = 读的时候文件正好在变,重来
    for i in 1 2 3 4 5; do
      rc=0
      tar -C "data/$dir" ${excludes[@]+"${excludes[@]}"} -czf "$PARTIAL/$dir.tar.gz" . || rc=$?
      [ "$rc" -eq 1 ] && [ "$i" -lt 5 ] || break
      sleep 1
    done
    [ "$rc" -eq 0 ] || die "复制 data/$dir 失败"
    echo "  $(du -h "$PARTIAL/$dir.tar.gz" | cut -f1)"
    sums+=("$dir.tar.gz")
  done < <(project_data)
fi

cp VERSION "$PARTIAL/VERSION" 2>/dev/null || true
(cd "$PARTIAL" && sha256sum "${sums[@]}" >SHA256SUMS)
sync "$PARTIAL/db.dump" "$PARTIAL/SHA256SUMS"
mv "$PARTIAL" "$DEST/$STAMP"
PARTIAL=

same_kind | awk -v keep="$KEEP" 'NR > keep' | while read -r old; do
  echo "  清掉旧备份 $old"
  rm -rf "${DEST:?}/$old"
done

echo
echo "✅ 备份完成:$DEST/$STAMP(这一类留最近 $KEEP 份)"
