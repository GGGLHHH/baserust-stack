#!/usr/bin/env bash
# 网关配置(baserust/nginx.conf、deploy/nginx.conf)的回归测试:真起一个 nginx,后面接桩上游,
# 查这几件事 —— 请求按前缀分到哪个上游、请求体上限、超限时回什么、到 MinIO 的连接复不复用、什么压缩、静态资源存在网关对不对、
# 换了后端容器后多久跟上。最后验一下外层代理的参考配置(deploy/prod/outer-nginx.conf.example)。
#   bash scripts/tests/nginx-gateway.test.sh        (要 docker;Git Bash 也行)
#   NGINX_IMAGE=nginx:<版本> …                      换 nginx 版本(缺省取 baserust/docker-compose.prod.yml 里钉的那个)
#
# 开发环境和 e2e 都不经 nginx(vite 代理直连后端、单进程内嵌 idm),这一层配错了只有生产才看得到:
#   - 经 API 的上传(头像、/contents/upload)后端收到 10 MiB,nginx 默认只放 1 MB —— 不放开就被这一层拦掉;
#   - nginx 自己拒掉的请求也要回统一错误体 {code,error},前端不用另认一套 HTML 错误页;
#   - idm 的路由(三组 /auth/ 前缀、/admin/platform/)要分到 idm,别的 /api/ 到 app,/health 到 app;
#   - 静态资源只有这一层存着,存错了(把页面、404、别人的那份压缩发出去)后端和前端的测试都看不到。
# 容器、网络都以 brs-nginx-test-<进程号> 开头,结束时(含失败)按 ID 删掉。
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STACK="$(cd "$HERE/../.." && pwd)"
IMAGE="${NGINX_IMAGE:-$(sed -n 's/^ *image: *\(nginx:[^ ]*\).*/\1/p' "$STACK/baserust/docker-compose.prod.yml" | head -n 1)}"
[ -n "$IMAGE" ] || { echo "baserust/docker-compose.prod.yml 里没找到 nginx 镜像"; exit 1; }
export MSYS_NO_PATHCONV=1   # Git Bash 别把容器里的路径改写成 Windows 路径

PREFIX="brs-nginx-test-$$"
WORK="$(mktemp -d)"
NET=""
CONTAINERS=()
cleanup() {
  for c in ${CONTAINERS[@]+"${CONTAINERS[@]}"}; do docker rm -f "$c" >/dev/null 2>&1 || true; done
  if [ -n "$NET" ]; then docker network rm "$NET" >/dev/null 2>&1 || true; fi
  rm -rf "$WORK"
}
trap cleanup EXIT

fails=0
check() { # $1=说明 $2=期望 $3=实际
  if [ "$2" = "$3" ]; then echo "  ok   $1"; else echo "  FAIL $1:期望 $2,实际 $3"; fails=$((fails + 1)); fi
}

# 起一个 nginx 容器,配置从标准输入的 tar 流放进去(不挂载本机路径:Git Bash 和 CI 同一种写法)。
start_nginx() { # $1=容器名 $2=配置文件;其余 = docker create 的参数。输出容器 ID
  local name="$1" conf="$2" id
  shift 2
  mkdir -p "$WORK/$name"
  cp "$conf" "$WORK/$name/nginx.conf"
  id="$(docker create --name "$name" --network "$NET" "$@" "$IMAGE")"
  tar -C "$WORK/$name" -cf - nginx.conf | docker cp - "$id:/etc/nginx/" >/dev/null
  docker start "$id" >/dev/null
  echo "$id"
}

# 桩上游:应答里带上自己是谁、收到的请求体多大、是第几条连接;/api/v1/backend-413 模拟后端自己拒绝过大的上传。
# /assets/ 照前端的样子:成功的都标 immutable(渲染出来的页面也一样),找不到的不标;请求认得的编码时才回 Vary。
# 应答里的编号每个请求都不同:两次拿到同一个编号 = 第二次没到上游。编号后面是上游收到的 Accept-Encoding。
stub_conf() { # $1=角色
  local long
  long="$(printf '%2000s' '' | tr ' ' x)"
  cat >"$WORK/stub-$1.conf" <<EOF
events {}
http {
    client_max_body_size 0;
    map \$http_accept_encoding \$vary { default ""; ~br|gzip Accept-Encoding; }
    server {
        listen 8080; listen 3000; listen 9000;
        location = /api/v1/long.json { default_type application/json; return 200 '{"text":"$long"}'; }
        location = /api/v1/events { default_type text/event-stream; return 200 'data: $long'; }
        location ~ ^/assets/.*\.js\$ {
            default_type text/javascript;
            add_header Cache-Control "public, max-age=31536000, immutable";
            add_header Vary \$vary;
            return 200 '\$request_id \$http_accept_encoding';
        }
        location = /assets/page {
            default_type "text/html; charset=utf-8";
            add_header Cache-Control "public, max-age=31536000, immutable";
            return 200 '\$request_id';
        }
        location = /assets/by-cookie.js {
            default_type text/javascript;
            add_header Cache-Control "public, max-age=31536000, immutable";
            add_header Vary Cookie;
            return 200 '\$request_id';
        }
        location = /assets/big.js {
            default_type text/javascript;
            add_header Cache-Control "public, max-age=31536000, immutable";
            add_header X-Request \$request_id;
            alias /tmp/big;
        }
        location /assets/ { return 404 '\$request_id'; }
        # 就绪检查:容器里有 /tmp/down 就回 503(模拟数据库挂了)
        location = /readyz {
            default_type application/json;
            if (-f /tmp/down) { return 503 '{"status":"unavailable","checks":{"db_app":{}}}'; }
            return 200 '{"status":"ok","checks":{"db_app":{}}}';
        }
        location = /api/v1/backend-413 {
            default_type application/json;
            return 413 '{"code":"payload_too_large","error":"from backend"}';
        }
        location / {
            default_type application/json;
            return 200 '{"who":"$1","port":"\$server_port","len":"\$content_length","connection":"\$connection","from":"\$http_x_forwarded_for"}';
        }
    }
}
EOF
  echo "$WORK/stub-$1.conf"
}

# 在网关容器里发请求。输出两行:「状态码 内容类型」和响应体。
# Expect 头清掉:浏览器不发 100-continue,请求体是直接跟上来的,超限时 nginx 要在对方还在发的时候应答。
req() { # $1=方法 $2=路径 $3=请求体字节数(0 = 不带)
  docker exec "$GW" sh -c '
    if [ "$3" -gt 0 ]; then
      head -c "$3" /dev/zero >/tmp/body
      curl -sS -o /tmp/resp -w "%{http_code} %{content_type}\n" -X "$1" -H "Expect:" \
        -H "Content-Type: application/octet-stream" --data-binary @/tmp/body "http://127.0.0.1$2"
    else
      curl -sS -o /tmp/resp -w "%{http_code} %{content_type}\n" -X "$1" "http://127.0.0.1$2"
    fi
    cat /tmp/resp; echo' sh "$1" "$2" "$3" 2>&1
}
status_of() { sed -n '1s/ .*//p' <<<"$1"; }
type_of() { sed -n '1s/^[0-9]* //p' <<<"$1"; }
body_of() { sed -n '2p' <<<"$1"; }
who_of() { body_of "$1" | sed -n 's/.*"who":"\([a-z]*\)".*/\1/p'; }
len_of() { body_of "$1" | sed -n 's/.*"len":"\([0-9]*\)".*/\1/p'; }
gw_curl() { docker exec "$GW" curl -s "$@"; }
same() { if [ "$1" = "$2" ]; then echo same; else echo different; fi; }
security_headers() { tr -d '\r' | grep -E '^(Content-Security-Policy|X-|Referrer-Policy|Permissions-Policy)' | sort; }

MB=$((1024 * 1024))
TOO_LARGE='{"code":"payload_too_large","error":"Payload too large"}'

# 静态资源的缓存放在内存盘上:照生产叠加层里写的挂,路径要和 nginx.conf 里的对得上
CACHE_PATH="$(sed -n 's/^ *proxy_cache_path \([^ ]*\) .*keys_zone=assets:.*/\1/p' "$STACK/deploy/nginx.conf")"
cache_mount() { sed -n "s#^ *- \($CACHE_PATH:size=.*\)#\1#p" "$STACK/$1"; }

suite() { # $1=配置文件 $2=「/」该到哪(web = 转给前端容器;404 = 没有前端)
  local conf="$1" root_expect="$2" out c mount=()
  [ "$root_expect" != web ] || mount=(--tmpfs "$(cache_mount deploy/prod/compose.web.yml)")
  echo "▶ ${conf#"$STACK"/}"
  NET="$PREFIX-net"
  docker network create "$NET" >/dev/null
  for role in app idm web minio; do
    CONTAINERS+=("$(start_nginx "$PREFIX-$role" "$(stub_conf "$role")" --network-alias "$role")")
  done
  # --dns 指到不通的地址:容器名查不到时 Docker DNS 往外问不到,回 SERVFAIL(最后一节要用)。容器名照常能解析。
  GW="$(start_nginx "$PREFIX-gw" "$conf" --dns 127.0.0.1 ${mount[@]+"${mount[@]}"})"
  CONTAINERS+=("$GW")
  # 等网关能把请求转到上游(upstream 的 resolve 要等第一次 DNS 解析)
  for _ in $(seq 1 50); do
    [ "$(status_of "$(req GET /health 0)")" = 200 ] && break
    sleep 0.2
  done

  echo "  -- 分流"
  check "/health → app" app "$(who_of "$(req GET /health 0)")"
  check "/api/v1/admin/widgets → app" app "$(who_of "$(req GET /api/v1/admin/widgets 0)")"
  check "/api/v1/frontend/profile → app" app "$(who_of "$(req GET /api/v1/frontend/profile 0)")"
  check "/api/v1/public/auth/login → idm" idm "$(who_of "$(req POST /api/v1/public/auth/login 16)")"
  check "/api/v1/frontend/auth/me → idm" idm "$(who_of "$(req GET /api/v1/frontend/auth/me 0)")"
  check "/api/v1/admin/auth/users → idm" idm "$(who_of "$(req GET /api/v1/admin/auth/users 0)")"
  check "/api/v1/admin/platform/tenants → idm" idm "$(who_of "$(req GET /api/v1/admin/platform/tenants 0)")"
  check "/content/x → minio" minio "$(who_of "$(req GET /content/x 0)")"
  out="$(req GET / 0)"
  if [ "$root_expect" = web ]; then
    check "/ → web" web "$(who_of "$out")"
  else
    check "/ → 404(没有前端)" 404 "$(status_of "$out")"
  fi

  echo "  -- 请求体上限"
  out="$(req POST /api/v1/frontend/profile/avatar $((MB * 3 / 2)))"
  check "app:1.5 MB 的上传放行,请求体完整到达" "200 app $((MB * 3 / 2))" "$(status_of "$out") $(who_of "$out") $(len_of "$out")"
  out="$(req POST /api/v1/frontend/contents/upload $((MB * 9)))"
  check "app:9 MB 的上传放行" "200 app" "$(status_of "$out") $(who_of "$out")"
  out="$(req POST /api/v1/admin/users/u1/avatar $((MB * 9)))"
  check "app:9 MB 的上传放行(后台代传头像,资料和头像归 app)" "200 app" "$(status_of "$out") $(who_of "$out")"
  out="$(req PUT /api/v1/admin/auth/users/u1 $((MB * 9)))"
  check "idm:9 MB 仍交给后端判" "200 idm" "$(status_of "$out") $(who_of "$out")"
  out="$(req POST /api/v1/frontend/contents/upload $((MB * 11)))"
  check "app:11 MB 仍交给后端判(它回统一错误体)" "200 app" "$(status_of "$out") $(who_of "$out")"
  out="$(req POST /api/v1/frontend/contents/upload $((MB * 13)))"
  check "app:13 MB 被 nginx 拒,状态码 413" 413 "$(status_of "$out")"
  check "app:13 MB 的应答是 JSON" application/json "$(type_of "$out")"
  check "app:13 MB 的应答是统一错误体" "$TOO_LARGE" "$(body_of "$out")"
  out="$(req PUT /api/v1/admin/auth/users/u1 $((MB * 13)))"
  check "idm:13 MB 被 nginx 拒,统一错误体" "413 $TOO_LARGE" "$(status_of "$out") $(body_of "$out")"
  out="$(req PUT /content/big $((MB * 40)))"
  check "presign 直传:40 MB 放行" "200 minio" "$(status_of "$out") $(who_of "$out")"
  out="$(req PUT /content/big $((MB * 60)))"
  check "presign 直传:60 MB 被 nginx 拒,统一错误体" "413 $TOO_LARGE" "$(status_of "$out") $(body_of "$out")"
  out="$(req POST /api/v1/backend-413 1024)"
  check "后端自己回的 413 原样透传" '413 {"code":"payload_too_large","error":"from backend"}' "$(status_of "$out") $(body_of "$out")"

  echo "  -- 到 MinIO 的长连接"
  # 两个地址写在一条 curl 里:同一条客户端连接 = 同一个工作进程(空闲连接是每个工作进程各存各的)
  check "连着取两个文件,用的是同一条到 MinIO 的连接" 1 \
    "$(gw_curl http://127.0.0.1/content/a http://127.0.0.1/content/b | grep -o '"connection":"[0-9]*"' | sort -u | wc -l | tr -d ' ')"

  echo "  -- 压缩"
  encoding_of() { gw_curl -o /dev/null -D - "$@" | tr -d '\r' | sed -n 's/^Content-Encoding: //p'; }
  check "JSON:HTTP/1.1 压" gzip "$(encoding_of -H 'Accept-Encoding: gzip' http://127.0.0.1/api/v1/long.json)"
  check "JSON:外层用 HTTP/1.0 连进来也压" gzip "$(encoding_of --http1.0 -H 'Accept-Encoding: gzip' http://127.0.0.1/api/v1/long.json)"
  check "JSON:没说要压缩就不压" "" "$(encoding_of --http1.0 http://127.0.0.1/api/v1/long.json)"
  check "事件流不压(1.1 和 1.0)" "" "$(encoding_of -H 'Accept-Encoding: gzip' http://127.0.0.1/api/v1/events)$(encoding_of --http1.0 -H 'Accept-Encoding: gzip' http://127.0.0.1/api/v1/events)"

  if [ "$root_expect" = web ]; then
    echo "  -- 静态资源存在网关"
    asset() { gw_curl -H "Accept-Encoding: $2" "http://127.0.0.1$1"; }
    stored() { same "$(asset "$1" br)" "$(asset "$1" br)"; }
    check "缓存在内存盘上(生产、开发两份 compose 挂的一样)" "tmpfs $(cache_mount deploy/prod/compose.web.yml)" \
      "$(docker exec "$GW" df "$CACHE_PATH" | awk 'NR == 2 { print $1 }') $(cache_mount deploy/baserust.override.yml)"
    out="$(asset /assets/a.js '')"   # 先来一个不要压缩的(curl、监控)
    c="$(asset /assets/a.js 'gzip, br')"
    check "要压缩的拿到自己那份,不是前一个人的;前端收到的是归好的编码" "different br" "$(same "$out" "$c") ${c#* }"
    check "第二次取:网关直接给,不到前端" same "$(same "$c" "$(asset /assets/a.js 'gzip, br')")"
    check "带参数(?v=2)也是同一份,绕不过去" same "$(same "$c" "$(asset '/assets/a.js?v=2' 'gzip, br')")"
    check "换着花样写 Accept-Encoding 也是同一份,存不出新的来" "same same" \
      "$(same "$c" "$(asset /assets/a.js 'zstd,br , x-1')") $(same "$out" "$(asset /assets/a.js 'gzip;q=1, x-2')")"
    check "不要压缩的那份也还在,没被顶掉" same "$(same "$out" "$(asset /assets/a.js '')")"
    check "写法不规矩的地址不存(Node 把 x\\..\\a.js 当成 a.js)" different "$(stored /assets/x%5C..%5Ca.js)"
    check "页面(text/html)不存,哪怕标了 immutable" different "$(stored /assets/page)"
    check "随 Cookie 变的不存" different "$(stored /assets/by-cookie.js)"
    check "404 不存" different "$(stored /assets/gone.css)"
    docker exec "$PREFIX-web" sh -c 'head -c 1000000 /dev/zero >/tmp/big'
    request_of() { gw_curl -o /dev/null -D - -w '%{size_download}' "http://127.0.0.1$1" | tr -d '\r' | sed -n -e 's/^X-Request: //p' -e '$p' | tr '\n' ' '; }
    out="$(request_of /assets/big.js)"
    check "1 MB 以上的不存,完整给出去" "different 1000000" "$(same "$out" "$(request_of /assets/big.js)") $(cut -d' ' -f2 <<<"$out")"
    check "/assets 不会被网关跳转到 /assets/" "200 web" "$(status_of "$(req GET /assets 0)") $(who_of "$(req GET /assets 0)")"
    out="$(gw_curl -o /dev/null -D - http://127.0.0.1/ | security_headers)"
    check "五个安全响应头和首页一样" "5 same" \
      "$(wc -l <<<"$out" | tr -d ' ') $(same "$out" "$(gw_curl -o /dev/null -D - http://127.0.0.1/assets/a.js | security_headers)")"
  fi

  echo "  -- 就绪入口(给外部监控)"
  out="$(req GET /ready 0)"
  check "/ready:app 和 idm 都就绪 → 200,不带细节" "200 ok" "$(status_of "$out") $(body_of "$out")"
  for role in app idm; do
    req GET /ready 0 >/dev/null   # 先存一份「就绪」的结果
    docker exec "$PREFIX-$role" touch /tmp/down
    check "/ready:3 秒内用缓存的结果,带参数也一样" 200 "$(status_of "$(req GET "/ready?x=$role" 0)")"
    sleep 4
    out="$(req GET /ready 0)"
    check "/ready:$role 没就绪 → 503,不带细节" "503 unavailable" "$(status_of "$out") $(body_of "$out")"
    docker exec "$PREFIX-$role" rm /tmp/down
    sleep 4
  done
  check "/ready:恢复后又是 200" 200 "$(status_of "$(req GET /ready 0)")"
  check "/_ready/app 不对外" 404 "$(status_of "$(req GET /_ready/app 0)")"

  echo "  -- 网关自己的存活探针"
  check "/nginx-health 容器内可达" 200 "$(status_of "$(req GET /nginx-health 0)")"
  check "/nginx-health 容器外不可达" 404 "$(docker exec "$PREFIX-app" curl -s -o /dev/null -w '%{http_code}' "http://$PREFIX-gw/nginx-health")"

  echo "  -- 换 app 容器时正好撞上解析失败"
  docker rm -f "${CONTAINERS[0]}" >/dev/null
  CONTAINERS[0]="$(docker run -d --name "$PREFIX-fill" --network "$NET" "$IMAGE" sleep 600)"   # 占住旧 IP,新容器换一个
  local seen=no recovered=no start
  for _ in $(seq 1 60); do
    if docker logs "$GW" 2>&1 | grep 'app could not be resolved' >/dev/null; then seen=yes; break; fi
    sleep 0.5
  done
  check "旧容器没了,nginx 解析失败过一次" yes "$seen"
  CONTAINERS+=("$(start_nginx "$PREFIX-app2" "$(stub_conf app)" --network-alias app)")
  start=$SECONDS
  while [ $((SECONDS - start)) -lt 10 ]; do
    if [ "$(docker exec "$GW" curl -s -o /dev/null -m 2 -w '%{http_code}' http://127.0.0.1/health || true)" = 200 ]; then recovered=yes; break; fi
    sleep 0.2
  done
  check "新容器起来后 10 秒内恢复(resolver_timeout)" yes "$recovered"

  for c in "${CONTAINERS[@]}"; do docker rm -f "$c" >/dev/null; done
  CONTAINERS=()
  docker network rm "$NET" >/dev/null
  NET=""
}

# 外层代理的参考配置:网关换成桩、证书去掉,别的原样
outer_example() {
  local example="$STACK/deploy/prod/outer-nginx.conf.example" out
  echo "▶ ${example#"$STACK"/}"
  { echo 'events {}'; echo 'http {'; sed -e 's/server 127\.0\.0\.1:8080;/server app:8080;/' -e 's/listen 80;/listen 81;/' -e 's/listen 443 ssl http2;/listen 80;/' -e '/ssl_certificate/d' "$example"; echo '}'; } >"$WORK/outer.conf"
  NET="$PREFIX-net"
  docker network create "$NET" >/dev/null
  CONTAINERS+=("$(start_nginx "$PREFIX-app" "$(stub_conf app)" --network-alias app)")
  GW="$(start_nginx "$PREFIX-outer" "$WORK/outer.conf")"
  CONTAINERS+=("$GW")
  for _ in $(seq 1 50); do gw_curl -o /dev/null http://127.0.0.1/ && break; sleep 0.2; done
  out="$(gw_curl http://127.0.0.1/a http://127.0.0.1/b)"
  check "连着两个请求,用的是同一条到网关的连接" 1 "$(grep -o '"connection":"[0-9]*"' <<<"$out" | sort -u | wc -l | tr -d ' ')"
  check "客户端地址传给网关" 2 "$(grep -o '"from":"127.0.0.1"' <<<"$out" | wc -l | tr -d ' ')"
  check "presign 直传:40 MB 放行" 200 "$(status_of "$(req PUT /content/big $((MB * 40)))")"
  check "HTTP 跳到 HTTPS" "301 https://127.0.0.1/x?y=1" "$(gw_curl -o /dev/null -w '%{http_code} %{redirect_url}' 'http://127.0.0.1:81/x?y=1')"
}

suite "$STACK/baserust/nginx.conf" 404
suite "$STACK/deploy/nginx.conf" web
outer_example

echo
if [ "$fails" -gt 0 ]; then echo "❌ $fails 项不通过"; exit 1; fi
echo "✅ 全部通过"
