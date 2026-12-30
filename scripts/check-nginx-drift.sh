#!/usr/bin/env bash
# deploy/nginx.conf 应当 = baserust/nginx.conf + 「location / → web」+ 前端的 upstream(web_upstream)和静态资源缓存。
# 去掉两边各自的 location / 块、deploy 版的头注释和它「仅 baserust-stack」的标记段后逐行比较,不一致就退出 1。
set -euo pipefail
cd "$(dirname "$0")/.."

strip_root_location() {
  # 从「# / 」开头的注释行起,到它后面第一个缩进 8 格的 } 为止,整段删掉
  awk '/^        # \/ /{skip=1} skip && /^        }/{skip=0; next} !skip' | tr -d '\r'
}

strip_stack_only() {
  # deploy 版独有的段落:夹在「    # >>> 」和「    # <<< 」两行标记之间(含标记行),整段删掉
  awk '/^    # >>> /{skip=1} skip && /^    # <<< /{skip=0; next} !skip'
}

if diff -u \
  <(strip_root_location < baserust/nginx.conf) \
  <(tail -n +4 deploy/nginx.conf | strip_stack_only | strip_root_location); then
  echo "nginx.conf 与 baserust 一致(除 location /)"
else
  echo "deploy/nginx.conf 与 baserust/nginx.conf 有出入,按上面的 diff 同步" >&2
  exit 1
fi
