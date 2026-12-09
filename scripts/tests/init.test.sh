#!/usr/bin/env bash
# scripts/prod/init.sh 的测试:生成、补缺、分项轮换。只写临时目录,不碰本机的 .env.prod / prod-secrets。
#   bash scripts/tests/init.test.sh        (要 openssl;Git Bash 也行)
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
export ENV_PROD="$WORK/.env.prod" PROD_SECRETS="$WORK/secrets"

fails=0
check() { if [ "$2" = "$3" ]; then echo "  ok   $1"; else echo "  FAIL $1:期望 [$2],实际 [$3]"; fails=$((fails + 1)); fi; }
init() { bash scripts/prod/init.sh "$@" >"$WORK/out" 2>&1; }
val() { sed -n "s/^$1=//p" "${2:-$ENV_PROD}"; }
changed_keys() { diff <(grep -E '^[A-Z]' "$WORK/before") <(grep -E '^[A-Z]' "$ENV_PROD") | sed -n 's/^> \([A-Z0-9_]*\)=.*/\1/p' | sort | tr '\n' ' '; }
key_sum() { cksum <"$PROD_SECRETS/keys/prod-ed25519.pem"; }

echo "▶ 首次生成"
init --name shop --port 8080
check "默认只绑回环,信任两层代理" "127.0.0.1 2 8080" "$(val NGINX_BIND) $(val TRUSTED_PROXY_HOPS) $(val NGINX_PORT)"
check "默认开限流" true "$(val RATE_LIMIT_ENABLED)"
check "没有剩下的 CHANGE-ME" 0 "$(grep -cE '^[A-Z0-9_]+=.*CHANGE-ME' "$ENV_PROD" || true)"
if init --name shop; then rc=0; else rc=$?; fi
check "已有配置时拒绝覆盖" 1 "$rc"
init --name shop --bind 0.0.0.0 --force
check "直接对外:只信任自己这一层 nginx" "0.0.0.0 1" "$(val NGINX_BIND) $(val TRUSTED_PROXY_HOPS)"

echo "▶ --add-missing:补出来的值不改变已有部署的行为"
init --name shop --force
cp "$ENV_PROD" "$WORK/full"
grep -vE '^(NGINX_BIND|RATE_LIMIT_|APP_DB_OWNER_PASSWORD)' "$WORK/full" >"$ENV_PROD"
init --add-missing
check "绑定地址补成原来的行为(留空 = 所有网卡)" "NGINX_BIND=" "$(grep '^NGINX_BIND' "$ENV_PROD")"
check "限流补成原来的行为(关)" false "$(val RATE_LIMIT_ENABLED)"
check "提示人去看" 2 "$(grep -c '看一眼' "$WORK/out")"
check "新账号的密码是随机的" 48 "$(val APP_DB_OWNER_PASSWORD | tr -d '\n' | wc -c | tr -d ' ')"
check "已有的值没动" "$(val IDM_DB_PASSWORD "$WORK/full")" "$(val IDM_DB_PASSWORD)"
init --add-missing
check "再跑一次没有改动" yes "$(grep -q '没有改动' "$WORK/out" && echo yes || echo no)"

echo "▶ --rotate:只换点名的那一类"
cp "$ENV_PROD" "$WORK/before"; jwt="$(key_sum)"
init --rotate minio
check "minio:两对凭据一起换" "MINIO_PASSWORD MINIO_USER S3_ACCESS_KEY S3_SECRET_KEY " "$(changed_keys)"
check "minio:root 账号和 app 用的是同一对" "$(val MINIO_USER) $(val MINIO_PASSWORD)" "$(val S3_ACCESS_KEY) $(val S3_SECRET_KEY)"
cp "$ENV_PROD" "$WORK/before"
init --rotate db
check "db:全部数据库密码,别的不动" "$(grep -oE '^(POSTGRES|[A-Z]+_DB(_OWNER|_SYSTEM)?)_PASSWORD' "$WORK/before" | sort | tr '\n' ' ')" "$(changed_keys)"
check "db / minio 不动 JWT 密钥" "$jwt" "$(key_sum)"
cp "$ENV_PROD" "$WORK/before"
init --rotate jwt
check "jwt:只换密钥文件" "no " "$([ "$jwt" = "$(key_sum)" ] && echo yes || echo no) $(changed_keys)"
if init --rotate all; then rc=0; else rc=$?; fi
check "不认识的类别报错" 1 "$rc"

echo
if [ "$fails" -gt 0 ]; then echo "❌ $fails 项不通过"; exit 1; fi
echo "✅ 全部通过"
