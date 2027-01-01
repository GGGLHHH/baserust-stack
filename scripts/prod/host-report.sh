#!/usr/bin/env bash
# 收集这台服务器的状况,给后台「系统监控」的「服务器」页用:CPU、内存、磁盘、网络、本项目的容器。
# 部署时装到部署目录,由定时任务每分钟跑一次;不用手动执行。
#
#   bash host-report.sh               写一份到 data/host-report/host.json
#   bash host-report.sh --dir <部署目录>    缺省是本脚本所在目录
#
# 应用自己看不到整台服务器和别的容器,而让它连 docker 等于把整台机器交给它,所以由这里写文件、应用只读(容器里挂成只读)。
# 文件的样子要和 baserust 的 src/infra/monitor/host_report.rs 对得上,改字段两边一起改。
# 同一个目录里还有 backups.jsonl(backup.sh 写)、releases.jsonl(deploy.sh / rollback.sh 写),见 lib.sh 的 record_event。
[ -n "${BASH_VERSION:-}" ] || exec bash "$0" "$@"
set -euo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=scripts/prod/lib.sh
. "$SELF_DIR/lib.sh"

DIR="$SELF_DIR"
while [ $# -gt 0 ]; do
  case "$1" in
    --dir) DIR="${2:?--dir 后面要跟部署目录}"; shift 2 ;;
    -h|--help) awk 'NR > 1 && !/^#/ { exit } NR > 1 { sub(/^# ?/, ""); print }' "$0"; exit 0 ;;
    *) die "不认识的参数 $1(用 --help 看用法)" ;;
  esac
done
cd "$DIR" || die "进不去 $DIR"
load_project
prepare_host_report
PROC="${HOST_REPORT_PROC:-/proc}"   # 测试时换成假的
STATE="$HOST_REPORT/.state"        # 上一次的累计数,用来算两次之间的
DISK_STATE="$HOST_REPORT/.disk-usage"

# 上一次还没跑完(磁盘很慢时扫目录要很久)就跳过这一次
exec 9>"$HOST_REPORT/.lock"
flock -n 9 || exit 0

now="$(date +%s)"

# ── CPU、网络:累计数,和上一次的相减 ─────────────────────
# /proc/stat 第一行:user nice system idle iowait irq softirq steal;空闲 = idle + iowait
read -r cpu_total cpu_idle < <(awk '$1 == "cpu" { total = 0; for (i = 2; i <= 9; i++) total += $i; print total, $5 + $6; exit }' "$PROC/stat")
# 只算真的网卡:回环、docker 的虚拟网卡会把同一份流量再数一遍
read -r net_in net_out < <(awk -F: 'NR > 2 { gsub(/ /, "", $1); if ($1 !~ /^(lo|docker|br-|veth|virbr|tun|tap|cni|flannel)/) { split($2, f, " "); received += f[1]; sent += f[9] } }
  END { printf "%.0f %.0f\n", received, sent }' "$PROC/net/dev")
cpu_percent=null; net_in_rate=null; net_out_rate=null
if [ -s "$STATE" ] && read -r last_at last_total last_idle last_in last_out <"$STATE" && [ -n "${last_out:-}" ]; then
  # 重启过,累计数会变小:这一次不算
  if [ "$cpu_total" -gt "$last_total" ]; then
    cpu_percent="$(awk -v t=$((cpu_total - last_total)) -v i=$((cpu_idle - last_idle)) 'BEGIN { p = 100 * (t - i) / t; if (p < 0) p = 0; if (p > 100) p = 100; printf "%.1f", p }')"
  fi
  if [ "$now" -gt "$last_at" ] && [ "$net_in" -ge "$last_in" ] && [ "$net_out" -ge "$last_out" ]; then
    net_in_rate=$(((net_in - last_in) / (now - last_at)))
    net_out_rate=$(((net_out - last_out) / (now - last_at)))
  fi
fi
echo "$now $cpu_total $cpu_idle $net_in $net_out" >"$STATE"

booted="$(awk '$1 == "btime" { print $2 }' "$PROC/stat")"
cpus="$(grep -c '^cpu[0-9]' "$PROC/stat")"
read -r mem_total mem_used < <(awk '$1 == "MemTotal:" { t = $2 } $1 == "MemAvailable:" { a = $2 } END { printf "%.0f %.0f\n", t * 1024, (t - a) * 1024 }' "$PROC/meminfo")

# ── 磁盘 ───────────────────────────────────────────────
disk_json() { # $1=目录
  df -Pk "$1" | awk 'NR == 2 { printf "{\"total_bytes\":%.0f,\"used_bytes\":%.0f,\"available_bytes\":%.0f}", $2 * 1024, $3 * 1024, $4 * 1024 }'
}
device_of() { stat -c %d "$1" 2>/dev/null || true; }
backups="$(backup_directory)"
disk="$(disk_json data)"
backup_disk=null
data_device="$(device_of data)"
if [ -d "$backups" ] && [ "$(device_of "$backups")" != "$data_device" ]; then backup_disk="$(disk_json "$backups")"; fi

# 磁盘被什么占了:要把目录扫一遍,一小时一次。只算和数据在同一块盘上的。
# $1=du 的参数:镜像目录要 -x —— 每个在跑的容器都把自己的文件系统挂在里面,不跳过会重复算
bytes_under() { # $1=k 或 kx 其余=目录
  local dir found=() flags="$1"
  shift
  for dir in "$@"; do
    if [ -d "$dir" ] && [ "$(device_of "$dir")" = "$data_device" ]; then found+=("$dir"); fi
  done
  [ "${#found[@]}" -gt 0 ] || { echo 0; return; }
  # 扫的时候文件被删掉会报错,数还是对的
  { du "-sc$flags" "${found[@]}" 2>/dev/null || true; } | awk 'END { printf "%.0f", $1 * 1024 }'
}
if [ ! -s "$DISK_STATE" ] || [ $((now - $(stat -c %Y "$DISK_STATE"))) -ge 3600 ]; then
  docker_root="$(docker info -f '{{.DockerRootDir}}' 2>/dev/null || true)"; docker_root="${docker_root:-/var/lib/docker}"
  used="$(sed 's/.*"used_bytes":\([0-9]*\).*/\1/' <<<"$disk")"
  database="$(bytes_under k data/postgres)"
  uploads="$(bytes_under k data/minio)"
  saved="$(bytes_under k "$backups")"
  logs="$(bytes_under kx "$docker_root/containers")"
  # 镜像:overlay2(老的存储)或 containerd(新装的 Docker 29 起缺省)
  images="$(bytes_under kx "$docker_root/overlay2" "$docker_root/image" "$docker_root/containerd" /var/lib/containerd)"
  other=$((used - database - uploads - saved - logs - images))
  [ "$other" -ge 0 ] || other=0
  printf '[{"kind":"backups","bytes":%s},{"kind":"uploads","bytes":%s},{"kind":"database","bytes":%s},{"kind":"images","bytes":%s},{"kind":"logs","bytes":%s},{"kind":"other","bytes":%s}]\n' \
    "$saved" "$uploads" "$database" "$images" "$logs" "$other" >"$DISK_STATE.new"
  mv "$DISK_STATE.new" "$DISK_STATE"
fi

# ── 容器 ───────────────────────────────────────────────
# 只看常驻的:迁移、建桶这些一次性的跑完就退出,不算停了。
containers=
mapfile -t ids < <(docker ps -aq --filter "label=com.docker.compose.project=$NAME" --filter label=com.docker.compose.oneoff=False)
if [ "${#ids[@]}" -gt 0 ]; then
  # docker stats 自己要采样一两秒;取不到就只少占用这几列
  stats="$(docker stats --no-stream --no-trunc --format '{{.ID}} {{.CPUPerc}} {{.MemUsage}}' "${ids[@]}" 2>/dev/null || true)"
  while read -r id service policy state health started restarts oom limit; do
    [ "$policy" != no ] && [ -n "$policy" ] || continue
    case "$state/$health" in
      running/unhealthy) state=unhealthy ;;
      running/*) state=running ;;
      restarting/*) state=restarting ;;
      *) state=stopped ;;
    esac
    [ "$limit" != 0 ] || limit=null
    # 如 12.50% 41.2MiB / 320MiB
    usage="$(awk -v id="$id" '$1 == id {
      sub(/%/, "", $2); value = $3 + 0; unit = $3; gsub(/[0-9.]/, "", unit)
      scale["B"] = 1; scale["KiB"] = 1024; scale["MiB"] = 1024 ^ 2; scale["GiB"] = 1024 ^ 3; scale["TiB"] = 1024 ^ 4
      if ($2 ~ /^[0-9.]+$/ && unit in scale) printf "%s %.0f", $2, value * scale[unit] }' <<<"$stats")"
    cpu=null; memory=null
    if [ "$state" != stopped ] && [ -n "$usage" ]; then read -r cpu memory <<<"$usage"; fi
    containers+="${containers:+,}{\"name\":\"$service\",\"state\":\"$state\",\"started_at\":\"$started\",\"restarts\":$restarts,\"out_of_memory\":$oom,\"cpu_percent\":$cpu,\"memory_bytes\":$memory,\"memory_limit_bytes\":$limit}"
  # 用 .ID 不用 .Id:后者会让 docker 改按原始 JSON 取值,没有健康检查的容器(如 minio)取 .State.Health 就报错、整行没了
  done < <(docker inspect -f '{{.ID}} {{index .Config.Labels "com.docker.compose.service"}} {{.HostConfig.RestartPolicy.Name}} {{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}} {{.State.StartedAt}} {{.RestartCount}} {{.State.OOMKilled}} {{.HostConfig.Memory}}' "${ids[@]}" 2>/dev/null | sort -k2,2)
fi

time="$(backup_schedule)"
if [ "$time" = off ]; then time=null; else time="\"$time\""; fi

# 先写新文件再改名:应用随时可能在读
cat >"$HOST_REPORT/.host.json.new" <<EOF
{"at":"$(utc "$now")","booted_at":"$(utc "$booted")","cpu_count":$cpus,"cpu_percent":$cpu_percent,"memory_total_bytes":$mem_total,"memory_used_bytes":$mem_used,"network_received_bytes":$net_in_rate,"network_sent_bytes":$net_out_rate,"disk":$disk,"backup_disk":$backup_disk,"disk_usage":$(cat "$DISK_STATE"),"containers":[$containers],"backup_time":$time}
EOF
chmod 644 "$HOST_REPORT/.host.json.new"
mv "$HOST_REPORT/.host.json.new" "$HOST_REPORT/host.json"
