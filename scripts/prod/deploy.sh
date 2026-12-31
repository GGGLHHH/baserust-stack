#!/usr/bin/env bash
# 一键部署。由 build.sh 打出的 <项目名>-deploy_<时间>.run 解包后自动调用,不用手动执行。首次部署和升级都是这一条。
#
# 检查 → 载入镜像(部署包旁边 images/ 下有的才载入,没有的沿用本机已有的)→ 升级时先备份一次数据库,有新迁移就在这份备份上
# 试跑一遍(原来的服务还在跑,没通过就停在这里)→ 配置存进 DEPLOY_DIR/releases/<包名>/ 并装到 DEPLOY_DIR → 起数据库、把账号对齐到 .env
# → 有新迁移就停 app / idm 跑完 → up -d 并等全部健康检查通过、经网关请求一遍 → 装定时任务(每日备份、每分钟收集服务器状况)、
# 清掉多余的旧版本。
# 数据(DEPLOY_DIR/data 下的 postgres / minio / nats / redis)不会被动。出问题退回上一版:DEPLOY_DIR/rollback.sh。
# compose 项目名取 .env 的 COMPOSE_PROJECT_NAME:同一台服务器上多个项目各用各的名字、端口和目录。
#
# 环境变量:DEPLOY_DIR(部署目录,缺省取 .env)、DEPLOY_SKIP_BACKUP=1(升级前不备份库,也就不试跑迁移)、
#           DEPLOY_SKIP_REHEARSAL=1(不试跑迁移)、DEPLOY_REBUILD_SEARCH=1(强制回填 search 读模型)、
#           DEPLOY_KEEP_RELEASES(留几版,缺省 3)、DEPLOY_WAIT_SECONDS(等服务健康多少秒,缺省 300;不含迁移)、RESTORE_JOBS(试跑时恢复备份同时跑几路,缺省一半的核、最多 4)
[ -n "${BASH_VERSION:-}" ] || exec bash "$0" "$@"
set -euo pipefail
umask 077

cd "$(dirname "${BASH_SOURCE[0]}")"
PKG_DIR="$(pwd -P)"
IMAGES_DIR="${DEPLOY_IMAGES_DIR:-$PKG_DIR/images}"
TOOLS=(lib.sh backup.sh restore.sh rollback.sh host-report.sh)
# shellcheck source=scripts/prod/lib.sh
. "$PKG_DIR/lib.sh"

# ── 检查 ───────────────────────────────────────────────
need_root_and_docker   # root:私钥和超管账号文件要改属主给容器用户 10001
check_wait_seconds
compose_ver="$(docker compose version --short 2>/dev/null)" || die "需要 docker compose v2(docker compose 插件)"
IFS=. read -r cv_major cv_minor _ <<< "${compose_ver#v}"
if [ "${cv_major:-0}" -lt 2 ] || { [ "${cv_major:-0}" -eq 2 ] && [ "${cv_minor:-0}" -lt 20 ]; }; then
  die "docker compose 版本 $compose_ver 太旧,至少要 2.20(--wait 等一次性迁移任务)"
fi
for f in "${RELEASE_FILES[@]}" "${TOOLS[@]}" keys/prod-ed25519.pem keys/prod-ed25519.pub.pem scripts/initdb; do
  [ -e "$f" ] || die "包不完整:缺 $f"
done
grep -Eq '^[A-Za-z_][A-Za-z0-9_]*=.*CHANGE-ME' .env && die ".env 里还有 CHANGE-ME 没改(重新执行 init.sh 生成)"
fill_server_ip .env
# 多租户新加的数据库账号(owner 跑迁移 / system 跑后台任务)。老的 .env.prod 没有这几行。
for k in APP_DB_OWNER_PASSWORD APP_DB_SYSTEM_PASSWORD CONTENT_DB_OWNER_PASSWORD CONTENT_DB_SYSTEM_PASSWORD \
         SEARCH_DB_OWNER_PASSWORD SEARCH_DB_SYSTEM_PASSWORD; do
  [ -n "$(env_of "$k")" ] || die ".env 缺 $k:本机执行 ./scripts/prod/init.sh --add-missing 补上(不动已有密码),重新打包部署"
done
load_project
RELEASE="$(sed -n 's/^package: //p' VERSION)"
[ -n "$RELEASE" ] || die "包不完整:VERSION 里没有包名"
DEPLOY_DIR="${DEPLOY_DIR:-$(env_of DEPLOY_DIR)}"
DEPLOY_DIR="${DEPLOY_DIR:-/opt/$NAME/prod}"
BACKUP_TIME="$(backup_schedule)"
[ "$BACKUP_TIME" = off ] || [[ "$BACKUP_TIME" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] \
  || die ".env 的 BACKUP_TIME 要写成 HH:MM 或 off,现在是 $BACKUP_TIME"

echo "═══ 部署 $NAME → $DEPLOY_DIR ═══"
sed 's/^/  /' VERSION

# ── 载入镜像 ───────────────────────────────────────────
step "载入镜像($IMAGES_DIR)"
shopt -s nullglob
image_files=("$IMAGES_DIR"/*.tar.gz)
shopt -u nullglob
[ "${#image_files[@]}" -gt 0 ] || echo "  没有镜像文件,沿用本机已有的镜像"
for f in ${image_files[@]+"${image_files[@]}"}; do
  echo "  $(basename "$f")"
  docker load -q -i "$f" >/dev/null
done
require_images "$PKG_DIR" "这次要传的 images/ 没传全,或者跳过了中间某次部署。在本机 ./scripts/prod/build.sh --all 重新导出,整个 update/ 传上来再执行"

# ── 试跑迁移 ───────────────────────────────────────────
# 在刚做的备份上把这一版的迁移先跑一遍:另起一套临时的 compose 项目(这一版的镜像、.env、建库脚本),自己的网络和数据卷,
# 连不到现在的库,跑完就删。
# 不直接先在现在的库里跑:迁移一条一条提交,断在半路,旧版就跑在半新半旧的结构上;全跑完到换上新程序之间,旧版也还在写。
rehearse_migrations() ( # $1=备份目录。圆括号:在子 shell 里跑,换掉的目录、COMPOSE 不带出去
  need_kb="$(pg_sql <<<"select pg_database_size(current_database()) / 1024 * 2 + 102400")" || exit 1   # 数据 + 日志,加一个空库
  image="$(migrate_image "$PKG_DIR")" || exit 1
  jobs="$(restore_jobs)" || exit 1
  cd "$PKG_DIR" || exit 1
  load_project
  # 镜像名里有项目名,换了项目名要写死。运行参数不用 .env 里的(可能配了归档之类):用完就删的库,不等落盘、少写日志。
  # 内存不够时先杀它、抢 CPU 时让着别人,别伤到正在跑的
  export REHEARSAL_BACKUP="$1"
  cat >compose.rehearsal.yml <<EOF
services:
  migrate: { image: "$image" }
  pg:
    command: postgres -c fsync=off -c full_page_writes=off -c wal_level=minimal -c max_wal_senders=0
    restart: "no"
    oom_score_adj: 1000
    cpu_shares: 128
    volumes:
      - rehearsal:/var/lib/postgresql/data
      - { type: bind, source: "\${REHEARSAL_BACKUP}", target: /backup, read_only: true }
volumes: { rehearsal: {} }
EOF
  chmod -R a+rX scripts/initdb   # pg 容器要读
  chmod a+x scripts/initdb/*.sh
  mapfile -t files < <(compose_files)
  COMPOSE=(docker compose -p "$NAME-rehearsal" "${files[@]}" -f compose.rehearsal.yml)
  "${COMPOSE[@]}" down -v >/dev/null 2>&1   # 上次被强杀时留下的
  trap '"${COMPOSE[@]}" down -v -t 1 >/dev/null 2>&1' EXIT
  start_pg
  free_kb="$("${COMPOSE[@]}" exec -T pg df -Pk /var/lib/postgresql/data </dev/null | awk 'NR == 2 { print $4 }')"
  [ "$free_kb" -gt "$need_kb" ] || die "空间不够:要约 $((need_kb / 1024)) MB,docker 的数据盘只有 $((free_kb / 1024)) MB"
  "${COMPOSE[@]}" exec -T pg sh -c 'dropdb -U "$POSTGRES_USER" "$POSTGRES_DB" && createdb -U "$POSTGRES_USER" -T template0 "$POSTGRES_DB" \
    && exec pg_restore -U "$POSTGRES_USER" -d "$POSTGRES_DB" -j "$1" --no-privileges --exit-on-error /backup/db.dump' sh "$jobs" </dev/null \
    || die "备份恢复不到临时库里"
  prepare_roles
  started=$SECONDS
  "${COMPOSE[@]}" run --rm --no-deps -T migrate 2>&1 | sed 's/^/  /' || die "迁移报错"
  echo "  ✓ 通过,用了 $((SECONDS - started)) 秒。正式跑的时候网站要停差不多这么久,再加十几秒重启"
)

# 动手之前就停下。为多租户升级停掉的 app / idm 起回来
give_up() { [ ! -e "$REBUILD_MARK" ] || "${COMPOSE[@]}" start app idm || true; die "$1"; }

# ── 现有部署:留档 + 备份 ─────────────────────────────
mkdir -p "$DEPLOY_DIR"
# 目录里有明文 .env、私钥和全部数据:只给 root 进。bind mount 由 docker 守护进程解析,不受上级目录权限影响。
chmod 700 "$DEPLOY_DIR"
cd "$DEPLOY_DIR"
DEPLOY_DIR="$(pwd -P)"
mkdir -p "$RELEASES"
if [ -f docker-compose.prod.yml ] && [ -f .env ]; then
  if [ -z "$(current_release)" ]; then
    # 没有版本目录的老部署:把现状存成一版,升级后才退得回来。老 compose 的自家镜像是 :latest,换成按镜像 ID 起的 tag
    # (同一个镜像多一个名字),免得以后有人手动载入一个 :latest 把它顶掉。
    old="$(sed -n 's/^package: //p' VERSION 2>/dev/null || true)"; old="${old:-$NAME-deploy_old}"
    step "把现有部署存成一版($old)"
    [ -f VERSION ] || echo "package: $old" >VERSION
    copy_release . "$RELEASES/$old"
    for svc in app migrate web; do
      if id="$(docker image inspect -f '{{.Id}}' "$NAME-$svc:latest" 2>/dev/null)"; then
        tag="${id#sha256:}"; tag="${tag:0:12}"
        docker tag "$NAME-$svc:latest" "$NAME-$svc:$tag"
        sed -i "s/-$svc:latest\$/-$svc:$tag/" "$RELEASES/$old/docker-compose.prod.yml" "$RELEASES/$old/compose.web.yml"
      fi
    done
    touch "$RELEASES/$old/.deployed"
    echo "$old" >"$RELEASES/.current"
  fi
  if [ -s data/postgres/PG_VERSION ]; then
    if [ "${DEPLOY_SKIP_BACKUP:-}" = 1 ]; then
      step "升级前不备份(DEPLOY_SKIP_BACKUP=1)"
    else
      step "升级前备份数据库(迁移没有自动回退,出问题要靠这一份)"
      load_project
      start_pg
      wait_for_running_migration
      stop_if_single_tenant
      new_dir="$(env_of BACKUP_DIR "$PKG_DIR/.env")"; new_keep="$(env_of BACKUP_KEEP "$PKG_DIR/.env")"
      BACKUP_DIR="${new_dir:-}" BACKUP_KEEP="${new_keep:-}" bash "$PKG_DIR/backup.sh" --dir "$DEPLOY_DIR" --db-only --tag before-deploy \
        || give_up "备份失败,程序和配置都没改。修好再部署;确定不要这份备份就加 DEPLOY_SKIP_BACKUP=1"
      if [ "${DEPLOY_SKIP_REHEARSAL:-}" != 1 ] && [ "$(migrate_image .)" != "$(migrate_image "$PKG_DIR")" ]; then
        step "在这份备份上试跑这一版的迁移"
        backups="${new_dir:-$(env_of BACKUP_DIR)}"; backups="${backups:-/opt/$NAME-backup}"
        rehearse_migrations "$(find "$backups" -mindepth 1 -maxdepth 1 -name '[0-9]*-before-deploy' | sort | tail -n 1)" \
          || give_up "这一版的迁移没通过(上面是报错)。正在跑的旧版、它的数据库和配置都没动过。
   修好迁移重新打包;看清楚了不是迁移的问题,加 DEPLOY_SKIP_REHEARSAL=1 跳过试跑"
      fi
    fi
  fi
fi

# ── 安装 ───────────────────────────────────────────────
step "安装部署文件到 $DEPLOY_DIR"
copy_release "$PKG_DIR" "$RELEASES/$RELEASE"
install_release "$RELEASE"
for f in "${TOOLS[@]}"; do install -m 700 "$PKG_DIR/$f" "$f"; done
PREVIOUS="$({ good_releases | grep -vxF "$RELEASE" || true; } | awk 'NR == 1')"
[ -z "$PREVIOUS" ] || START_FAILED_HINT="
   退回上一版($PREVIOUS):bash $DEPLOY_DIR/rollback.sh"

bind="$(env_of NGINX_BIND)"; port="$(env_of NGINX_PORT)"; port="${port:-80}"; hops="$(env_of TRUSTED_PROXY_HOPS)"
if [ "${bind:-0.0.0.0}" = 0.0.0.0 ] && [ "${hops:-1}" -ge 2 ]; then
  echo "  ⚠️ nginx 端口 $port 绑在所有网卡上,同时信任了 $hops 层代理(TRUSTED_PROXY_HOPS):能直连这个端口的人可以伪造来源 IP,"
  echo "     绕开限流、写假的审计记录。主机防火墙(ufw / firewalld / 1Panel 的防火墙页)挡不住 docker 发布的端口,只有云安全组能挡。"
  echo "     在本机的 .env.prod 里改(没有 NGINX_BIND 这一行就加上),重新打包部署:"
  echo "       外层代理就在这台服务器上(1Panel)  NGINX_BIND=127.0.0.1"
  echo "       外层代理 / LB 在另一台机器           NGINX_BIND=<这台服务器的内网地址>"
  echo "       nginx 直接对外,前面没有代理          TRUSTED_PROXY_HOPS=1"
fi
step "起数据库,账号对齐到 .env"
start_pg
stop_if_single_tenant
prepare_roles

start_stack

# ── 每日备份的定时任务 ─────────────────────────────────
# 用 systemd timer:关机错过的那次开机后会补跑(Persistent),失败了 systemctl --failed 看得到、日志在 journalctl。
# 没有 systemd 的机器退回 /etc/cron.d。
step "每日备份"
unit="$NAME-backup"
units=(/etc/systemd/system/"$unit".service /etc/systemd/system/"$unit".timer)
if [ "$BACKUP_TIME" = off ]; then
  if [ -d /run/systemd/system ] && [ -e "${units[1]}" ]; then
    systemctl disable --now "$unit.timer" >/dev/null 2>&1 || true
    rm -f "${units[@]}"
    systemctl daemon-reload
  fi
  rm -f "/etc/cron.d/$unit"
  echo "  已关(BACKUP_TIME=off);手动备份:bash $DEPLOY_DIR/backup.sh"
elif [ -d /run/systemd/system ]; then
  cat >"${units[0]}" <<EOF
[Unit]
Description=$NAME 备份(数据库 + 文件)
After=docker.service

[Service]
Type=oneshot
ExecStart=/usr/bin/env bash $DEPLOY_DIR/backup.sh
Nice=10
IOSchedulingClass=idle
EOF
  cat >"${units[1]}" <<EOF
[Unit]
Description=每天 $BACKUP_TIME 备份 $NAME

[Timer]
OnCalendar=*-*-* $BACKUP_TIME:00
RandomizedDelaySec=5m
Persistent=true

[Install]
WantedBy=timers.target
EOF
  chmod 644 "${units[@]}"
  rm -f "/etc/cron.d/$unit"
  systemctl daemon-reload
  systemctl enable --now "$unit.timer" >/dev/null 2>&1 || die "装定时任务失败:systemctl status $unit.timer"
  echo "  每天 $BACKUP_TIME(systemd 定时任务 $unit.timer;结果:journalctl -u $unit)"
elif [ -d /etc/cron.d ]; then
  echo "${BACKUP_TIME#*:} ${BACKUP_TIME%:*} * * * root bash $DEPLOY_DIR/backup.sh >$DEPLOY_DIR/backup.log 2>&1" >"/etc/cron.d/$unit"
  chmod 644 "/etc/cron.d/$unit"
  echo "  每天 $BACKUP_TIME(/etc/cron.d/$unit;上次的输出:$DEPLOY_DIR/backup.log)"
else
  echo "  ⚠️ 这台机器没有 systemd 也没有 /etc/cron.d,定时任务没装上:自己定时执行 bash $DEPLOY_DIR/backup.sh"
fi
backup_dir="$(backup_directory)"
mkdir -p "$backup_dir"
if [ "$(stat -c %d "$backup_dir")" = "$(stat -c %d data)" ]; then
  echo "  ⚠️ 备份目录 $backup_dir 和数据在同一个磁盘分区:盘坏了一起没。换到另一块盘(.env.prod 的 BACKUP_DIR),或者再同步一份到别的机器"
fi

# ── 收集服务器状况的定时任务 ───────────────────────────
# 后台「系统监控」的「服务器」页要的数据,每分钟一次(见 host-report.sh 的文件头)。
step "收集服务器状况(后台监控页用)"
unit="$NAME-host-report"
units=(/etc/systemd/system/"$unit".service /etc/systemd/system/"$unit".timer)
if [ -d /run/systemd/system ]; then
  # 一分钟一次,「开始」「结束」不用都记进系统日志(LogLevelMax);脚本平时不出声,出声就是报错(SyslogLevel)
  cat >"${units[0]}" <<EOF
[Unit]
Description=$NAME 收集服务器状况
After=docker.service

[Service]
Type=oneshot
ExecStart=/usr/bin/env bash $DEPLOY_DIR/host-report.sh
Nice=10
IOSchedulingClass=idle
SyslogLevel=err
LogLevelMax=warning
EOF
  cat >"${units[1]}" <<EOF
[Unit]
Description=每分钟收集一次服务器状况($NAME)

[Timer]
OnCalendar=*-*-* *:*:00
AccuracySec=5s

[Install]
WantedBy=timers.target
EOF
  chmod 644 "${units[@]}"
  rm -f "/etc/cron.d/$unit"
  systemctl daemon-reload
  systemctl enable --now "$unit.timer" >/dev/null 2>&1 || die "装定时任务失败:systemctl status $unit.timer"
  echo "  每分钟一次(systemd 定时任务 $unit.timer)"
elif [ -d /etc/cron.d ]; then
  echo "* * * * * root bash $DEPLOY_DIR/host-report.sh >$DEPLOY_DIR/host-report.log 2>&1" >"/etc/cron.d/$unit"
  chmod 644 "/etc/cron.d/$unit"
  echo "  每分钟一次(/etc/cron.d/$unit)"
else
  echo "  ⚠️ 没有 systemd 也没有 /etc/cron.d:监控页的「服务器」不会更新,要的话自己定时执行 bash $DEPLOY_DIR/host-report.sh"
fi
# 马上来一份,不用等下一分钟。它出错不算部署失败:网站已经好了
bash ./host-report.sh || echo "  ⚠️ 没收集成(上面是报错),监控页的「服务器」没有数据;网站不受影响"

record_release release
finish_release

echo
"${COMPOSE[@]}" ps
echo
echo "✅ 部署完成($(sed -n 's/^stack: //p' VERSION))"
echo "  后台:http://<服务器>:$port/admin(HTTPS 和域名由前面的 1Panel / LB 负责,cookie 带 Secure,必须走 HTTPS 才能登录)"
echo "  目录:$DEPLOY_DIR(数据在 data/;compose 命令:cd $DEPLOY_DIR && $COMPOSE_HINT ps)"
echo "  退回上一版:bash $DEPLOY_DIR/rollback.sh;备份:bash $DEPLOY_DIR/backup.sh;从备份恢复:bash $DEPLOY_DIR/restore.sh <备份目录>"
if [ -n "${DEPLOY_UPLOAD_DIR:-}" ]; then
  echo "  ⚠️ 上传的部署包里有明文 .env 和私钥,用不到了,删掉:rm -rf $DEPLOY_UPLOAD_DIR"
fi
