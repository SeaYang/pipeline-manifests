# nginx 静态资源基础镜像：所有前端静态应用共用。
# 基于官方 nginx（自带 /docker-entrypoint.d 机制：启动时先执行目录内脚本再起 nginx）。
FROM nginx:1.27-alpine

COPY nginx.conf /etc/nginx/nginx.conf
# 模板放在自定义目录（而非官方默认的 /etc/nginx/templates）：
# 官方 20-envsubst-on-templates.sh 会全量替换变量，我们的 40-render-conf.sh 用白名单替换，
# 避免 nginx 内置变量（$host/$uri 等）与未设置的环境变量被误伤。
COPY pipeline-templates/ /etc/nginx/pipeline-templates/
# config.template.js 随模板目录一起进镜像、不直接放 html 目录：
# 应用 dist 自带静态 config.js（无自带模板）时，避免被默认模板渲染结果覆盖（见 40-render-conf.sh）。
COPY 40-render-conf.sh /docker-entrypoint.d/40-render-conf.sh
RUN chmod +x /docker-entrypoint.d/40-render-conf.sh

EXPOSE 80
