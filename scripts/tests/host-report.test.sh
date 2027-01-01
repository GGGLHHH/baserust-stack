#!/usr/bin/env bash
# host-report.sh 的测试:假的 docker 和 /proc,核对写出来的 host.json。要 psql(借它解析 JSON)和 GNU 或 busybox 的常用命令,
# 由 run-all.sh 在 postgres 镜像里跑。
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
fails=0
check() { # $1=说明 $2=期望 $3=实际
  if [ "$2" = "$3" ]; then echo "  ok   $1"; else echo "  FAIL $1:期望 [$2],实际 [$3]"; fails=$((fails + 1)); fi
}

D="$WORK/deploy"; export HOST_REPORT_PROC="$WORK/proc"
mkdir -p "$D/data/postgres" "$D/data/minio" "$WORK/backup" "$WORK/docker/containers" "$WORK/bin" "$HOST_REPORT_PROC/net"
cp "$HERE/../prod/lib.sh" "$HERE/../prod/host-report.sh" "$D/"
touch "$D/docker-compose.prod.yml" "$D/compose.web.yml"
printf 'COMPOSE_PROJECT_NAME=demo\nBACKUP_DIR=%s\n' "$WORK/backup" >"$D/.env"
head -c 3000000 /dev/zero >"$D/data/minio/file"
head -c 1000000 /dev/zero >"$WORK/backup/dump"

cat >"$WORK/bin/docker" <<EOF
#!/usr/bin/env bash
case "\$1 \$*" in
  info*) echo "$WORK/docker" ;;
  ps*) echo aaa; echo bbb; echo ccc; echo ddd ;;
  stats*) echo 'aaa 12.50% 41.5MiB / 320MiB'; echo 'bbb 0.00% 1.5GiB / 7.6GiB' ;;
  inspect*)
    echo 'bbb pg unless-stopped running healthy 2026-12-29T01:00:00.123456789Z 0 false 0'
    echo 'aaa app unless-stopped running unhealthy 2026-12-31T01:00:00Z 2 true 335544320'
    echo 'ccc migrate no exited none 2026-12-31T01:00:00Z 0 false 0'
    echo 'ddd redis unless-stopped exited none 2026-12-31T01:00:00Z 0 false 536870912' ;;
esac
EOF
chmod +x "$WORK/bin/docker"
export PATH="$WORK/bin:$PATH"

proc() { # $1=user $2=idle $3=eth0 收 $4=eth0 发
  printf 'cpu  %s 0 0 %s 0 0 0 0 0 0\ncpu0 1\ncpu1 1\nbtime 1767000000\n' "$1" "$2" >"$HOST_REPORT_PROC/stat"
  printf 'MemTotal: 1000 kB\nMemFree: 1 kB\nMemAvailable: 750 kB\n' >"$HOST_REPORT_PROC/meminfo"
  printf 'Inter-|\n face |\n    lo: 999999 0 0 0 0 0 0 0 999999 0\n  eth0: %s 0 0 0 0 0 0 0 %s 0\nveth12: 999999 0 0 0 0 0 0 0 999999 0\n' "$3" "$4" >"$HOST_REPORT_PROC/net/dev"
}
json() { psql -X -qAt -v doc="$(cat "$D/data/host-report/host.json")" <<<"select (:'doc'::jsonb) #>> '{$1}'"; }

echo "▶ 第一次:没有上一次可比,占用率和网速是空的"
proc 100 100 1000 1000
bash "$D/host-report.sh"
check "CPU 占用是空的" "" "$(json cpu_percent)"
check "网速是空的" "" "$(json network_received_bytes)"
check "核数" 2 "$(json cpu_count)"
check "开机时间" 2025-12-29T09:20:00Z "$(json booted_at)"
check "内存:用掉的不含能腾出来的缓存" "1024000 256000" "$(json memory_total_bytes) $(json memory_used_bytes)"
check "没设备份时间就是缺省的" 03:30 "$(json backup_time)"
check "容器里的应用读得到(不是 root)" "755 644" "$(stat -c %a "$D/data/host-report") $(stat -c %a "$D/data/host-report/host.json")"
check "备份在同一块盘上,不另外列" "" "$(json backup_disk)"
check "磁盘被什么占了:备份、上传的文件算得出来" "yes yes" \
  "$([ "$(json disk_usage,0,bytes)" -ge 900000 ] && echo yes) $([ "$(json disk_usage,1,bytes)" -ge 2900000 ] && echo yes)"

echo "▶ 容器"
check "一次性的不算,按名字排" "app pg redis " "$(for i in 0 1 2 3; do json "containers,$i,name"; done | tr '\n' ' ' | sed 's/  *$/ /')"
check "健康检查没过 / 在跑 / 停了" "unhealthy running stopped" "$(json containers,0,state) $(json containers,1,state) $(json containers,2,state)"
check "占用" "12.50 43515904 335544320" "$(json containers,0,cpu_percent) $(json containers,0,memory_bytes) $(json containers,0,memory_limit_bytes)"
check "重启次数、内存超限" "2 true" "$(json containers,0,restarts) $(json containers,0,out_of_memory)"
check "没设上限的是空" "1610612736 " "$(json containers,1,memory_bytes) $(json containers,1,memory_limit_bytes)"
check "停了的没有占用" "" "$(json containers,2,cpu_percent)"

echo "▶ 第二次:和上一次相减"
awk '{ $1 -= 10; print }' "$D/data/host-report/.state" >"$WORK/state"
cat "$WORK/state" >"$D/data/host-report/.state"
proc 130 170 21000 6000
bash "$D/host-report.sh"
check "CPU:忙的 30 / 总共 100" 30.0 "$(json cpu_percent)"
received="$(json network_received_bytes)"
check "网速按真正隔了几秒算(约 10 秒),只算真网卡" yes "$([ "$received" -ge 1500 ] && [ "$received" -le 2000 ] && echo yes || echo "$received")"

echo "▶ 重启过:累计数变小,这一次不算"
proc 1 1 5 5
bash "$D/host-report.sh"
check "CPU 和网速是空的" " " "$(json cpu_percent) $(json network_received_bytes)"

echo "▶ 记录"
cd "$D"
# shellcheck source=scripts/prod/lib.sh
. ./lib.sh
echo 'stack: abc1234 (有未提交改动)' >VERSION
for _ in $(seq 205); do record_release release; done
check "只留最近 200 行" 200 "$(wc -l <data/host-report/releases.jsonl | tr -d ' ')"
check "带提交号" '"kind":"release","label":"abc1234"}' "$(tail -n 1 data/host-report/releases.jsonl | sed 's/.*"kind"/"kind"/')"
check "原因里的引号、换行、反斜杠不会弄坏 JSON" 'a "b" \c d' "$(psql -X -qAt -v doc="$(json_string 'a "b" \c
d')" <<<"select :'doc'::jsonb #>> '{}'")"
echo 'BACKUP_TIME=off' >>.env
bash ./host-report.sh
check "关了定时备份" "" "$(json backup_time)"

[ "$fails" -eq 0 ] || { echo "✗ $fails 项没过"; exit 1; }
echo "✓ 全部通过"
