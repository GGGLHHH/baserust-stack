#!/usr/bin/env bash
# 退回之前部署过的版本:换回那一版的镜像和配置(compose、.env、nginx、密钥)。在部署目录里执行;镜像和配置都还在服务器上,不用重新上传。
#
#   bash rollback.sh                 退回上一版
#   bash rollback.sh --list          列出还留着的版本
#   bash rollback.sh <版本名>         退到指定的版本(也用来撤销一次回滚)
#   bash rollback.sh [<版本名>] --restore <备份目录>   程序和数据库一起退:库换成这份备份(见 restore.sh),
#                                                     备份之后产生的数据会丢
#
# 只回程序,不动数据。新版本的迁移改过表结构时,旧程序认不得(旧版的迁移任务看到不认识的迁移会报错),脚本会先检查并停下:
#   - 迁移能回退:先用现在这版的 migrate 把多出来的几条 revert 掉,再回滚。具体命令会打印出来;
#   - 不能(迁移改了数据、down 脚本做不到无损;或者多出来的编号比那一版自己的小,revert 会先退掉那一版的):用 --restore 换成
#     升级前自动备份的那一份。
# .env 和密钥也回到那一版:升级之后换过的密码会退回旧值。之后要重新发版,照常打包部署即可。
[ -n "${BASH_VERSION:-}" ] || exec bash "$0" "$@"
set -euo pipefail
umask 077

cd "$(dirname "${BASH_SOURCE[0]}")"
# shellcheck source=scripts/prod/lib.sh
. ./lib.sh

TARGET=; LIST=; RESTORE=
while [ $# -gt 0 ]; do
  case "$1" in
    --list) LIST=1; shift ;;
    --restore) RESTORE="${2:?--restore 后面要跟备份目录}"; shift 2 ;;
    -h|--help) awk 'NR > 1 && !/^#/ { exit } NR > 1 { sub(/^# ?/, ""); print }' "$0"; exit 0 ;;
    -*) die "不认识的参数 $1(用 --help 看用法)" ;;
    *) [ -z "$TARGET" ] || die "只能给一个版本名"; TARGET="$1"; shift ;;
  esac
done
need_root_and_docker
load_project
CURRENT="$(current_release)"

if [ -n "$LIST" ]; then
  for d in $(good_releases); do
    echo "$d  $(sed -n 's/^stack: //p' "$RELEASES/$d/VERSION")$([ "$d" != "$CURRENT" ] || echo '  ← 当前')"
  done
  exit 0
fi
check_wait_seconds
[ -n "$TARGET" ] || TARGET="$({ good_releases | grep -vxF "$CURRENT" || true; } | awk 'NR == 1')"
[ -n "$TARGET" ] || die "没有可以退回的版本(只部署过一版)"
[ -f "$RELEASES/$TARGET/docker-compose.prod.yml" ] || die "没有这个版本:$TARGET(bash rollback.sh --list)"
[ "$TARGET" != "$CURRENT" ] || die "现在就是 $TARGET"
if [ -n "$RESTORE" ]; then
  RESTORE="$(cd "$RESTORE" 2>/dev/null && pwd -P)" || die "没有这个备份目录"
  [ -s "$RESTORE/db.dump" ] || die "$RESTORE 里没有 db.dump"
fi

echo "═══ 回滚 $NAME:$CURRENT → $TARGET ═══"
sed 's/^/  /' "$RELEASES/$TARGET/VERSION"
require_images "$RELEASES/$TARGET" "这一版的镜像被清掉了。在本机切回那次的提交 ./scripts/prod/build.sh --all 重新打包部署"

start_pg
if [ -z "$RESTORE" ]; then
  step "检查数据库:有没有那一版不认识的迁移"
  # 那一版认识的迁移在它的 migrate 镜像里(migrations/<schema>/<编号>_*.up.sql),已执行的在各 schema 的 _sqlx_migrations。
  # 用现在的配置、只换镜像来跑:那一版的 .env 里可能是旧密码。
  image="$(migrate_image "$RELEASES/$TARGET")" || die "那一版的 compose 里没有 migrate 镜像"
  known="$(known_migrations "$image")" || die "读不出那一版的迁移列表"
  extra=; buried=
  for schema in $(cut -d' ' -f1 <<<"$known" | sort -u); do
    applied="$(applied_migrations "$schema")" || die "读不出已执行的迁移"
    count=0; own=
    while read -r line; do   # 编号从大到小
      if [ -z "$line" ]; then continue; fi
      if grep -qxF "$line" <<<"$known"; then own=1; continue; fi
      count=$((count + 1))
      [ -z "$own" ] || buried+=" ${line/ //}"
    done <<<"$applied"
    [ "$count" -eq 0 ] || extra+="    $COMPOSE_HINT run --rm --no-deps -T migrate revert $schema   # 执行 $count 次"$'\n'
  done
  if [ -n "$buried" ]; then
    # 项目自己的迁移从 1000 编起,底座后来加的编号比它小
    echo "❌ 现在的库里有那一版不认识的迁移,只换程序起不来。只能连库一起退回升级前的备份(之后产生的数据会丢):" >&2
    echo "    bash rollback.sh $TARGET --restore <备份目录>" >&2
    echo "    升级前自动备份的是名字带 before-deploy 的那些:bash restore.sh --list" >&2
    echo "  别用 migrate revert 逐条退:它每次退编号最大的一条,而多出来的$buried 编号比那一版自己的迁移小," >&2
    echo "  会先把那一版自己的表连数据一起删掉。" >&2
    exit 1
  fi
  if [ -n "$extra" ]; then
    echo "❌ 现在的库里有那一版不认识的迁移,只换程序起不来。二选一:" >&2
    echo "  1. 迁移能无损回退:先停服务,把多出来的迁移逐条回退,再回滚" >&2
    echo "    cd $PWD && $COMPOSE_HINT stop app idm" >&2
    printf '%s' "$extra" >&2
    echo "    bash rollback.sh $TARGET" >&2
    echo "  2. 连库一起退回升级前的备份(之后产生的数据会丢):bash rollback.sh $TARGET --restore <备份目录>" >&2
    echo "    升级前自动备份的是名字带 before-deploy 的那些:bash restore.sh --list" >&2
    exit 1
  fi
  echo "  ✓ 没有"
fi

if [ -n "$RESTORE" ]; then
  bash ./restore.sh "$RESTORE" --db-only --yes --release "$TARGET"
else
  step "换回 $TARGET 的配置,账号对齐到它的 .env"
  install_release "$TARGET"
  start_pg
  prepare_roles
  start_stack
fi
record_release rollback
touch "$RELEASES/$TARGET/.deployed"
# 退掉的这一版不再算「可以退回的上一版」:否则再执行一次 rollback.sh 又回到它。要回去就指名。
[ -z "$CURRENT" ] || rm -f "$RELEASES/$CURRENT/.deployed"

echo
"${COMPOSE[@]}" ps
echo
echo "✅ 已退回 $TARGET"
[ -z "$CURRENT" ] || echo "  要再回到 $CURRENT:bash $PWD/rollback.sh $CURRENT(下次部署成功后会被清掉)"
