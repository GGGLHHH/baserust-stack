#!/usr/bin/env bash
# 一次性生成生产配置(本机执行,生成的文件都在 .gitignore 里,绝不入库):
#   .env.prod                       生产环境变量,所有密码随机生成;部署时整份覆盖服务器上的 .env
#   prod-secrets/keys/prod-ed25519.pem / .pub.pem   JWT 签发 / 验签密钥对
#   prod-secrets/seed.prod.toml     系统所有者 + 默认超管两个账号(各自随机密码,只在这里打印一次)
#                                   系统所有者在后台任何列表里都看不到,只用来任免超管、看系统监控;日常管理用默认超管
#
#   ./scripts/prod/init.sh                         项目名 baserust,nginx 监听 127.0.0.1:8080
#   ./scripts/prod/init.sh --name shop --port 8081 --domain admin.example.com
#   ./scripts/prod/init.sh --force                 覆盖已有的(⚠️ 换了密码 / 密钥,已部署的服务器要重新部署)
#   ./scripts/prod/init.sh --add-missing           升级用:把模板里新加、.env.prod 还没有的配置项补进去
#                                                  (CHANGE-ME 换成随机密码、随机值占位照样生成),已有的值一个都不动
#   ./scripts/prod/init.sh --rotate jwt|db|minio   只换这一类密钥,别的不动;之后重新打包部署就生效
#                                                  jwt:所有人要重新登录;db:全部数据库账号(含超级用户);minio:对象存储账号
#
#   --name    项目名:compose 项目名、服务器目录 /opt/<名字>/prod、部署包文件名都用它。
#             同一台服务器部署多个项目时,项目名和端口都要不同。
#   --port    服务器上 nginx 的端口,缺省 8080:80 / 443 留给同一台服务器上负责 HTTPS 和域名的外层代理(1Panel)
#   --bind    nginx 端口绑在服务器的哪个地址。缺省 127.0.0.1:外层代理(1Panel)就在这台服务器上,公网连不到这个端口。
#             外层代理在另一台机器 → 内网网卡地址;前面没有代理、直接对外 → 0.0.0.0(同时把 TRUSTED_PROXY_HOPS 设成 1;要用 80 就加 --port 80)
#   --domain  前端域名,写进 CORS 白名单(前后端同源时可不填)
#
# 项目钩子:派生项目有 deploy/prod/project.env.template 时,里面的配置项接在底座的后面写进 .env.prod
# (--add-missing 时只补缺的)。每行「键=值」,值里可以写随机值占位(见下面的 expand_placeholders):
#   MEDIA_KEY_SECRET={{random_hex:64}}
# 写成 CHANGE-ME 的原样留着,要人手填(填好之前 build.sh 不打包)。PROJECT_HOOKS_DIR=<目录> 换个地方找它(测试用)。
# 底座模板(baserust/.env.prod)也用同样的占位,给「不是随便一串密码」的密钥;
# 底座模板里的 CHANGE-ME 则一律换成随机密码。
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

die() { echo "❌ $*" >&2; exit 1; }

NAME=baserust
PORT=8080
BIND=127.0.0.1
DOMAIN=
FORCE=
ADD_MISSING=
ROTATE=
while [ $# -gt 0 ]; do
  case "$1" in
    --name) NAME="${2:?--name 后面要跟项目名}"; shift 2 ;;
    --port) PORT="${2:?--port 后面要跟端口}"; shift 2 ;;
    --bind) BIND="${2:?--bind 后面要跟地址}"; shift 2 ;;
    --domain) DOMAIN="${2:?--domain 后面要跟域名}"; shift 2 ;;
    --force) FORCE=1; shift ;;
    --add-missing) ADD_MISSING=1; shift ;;
    --rotate) ROTATE="${2:?--rotate 后面要跟 jwt / db / minio}"; shift 2 ;;
    -h|--help) awk 'NR > 1 && !/^#/ { exit } NR > 1 { sub(/^# ?/, ""); print }' "$0"; exit 0 ;;
    *) die "不认识的参数 $1(用 --help 看用法)" ;;
  esac
done
[[ "$NAME" =~ ^[a-z][a-z0-9-]*$ ]] || die "项目名只能用小写字母、数字和横线,且以字母开头:$NAME"
[[ "$PORT" =~ ^[0-9]+$ ]] || die "端口不是数字:$PORT"
[[ "$BIND" =~ ^[0-9]+(\.[0-9]+){3}$ ]] || die "--bind 要是 IPv4 地址:$BIND"
[ -z "$ROTATE" ] || [ -z "$FORCE$ADD_MISSING" ] || die "--rotate 不能和 --force / --add-missing 一起用"

ENV_OUT="${ENV_PROD:-.env.prod}"
SECRETS="${PROD_SECRETS:-prod-secrets}"
TEMPLATE=baserust/.env.prod
SEED_TEMPLATE=baserust/seed.prod.toml.example
PROJECT_TEMPLATE="${PROJECT_HOOKS_DIR:-deploy/prod}/project.env.template"
[ -f "$TEMPLATE" ] || die "缺 $TEMPLATE(先 git submodule update --init)"
command -v openssl >/dev/null || die "需要 openssl"

rand() { openssl rand -hex "${1:-24}"; }

# seed 模板里「默认超管」那一段:[[users]] 开头、含 CHANGE_ME_superadmin_password 占位的那一段(按空行分段;
# Windows 上模板可能是 CRLF 检出,先去掉回车)。没有 → 空串(底座太旧)。
superadmin_block() {
  awk 'BEGIN { RS = ""; ORS = "\n" } !found && /\[\[users\]\]/ && /CHANGE_ME_superadmin_password/ { print; found = 1 }' \
    < <(tr -d '\r' <"$SEED_TEMPLATE")
}
# 生成好的 seed 里,密码为 $1 的那条账号的用户名(打印给人看用)
seed_username_for() {
  awk -v pw="$1" -F'"' '/^[[:space:]]*username[[:space:]]*=/ { u = $2 } !found && index($0, pw) { print u; found = 1 }' \
    < <(tr -d '\r' <"$2")
}

# ── 随机值占位(底座模板和项目钩子 project.env.template 都用)──
# 值里的占位换成随机值,同一行可以有几个,每个各生成一次:
#   {{random:N}}         N 个字母和数字(A-Z a-z 0-9),适合密码
#   {{random_hex:N}}     N 个十六进制字符(0-9 a-f)
#   {{random_base64:N}}  N 字节随机数据的 base64(标准字母表,带 = 补位),适合「32 字节密钥,base64 编码」这类
# N 是 1–1024。{{server_ip}} 原样留着,部署时在服务器上填(见 lib.sh 的 fill_server_ip)。别的 {{…}} 都算写错了,报错。
# 结果放在 EXPANDED 里(不用 $(...):里面 die 只退出子 shell,外面照样往下走)。
expand_placeholders() { # $1=值 $2=键 $3=出自哪个模板(这两个报错用,缺省项目模板)
  local v="$1" kind n gen src="${3:-$PROJECT_TEMPLATE}"
  while [[ "$v" =~ \{\{([a-z_0-9]+):([0-9]+)\}\} ]]; do
    kind="${BASH_REMATCH[1]}"; n="$((10#${BASH_REMATCH[2]}))"
    [ "$n" -ge 1 ] && [ "$n" -le 1024 ] || die "$src 的 $2:{{$kind:$n}} 的长度要在 1–1024"
    case "$kind" in
      random)
        gen=
        while [ "${#gen}" -lt "$n" ]; do gen+="$(openssl rand -base64 $((n * 2)) | tr -dc 'A-Za-z0-9')"; done
        gen="${gen:0:n}" ;;
      random_hex) gen="$(openssl rand -hex $(((n + 1) / 2)))"; gen="${gen:0:n}" ;;
      random_base64) gen="$(openssl rand -base64 "$n" | tr -d '\r\n')" ;;
      *) die "$src 的 $2:不认识的占位 {{$kind:…}}(只有 random / random_hex / random_base64)" ;;
    esac
    v="${v/"${BASH_REMATCH[0]}"/"$gen"}"
  done
  case "${v//"{{server_ip}}"/}" in *'{{'*|*'}}'*) die "$src 的 $2:占位写错了(要写成 {{random:32}} 这样):$1" ;; esac
  EXPANDED="$v"
}

# 读项目模板、检查格式,每行一项放进 PROJECT_ITEMS:「key <键>=<值>」或「line <原样的注释 / 空行>」。
# 键不能和底座模板(或 init.sh 自己写的)重名:.env 里同一个键出现两次,哪个生效全看读的人,不如一开始就拦下。
# (不用关联数组:macOS 自带的 bash 3.2 没有)
PROJECT_ITEMS=()
read_project_template() {
  local line key n=0 base_keys seen=" "
  [ -f "$PROJECT_TEMPLATE" ] || return 0
  base_keys=" COMPOSE_PROJECT_NAME DEPLOY_DIR $(sed -n 's/^\([A-Za-z_][A-Za-z0-9_]*\)=.*/\1/p' "$TEMPLATE" | tr -d '\r' | tr '\n' ' ') "
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1)); line="${line%$'\r'}"
    if [[ "$line" =~ ^[[:space:]]*(#.*)?$ ]]; then PROJECT_ITEMS+=("line $line"); continue; fi
    [[ "$line" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]] || die "$PROJECT_TEMPLATE 第 $n 行要写成「键=值」或 # 注释:$line"
    key="${line%%=*}"
    case "$base_keys" in *" $key "*) die "$PROJECT_TEMPLATE 第 $n 行:$key 和底座的配置项重名,换个名字(底座的值改 .env.prod)" ;; esac
    case "$seen" in *" $key "*) die "$PROJECT_TEMPLATE 第 $n 行:$key 写了两遍" ;; esac
    seen+="$key "
    PROJECT_ITEMS+=("key $line")
  done <"$PROJECT_TEMPLATE"
}
# 要人手填的项目配置(值里有 CHANGE-ME),生成 / 补完之后提示
PROJECT_MANUAL=()
project_line() { # $1=模板里的「键=值」:PROJECT_LINE 设成占位换成随机值之后的
  local key="${1%%=*}" v="${1#*=}"
  case "$v" in *CHANGE-ME*) PROJECT_MANUAL+=("$key") ;; esac
  expand_placeholders "$v" "$key"
  PROJECT_LINE="$key=$EXPANDED"
}
manual_hint() {
  [ "${#PROJECT_MANUAL[@]}" -eq 0 ] \
    || echo "  ⚠️ 项目的配置项要你手填(现在是 CHANGE-ME,填好之前 build.sh 不打包):${PROJECT_MANUAL[*]}"
}
gen_jwt_keys() {
  mkdir -p "$SECRETS/keys"
  openssl genpkey -algorithm ed25519 -out "$SECRETS/keys/prod-ed25519.pem" 2>/dev/null
  openssl pkey -in "$SECRETS/keys/prod-ed25519.pem" -pubout -out "$SECRETS/keys/prod-ed25519.pub.pem"
  chmod 600 "$SECRETS/keys/prod-ed25519.pem"
}

# ── 分项轮换 ───────────────────────────────────────────
if [ -n "$ROTATE" ]; then
  [ -f "$ENV_OUT" ] || die "$ENV_OUT 不存在:还没生成过配置"
  case "$ROTATE" in
    jwt) gen_jwt_keys; echo "✅ 换了 JWT 密钥对($SECRETS/keys/)。部署后所有人要重新登录" ;;
    db|minio)
      trap 'rm -f "$ENV_OUT.tmp"' EXIT
      new_user="minio$(rand 8)"; new_secret="$(rand 24)"
      changed=()
      while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"; key="${line%%=*}"
        case "$ROTATE:$line" in
          db:POSTGRES_PASSWORD=*|db:*_DB_PASSWORD=*|db:*_DB_OWNER_PASSWORD=*|db:*_DB_SYSTEM_PASSWORD=*) [[ "$key" = \#* ]] || { line="$key=$(rand 24)"; changed+=("$key"); } ;;
          # MinIO 的 root 账号和 app 用的 S3 凭据必须是同一对
          minio:MINIO_USER=*|minio:S3_ACCESS_KEY=*) line="$key=$new_user"; changed+=("$key") ;;
          minio:MINIO_PASSWORD=*|minio:S3_SECRET_KEY=*) line="$key=$new_secret"; changed+=("$key") ;;
        esac
        printf '%s\n' "$line"
      done <"$ENV_OUT" >"$ENV_OUT.tmp"
      [ "${#changed[@]}" -gt 0 ] || die "$ENV_OUT 里没有要换的项"
      mv -f "$ENV_OUT.tmp" "$ENV_OUT"
      chmod 600 "$ENV_OUT"
      echo "✅ 换了 ${#changed[@]} 项:${changed[*]}" ;;
    *) die "--rotate 只认 jwt / db / minio:$ROTATE" ;;
  esac
  echo "  下一步:重新打包部署(./scripts/prod/build.sh)。部署期间会有短暂中断(旧进程还拿着旧密码)"
  exit 0
fi

read_project_template

# ── 升级:只补缺的配置项 ───────────────────────────────
# 底座加了新配置(如多租户拆出的 owner / system 数据库账号),老的 .env.prod 里没有;--force 会把全部
# 密码和密钥换掉,所以单独补:模板里有、.env.prod 里没有的键追加到末尾,CHANGE-ME 换成随机值。
if [ -n "$ADD_MISSING" ]; then
  [ -z "$FORCE" ] || die "--add-missing 和 --force 不能一起用"
  [ -f "$ENV_OUT" ] || die "$ENV_OUT 不存在:首次生成不要加 --add-missing"
  added=()
  lines=()
  review=()   # 按原来的行为补上、建议看一眼要不要改的
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    [[ "$line" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]] || continue
    key="${line%%=*}"
    grep -q "^$key=" "$ENV_OUT" && continue
    case "$key" in
      # 这两对必须是同一对值(MinIO root 账号 = app 用的 S3 凭据),缺了不能各自随机。
      MINIO_USER|MINIO_PASSWORD|S3_ACCESS_KEY|S3_SECRET_KEY) die "$ENV_OUT 缺 $key:MinIO 凭据要成对,手工补上" ;;
    esac
    case "$line" in
      *=CHANGE-ME*) lines+=("$key=$(rand 24)") ;;
      *=*'{{'*) expand_placeholders "${line#*=}" "$key" "$TEMPLATE"; lines+=("$key=$EXPANDED") ;;
      # 没有这一行的部署跑在 compose 的兜底值 80 上,外层代理也指着它:不能补成模板的 8080
      NGINX_PORT=*) lines+=("NGINX_PORT=80") ;;
      # 这两项的模板值会改变已经在跑的部署:绑回环,「nginx 直接对公网」「外层代理在另一台机器」的就断站;开限流,
      # TRUSTED_PROXY_HOPS 配小了的会所有人共用一个限流键。补成「和没有这一行时一样」,要不要改由人看过再定。
      NGINX_BIND=*) lines+=("NGINX_BIND="); review+=("NGINX_BIND") ;;
      RATE_LIMIT_ENABLED=*) lines+=("RATE_LIMIT_ENABLED=false"); review+=("RATE_LIMIT_ENABLED") ;;
      *) lines+=("$line") ;;
    esac
    added+=("$key")
  done < "$TEMPLATE"
  # 项目模板里的:缺哪个补哪个,占位照样生成随机值
  for item in ${PROJECT_ITEMS[@]+"${PROJECT_ITEMS[@]}"}; do
    [[ "$item" = "key "* ]] || continue
    item="${item#key }"; key="${item%%=*}"
    grep -q "^$key=" "$ENV_OUT" && continue
    project_line "$item"
    lines+=("$PROJECT_LINE")
    added+=("$key")
  done
  # seed:老部署的 seed.prod.toml 里没有默认超管(底座后来才加的)→ 从模板补上那一段,随机密码只打印一次
  SEED_OUT="$SECRETS/seed.prod.toml"
  SUPER_PW=
  if [ -f "$SEED_OUT" ] && ! grep -qE '^[[:space:]]*platform_roles[[:space:]]*=.*"superadmin"' < <(tr -d '\r' <"$SEED_OUT"); then
    block="$(superadmin_block)"
    [ -n "$block" ] || die "seed 模板 $SEED_TEMPLATE 里没有默认超管(CHANGE_ME_superadmin_password),先更新 baserust 子模块"
    SUPER_PW="$(rand 12)"
    {
      echo
      echo "# ── 由 scripts/prod/init.sh --add-missing 于 $(date '+%Y-%m-%d %H:%M:%S') 补上:默认超管 ──"
      printf '%s\n' "${block//CHANGE_ME_superadmin_password/$SUPER_PW}" | sed "s|@your-domain.example|@${DOMAIN:-example.com}|g"
    } >>"$SEED_OUT"
    chmod 600 "$SEED_OUT"
  fi
  if [ "${#added[@]}" -eq 0 ] && [ -z "$SUPER_PW" ]; then
    echo "✅ $ENV_OUT 不缺配置项,没有改动"
    exit 0
  fi
  if [ -n "$SUPER_PW" ]; then
    echo "✅ $SEED_OUT 补上了默认超管:$(seed_username_for "$SUPER_PW" "$SEED_OUT") / $SUPER_PW   ← 只显示这一次,记下来"
    echo "  已经部署过的服务器不会自动建它(seed 只在全新部署时建超管,防止撤掉的超管在重启时被加回来):"
    echo "  用系统所有者登录后台「账号」页,按这个用户名和密码建一个超管(再加进默认组织当管理员)"
  fi
  if [ "${#added[@]}" -eq 0 ]; then
    echo "  下一步:没有新的配置项,不用重新打包"
    exit 0
  fi
  {
    echo
    echo "# ── 由 scripts/prod/init.sh --add-missing 于 $(date '+%Y-%m-%d %H:%M:%S') 补上 ──"
    printf '%s\n' "${lines[@]}"
  } >> "$ENV_OUT"
  chmod 600 "$ENV_OUT"
  echo "✅ 补上了 ${#added[@]} 项:${added[*]}"
  manual_hint
  for key in ${review[@]+"${review[@]}"}; do
    case "$key" in
      NGINX_BIND) echo "  看一眼 NGINX_BIND:先留空(绑所有网卡,和原来一样)。外层代理(1Panel)就在同一台服务器上的,改成 127.0.0.1 更安全" ;;
      RATE_LIMIT_ENABLED) echo "  看一眼 RATE_LIMIT_ENABLED:先补成 false(和原来一样)。确认 TRUSTED_PROXY_HOPS 和实际代理层数一致后,建议改成 true" ;;
    esac
  done
  echo "  下一步:重新打包部署(./scripts/prod/build.sh),deploy.sh 会在迁移前建好新账号"
  exit 0
fi
if [ -z "$FORCE" ]; then
  for f in "$ENV_OUT" "$SECRETS/keys/prod-ed25519.pem" "$SECRETS/seed.prod.toml"; do
    [ -e "$f" ] && die "$f 已存在。要重新生成就加 --force(⚠️ 会换掉全部密码和密钥)"
  done
fi

MINIO_KEY="minio$(rand 8)"
MINIO_SECRET="$(rand 24)"

# 模板里每个 CHANGE-ME、每个随机值占位换成随机值;MinIO 的 root 账号和 app 用的 S3 凭据必须是同一对。
mkdir -p "$(dirname "$ENV_OUT")"
trap 'rm -f "$ENV_OUT.tmp"' EXIT   # 中途失败不留带密码的临时文件
echo "▶ 生成 $ENV_OUT"
{
  echo "# 由 scripts/prod/init.sh 于 $(date '+%Y-%m-%d %H:%M:%S') 生成。改配置就改这份,重新打包部署;不要在服务器上直接改。"
  echo "# ── 部署 ──"
  echo "COMPOSE_PROJECT_NAME=$NAME"
  echo "DEPLOY_DIR=/opt/$NAME/prod"
  echo
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"   # Windows 上模板可能是 CRLF 检出,值里不能带回车
    key="${line%%=*}"
    case "$line" in
      NGINX_PORT=*) echo "NGINX_PORT=$PORT" ;;
      NGINX_BIND=*) echo "NGINX_BIND=$BIND" ;;
      TRUSTED_PROXY_HOPS=*) if [ "$BIND" = 0.0.0.0 ]; then echo "TRUSTED_PROXY_HOPS=1"; else echo "$line"; fi ;;
      CORS_ALLOWED_ORIGINS=*) [ -n "$DOMAIN" ] && echo "CORS_ALLOWED_ORIGINS=https://$DOMAIN" || echo "$line" ;;
      MINIO_USER=*|S3_ACCESS_KEY=*) echo "$key=$MINIO_KEY" ;;
      MINIO_PASSWORD=*|S3_SECRET_KEY=*) echo "$key=$MINIO_SECRET" ;;
      *=CHANGE-ME*) echo "$key=$(rand 24)" ;;
      *=*'{{'*) expand_placeholders "${line#*=}" "$key" "$TEMPLATE"; echo "$key=$EXPANDED" ;;
      *) echo "$line" ;;
    esac
  done < "$TEMPLATE"
} > "$ENV_OUT.tmp"
if left="$(grep -E '^[A-Za-z_][A-Za-z0-9_]*=.*CHANGE-ME' "$ENV_OUT.tmp" | cut -d= -f1)"; then
  die "生成后仍有 CHANGE-ME,模板格式变了?($(echo $left))"
fi
# 项目的配置项接在后面(注释、空行原样带上);它们的 CHANGE-ME 是留给人填的,不在上面的检查里
if [ "${#PROJECT_ITEMS[@]}" -gt 0 ]; then
  {
    echo
    echo "# ── 项目($PROJECT_TEMPLATE)──"
    for item in "${PROJECT_ITEMS[@]}"; do
      case "$item" in
        "line "*) printf '%s\n' "${item#line }" ;;
        "key "*) project_line "${item#key }"; printf '%s\n' "$PROJECT_LINE" ;;
      esac
    done
  } >>"$ENV_OUT.tmp"
fi
mv -f "$ENV_OUT.tmp" "$ENV_OUT"
chmod 600 "$ENV_OUT"

echo "▶ 生成 JWT 密钥对 $SECRETS/keys/"
gen_jwt_keys

echo "▶ 生成系统所有者和默认超管账号 $SECRETS/seed.prod.toml"
ADMIN_PW="$(rand 12)"
SUPER_PW="$(rand 12)"
EMAIL_DOMAIN="${DOMAIN:-example.com}"
sed -e "s|CHANGE_ME_strong_random_password|$ADMIN_PW|" \
    -e "s|CHANGE_ME_superadmin_password|$SUPER_PW|" \
    -e "s|@your-domain.example|@$EMAIL_DOMAIN|g" \
    "$SEED_TEMPLATE" > "$SECRETS/seed.prod.toml"
chmod 600 "$SECRETS/seed.prod.toml"
grep -q "$ADMIN_PW" "$SECRETS/seed.prod.toml" || die "seed 模板格式变了,没替换到系统所有者的密码"
grep -q "$SUPER_PW" "$SECRETS/seed.prod.toml" || die "seed 模板里没有默认超管(CHANGE_ME_superadmin_password),先更新 baserust 子模块"

echo
echo "✅ 生产配置已生成(都在 .gitignore 里)"
echo "  项目名 $NAME,服务器目录 /opt/$NAME/prod,nginx 监听 $BIND:$PORT"
manual_hint
if [ "$BIND" = 0.0.0.0 ]; then
  echo "  nginx 直接对外:TRUSTED_PROXY_HOPS 已设成 1。前面其实还有代理的话改回 2,并用云安全组挡住公网直连这个端口"
fi
echo "  默认超管账号:$(seed_username_for "$SUPER_PW" "$SECRETS/seed.prod.toml") / $SUPER_PW   ← 只显示这一次,记下来;日常管理用它,首次登录后在个人页改密码"
echo "  系统所有者账号:$(seed_username_for "$ADMIN_PW" "$SECRETS/seed.prod.toml") / $ADMIN_PW   ← 只显示这一次,妥善保管;它在后台任何列表里都看不到,只用来任免超管、看系统监控"
echo "  ⚠️ 备份 .env.prod 和 prod-secrets/:包里的密码和密钥都从这里来,丢了只能全部换一遍"
echo "  下一步:./scripts/prod/build.sh --all"
