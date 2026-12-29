#!/usr/bin/env bash
# scripts/prod/init.sh 的测试:生成、补缺、分项轮换。只写临时目录,不碰本机的 .env.prod / prod-secrets。
#   bash scripts/tests/init.test.sh        (要 openssl;Git Bash 也行)
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
export ENV_PROD="$WORK/.env.prod" PROD_SECRETS="$WORK/secrets"
# 底座的用例不受项目钩子影响:先指向一个空目录(派生项目自己的 deploy/prod/project.env.template 不掺进来)
export PROJECT_HOOKS_DIR="$WORK/no-hooks"

fails=0
check() { if [ "$2" = "$3" ]; then echo "  ok   $1"; else echo "  FAIL $1:期望 [$2],实际 [$3]"; fails=$((fails + 1)); fi; }
init() { bash scripts/prod/init.sh "$@" >"$WORK/out" 2>&1; }
val() { sed -n "s/^$1=//p" "${2:-$ENV_PROD}"; }
changed_keys() { diff <(grep -E '^[A-Z]' "$WORK/before") <(grep -E '^[A-Z]' "$ENV_PROD") | sed -n 's/^> \([A-Z0-9_]*\)=.*/\1/p' | sort | tr '\n' ' '; }
key_sum() { cksum <"$PROD_SECRETS/keys/prod-ed25519.pem"; }

echo "▶ 首次生成"
init --name shop --port 8081
check "默认只绑回环,信任两层代理;--port 生效" "127.0.0.1 2 8081" "$(val NGINX_BIND) $(val TRUSTED_PROXY_HOPS) $(val NGINX_PORT)"
check "默认开限流" true "$(val RATE_LIMIT_ENABLED)"
check "没有剩下的 CHANGE-ME" 0 "$(grep -cE '^[A-Z0-9_]+=.*CHANGE-ME' "$ENV_PROD" || true)"
check "没有剩下的随机值占位" 0 "$(grep -cE '^[A-Z0-9_]+=.*\{\{' "$ENV_PROD" || true)"
# 运维(1Panel 面板设置)的主密钥:后端要 32 字节的标准 base64,格式不对就起不来
check "运维主密钥是 32 字节的 base64" 32 "$(val OPS_SECRET_KEY | openssl base64 -d -A | wc -c | tr -d ' ')"
SEED="$PROD_SECRETS/seed.prod.toml"
# 只看启用的行:模板里注释掉的示例账号本来就写着 CHANGE_ME
check "seed:启用的账号没有剩下的占位" 0 "$(grep -vE '^[[:space:]]*#' "$SEED" | grep -c 'CHANGE_ME' || true)"
check "seed:有一条启用的默认超管" 1 "$(grep -cE '^platform_roles *= *\["superadmin"\]' "$SEED")"
check "seed:有系统所有者" 1 "$(grep -cE '^platform_roles *= *\["owner"\]' "$SEED")"
super_pw="$(sed -n 's/^.*默认超管账号:[^ ]* \/ \([0-9a-f]*\) .*$/\1/p' "$WORK/out")"
owner_pw="$(sed -n 's/^.*系统所有者账号:[^ ]* \/ \([0-9a-f]*\) .*$/\1/p' "$WORK/out")"
check "打印的默认超管密码是 24 位随机串,且写进了 seed" "24 1" "${#super_pw} $(grep -c "\"$super_pw\"" "$SEED")"
check "打印的系统所有者密码是 24 位随机串,且写进了 seed" "24 1" "${#owner_pw} $(grep -c "\"$owner_pw\"" "$SEED")"
check "两个账号的密码不一样" no "$([ "$super_pw" = "$owner_pw" ] && echo yes || echo no)"
if init --name shop; then rc=0; else rc=$?; fi
check "已有配置时拒绝覆盖" 1 "$rc"
init --name shop --bind 0.0.0.0 --force
check "直接对外:只信任自己这一层 nginx" "0.0.0.0 1" "$(val NGINX_BIND) $(val TRUSTED_PROXY_HOPS)"

echo "▶ --add-missing:补出来的值不改变已有部署的行为"
init --name shop --force
check "不写 --port:8080(80 留给同机的外层代理)" 8080 "$(val NGINX_PORT)"
cp "$ENV_PROD" "$WORK/full"
grep -vE '^(NGINX_BIND|NGINX_PORT|RATE_LIMIT_|APP_DB_OWNER_PASSWORD|OPS_SECRET_KEY|REDIS_PASSWORD)' "$WORK/full" >"$ENV_PROD"
init --add-missing
check "绑定地址补成原来的行为(留空 = 所有网卡)" "NGINX_BIND=" "$(grep '^NGINX_BIND' "$ENV_PROD")"
check "端口补成原来的行为(80,compose 的兜底值)" 80 "$(val NGINX_PORT)"
check "限流补成原来的行为(关)" false "$(val RATE_LIMIT_ENABLED)"
check "提示人去看" 2 "$(grep -c '看一眼' "$WORK/out")"
check "新账号的密码是随机的" 48 "$(val APP_DB_OWNER_PASSWORD | tr -d '\n' | wc -c | tr -d ' ')"
check "补上 Redis 密码(随机,只有字母和数字:要拼进连接地址)" yes "$([[ "$(val REDIS_PASSWORD)" =~ ^[A-Za-z0-9]{24,}$ ]] && echo yes || echo no)"
check "已有的值没动" "$(val IDM_DB_PASSWORD "$WORK/full")" "$(val IDM_DB_PASSWORD)"
check "老配置补上运维主密钥(32 字节的 base64,新生成的)" "32 no" \
  "$(val OPS_SECRET_KEY | openssl base64 -d -A | wc -c | tr -d ' ') $([ "$(val OPS_SECRET_KEY)" = "$(val OPS_SECRET_KEY "$WORK/full")" ] && echo yes || echo no)"
init --add-missing
check "再跑一次没有改动" yes "$(grep -q '没有改动' "$WORK/out" && echo yes || echo no)"

echo "▶ --add-missing:老部署的 seed 没有默认超管 → 补上,随机密码只打印一次"
SEED="$PROD_SECRETS/seed.prod.toml"
cp "$SEED" "$WORK/seed-full"
tr -d '\r' <"$WORK/seed-full" | awk 'BEGIN { RS = ""; ORS = "\n\n" } !/(^|\n)platform_roles *= *\["superadmin"\]/' >"$SEED"
check "(模拟老部署:seed 里没有超管)" 0 "$(grep -cE '^platform_roles *= *\["superadmin"\]' "$SEED" || true)"
cp "$ENV_PROD" "$WORK/before-seed"
init --add-missing
added_pw="$(sed -n 's/^.*补上了默认超管:[^ ]* \/ \([0-9a-f]*\) .*$/\1/p' "$WORK/out")"
check "补上了一条启用的默认超管" 1 "$(grep -cE '^platform_roles *= *\["superadmin"\]' "$SEED")"
check "密码是新的 24 位随机串,写进了 seed" "24 1" "${#added_pw} $(grep -c "\"$added_pw\"" "$SEED")"
check "提示已部署的服务器要在后台建" yes "$(grep -q '已经部署过的服务器不会自动建它' "$WORK/out" && echo yes || echo no)"
check "系统所有者那条没动" 1 "$(grep -cE '^platform_roles *= *\["owner"\]' "$SEED")"
check ".env.prod 没动" same "$(cmp -s "$WORK/before-seed" "$ENV_PROD" && echo same || echo changed)"
check "启用的账号没有剩下的占位" 0 "$(grep -vE '^[[:space:]]*#' "$SEED" | grep -c 'CHANGE_ME' || true)"
init --add-missing
check "再跑一次:seed 不重复补" "1 yes" "$(grep -cE '^platform_roles *= *\["superadmin"\]' "$SEED") $(grep -q '没有改动' "$WORK/out" && echo yes || echo no)"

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

echo "▶ 项目钩子:project.env.template"
matches() { if [[ "$2" =~ $1 ]]; then echo yes; else echo "no($2)"; fi; }
init --name shop --force
check "没有项目模板:.env.prod 里没有项目一节" 0 "$(grep -c '^# ── 项目' "$ENV_PROD" || true)"
grep -oE '^[A-Z0-9_]+=' "$ENV_PROD" | sort >"$WORK/base-keys"
export PROJECT_HOOKS_DIR="$WORK/hooks"
mkdir -p "$PROJECT_HOOKS_DIR"
T="$PROJECT_HOOKS_DIR/project.env.template"
cat >"$T" <<'EOF'
# 转码服务
MEDIA_KEY_SECRET={{random_hex:64}}
TRANSCODER_PASSWORD={{random:32}}
MEDIA_AES_KEY={{random_base64:32}}
TRANSCODER_REDIS_URL=redis://:{{random:8}}@redis:6379/{{random_hex:1}}

TRANSCODER_WORKERS=2
SMS_API_KEY=CHANGE-ME
EOF
init --name shop --force
check "random_hex:64 → 64 个十六进制字符" yes "$(matches '^[0-9a-f]{64}$' "$(val MEDIA_KEY_SECRET)")"
check "random:32 → 32 个字母数字" yes "$(matches '^[A-Za-z0-9]{32}$' "$(val TRANSCODER_PASSWORD)")"
check "random_base64:32 → 32 字节的 base64" 32 "$(val MEDIA_AES_KEY | openssl base64 -d -A | wc -c | tr -d ' ')"
check "同一行几个占位各自生成" yes "$(matches '^redis://:[A-Za-z0-9]{8}@redis:6379/[0-9a-f]$' "$(val TRANSCODER_REDIS_URL)")"
check "没有占位的值原样写" 2 "$(val TRANSCODER_WORKERS)"
check "注释原样带上" 1 "$(grep -c '^# 转码服务$' "$ENV_PROD")"
check "CHANGE-ME 原样留着给人填,并提示" "CHANGE-ME yes" "$(val SMS_API_KEY) $(grep -q '手填.*SMS_API_KEY' "$WORK/out" && echo yes || echo no)"
check "底座的配置项一个不少" "" "$(grep -oE '^[A-Z0-9_]+=' "$ENV_PROD" | sort | comm -23 "$WORK/base-keys" -)"
old="$(val MEDIA_KEY_SECRET)"
init --name shop --force
check "重新生成:随机值也重新生成" no "$([ "$old" = "$(val MEDIA_KEY_SECRET)" ] && echo yes || echo no)"

cp "$ENV_PROD" "$WORK/full"
grep -vE '^(MEDIA_KEY_SECRET|TRANSCODER_WORKERS)=' "$WORK/full" >"$ENV_PROD"
init --add-missing
check "--add-missing:只补缺的两项" "MEDIA_KEY_SECRET TRANSCODER_WORKERS" "$(sed -n 's/^✅ 补上了 2 项://p' "$WORK/out")"
check "--add-missing:补的照样生成随机值" yes "$(matches '^[0-9a-f]{64}$' "$(val MEDIA_KEY_SECRET)")"
check "--add-missing:已有的值没动" "$(val TRANSCODER_PASSWORD "$WORK/full") $(val MEDIA_AES_KEY "$WORK/full")" "$(val TRANSCODER_PASSWORD) $(val MEDIA_AES_KEY)"
check "--add-missing:每个键只有一行" 1 "$(grep -c '^SMS_API_KEY=' "$ENV_PROD")"
init --add-missing
check "--add-missing 再跑一次没有改动" yes "$(grep -q '没有改动' "$WORK/out" && echo yes || echo no)"

cp "$T" "$WORK/good-template"; cp "$ENV_PROD" "$WORK/before"
for bad in 'X={{random_oct:8}}|不认识的占位' 'X={{random:0}}|1–1024' 'X={{random}}|占位写错' 'oops|键=值' \
           'POSTGRES_PASSWORD=x|和底座的配置项重名' 'SMS_API_KEY=x|写了两遍'; do
  { cat "$WORK/good-template"; echo "${bad%|*}"; } >"$T"
  if init --name shop --force; then rc=0; else rc=$?; fi
  check "模板写错(${bad%|*}):报错,.env.prod 不动" "1 yes same" \
    "$rc $(grep -q "${bad#*|}" "$WORK/out" && echo yes || echo no) $(cmp -s "$WORK/before" "$ENV_PROD" && echo same || echo changed)"
done
cp "$WORK/good-template" "$T"

echo
if [ "$fails" -gt 0 ]; then echo "❌ $fails 项不通过"; exit 1; fi
echo "✅ 全部通过"
