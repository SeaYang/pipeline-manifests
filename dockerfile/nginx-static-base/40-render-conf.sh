#!/bin/sh
# 自定义模板渲染 entrypoint（官方镜像启动时自动执行 /docker-entrypoint.d/*.sh）。
# 与官方 20-envsubst-on-templates.sh 的区别：只用「白名单变量」做 envsubst，
# nginx 内置变量（$host/$uri 等）与未设置的变量原样保留、不被置空。
set -e

TEMPLATE_DIR=/etc/nginx/pipeline-templates
EXTRA_CONF_DIR=/etc/nginx/pipeline-extra
mkdir -p "$EXTRA_CONF_DIR"

# 默认值必须 export：envsubst 是子进程，只读环境变量，未 export 的 shell 变量它看不到，
# ${SERVER_NAME} 会被替换成空串 → server_name 指令参数缺失 → nginx 启动 [emerg] 失败。
export SERVER_NAME="${SERVER_NAME:-_}"

envsubst '${SERVER_NAME}' \
  < "${TEMPLATE_DIR}/default.conf.template" \
  > /etc/nginx/conf.d/default.conf
echo "[entrypoint] default.conf 已渲染（SERVER_NAME=${SERVER_NAME}）"

# 可选：/api 反代（模式二）。渲染到 server 块内 include 的 pipeline-extra 目录
# （裸 location 不能直接放 conf.d——conf.d 在 http 上下文，location 只允许在 server 内）。
# 未注入 BACKEND_UPSTREAM 则不生成，nginx 配置保持最小。
if [ -n "${BACKEND_UPSTREAM:-}" ]; then
  envsubst '${BACKEND_UPSTREAM}' \
    < "${TEMPLATE_DIR}/api-proxy.conf.template" \
    > "${EXTRA_CONF_DIR}/api-proxy.conf"
  echo "[entrypoint] api-proxy.conf 已渲染（BACKEND_UPSTREAM=${BACKEND_UPSTREAM}）"
fi

# 可选：运行时前端配置 config.js（模式二）。
# 模板选取：应用 dist 自带的 html/config.template.js 优先，否则用基础镜像默认模板；
# 应用自带静态 config.js（且无自带模板）时不生成、不覆盖。
# CONFIG_JS_VARS：空格分隔的 envsubst 白名单变量，默认 "API_BASE APP_ENV"；
# 应用自定义模板用到其他变量时，通过该环境变量扩展（未声明的变量原样保留）。
# 仅当白名单中至少一个变量被注入时才渲染：模式一（按环境构建、无运行时配置）的项目
# 不注入任何变量，此时不生成 config.js，避免凭空产生一份空配置。
config_vars="${CONFIG_JS_VARS:-API_BASE APP_ENV}"
config_tpl=""
if [ -f /usr/share/nginx/html/config.template.js ]; then
  config_tpl=/usr/share/nginx/html/config.template.js
elif [ ! -f /usr/share/nginx/html/config.js ]; then
  config_tpl="${TEMPLATE_DIR}/config.template.js"
fi
any_set=0
varlist=""
for v in $config_vars; do
  varlist="${varlist} \${${v}}"
  eval "val=\${$v:-}"
  [ -n "$val" ] && any_set=1
done
if [ -n "$config_tpl" ] && [ "$any_set" = 1 ]; then
  envsubst "$varlist" \
    < "$config_tpl" \
    > /usr/share/nginx/html/config.js
  echo "[entrypoint] config.js 已渲染（模板: ${config_tpl}，白名单: ${config_vars}）"
elif [ -n "$config_tpl" ]; then
  echo "[entrypoint] 未注入运行时配置变量（${config_vars}），跳过 config.js 渲染"
fi
