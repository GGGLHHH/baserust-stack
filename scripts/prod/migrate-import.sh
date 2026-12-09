#!/usr/bin/env bash
# 新服务器:导入 migrate-export.sh 导出的数据。前提:新服务器已经用部署包部署好(项目名相同)。
#
#   bash migrate-import.sh                    项目目录取 /opt/*/prod 里唯一的那个
#   bash migrate-import.sh /opt/shop/prod     指定项目目录
#
# 解开数据包,交给部署目录里的 restore.sh:校验 → 恢复到临时库并逐表核对行数 → 停 app 等 → 换上 → 清空 JetStream、
# 让发件箱重发 → 启动并等健康检查。核对不过就停下,现有数据不动。可以重复执行。
# 数据包按顺序找:脚本所在目录、/opt/<项目名>-migrate/。
[ -n "${BASH_VERSION:-}" ] || exec bash "$0" "$@"
set -euo pipefail
umask 077

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DIR="${1:-}"
if [ -z "$DIR" ]; then
  shopt -s nullglob
  found=(/opt/*/prod/compose.web.yml)
  shopt -u nullglob
  [ "${#found[@]}" -eq 1 ] || { echo "❌ 找到 ${#found[@]} 个项目目录,请把目录作为参数传进来(如 /opt/baserust/prod)" >&2; exit 1; }
  DIR="$(dirname "${found[0]}")"
fi
[ -f "$DIR/lib.sh" ] && [ -f "$DIR/restore.sh" ] || { echo "❌ $DIR 里没有 restore.sh:先用现在的部署包部署好" >&2; exit 1; }
cd "$DIR"
# shellcheck source=scripts/prod/lib.sh
. ./lib.sh
load_project

DATA=
for cand in "$SELF_DIR/$NAME-data.tar" "/opt/$NAME-migrate/$NAME-data.tar"; do
  [ -f "$cand" ] && { DATA="$cand"; break; }
done
[ -n "$DATA" ] || die "找不到 $NAME-data.tar(放在本脚本旁边或 /opt/$NAME-migrate/,文件名不能改)"

step "解开 $DATA"
WORK="$(mktemp -d "$(dirname "$DATA")/.import.XXXX")"
trap 'rm -rf "$WORK"' EXIT
need_kb="$(du -sk "$DATA" | cut -f1)"
free_kb="$(df -Pk "$WORK" | awk 'NR == 2 { print $4 }')"
[ "$free_kb" -gt "$need_kb" ] || die "空间不够:要约 $((need_kb / 1024)) MB,只有 $((free_kb / 1024)) MB"
tar -C "$WORK" -xf "$DATA"
for f in db.dump counts.txt minio.tar; do [ -s "$WORK/$f" ] || die "数据包不完整:缺 $f"; done
[ ! -f "$WORK/exported_at" ] || echo "  导出于 $(cat "$WORK/exported_at")"

bash ./restore.sh "$WORK" --yes

echo "  验证:ssh -L <本机端口>:127.0.0.1:$(env_of NGINX_PORT) <服务器>,浏览器打开后台用旧账号登录"
echo "  JWT 密钥和旧服务器不同的话,所有人需要重新登录一次"
