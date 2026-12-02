# node-ci:22.21.1 —— node-build 任务模板的构建容器（Node 22 LTS 线）
#
# 内容：官方 node 完整版镜像（bookworm）——自带 npm / yarn 1.22 / corepack，
#       且基于 buildpack-deps，自带 git 与 gcc/make/python3 编译链（覆盖 npm 的 git
#       依赖安装与 node-gyp 原生编译场景）——外加 CI 工具层与 pnpm 全局回退版本。
# 包管理器版本策略：corepack 按项目 package.json 的 packageManager 字段激活声明版本
#       （首选）；corepack 失效时回退镜像自带版本（npm/yarn 随 node 镜像，pnpm 见下方）。
# 多版本扩展：复制本目录新建版本目录、仅改 FROM 一行；用户经 node-build-image 入参换 tag 选择。
#
# 目标架构：linux/arm64（集群节点 aarch64；构建时务必 --platform linux/arm64）。
# 目标 ref：192.168.10.134:8082/node-ci:22.21.1
# 构建/推送步骤见：docs/构建/自定义镜像构建与推送指南.md
FROM node:22.21.1-bookworm

RUN apt-get update && apt-get install -y --no-install-recommends \
      git rsync jq zip moreutils tzdata ca-certificates \
    && rm -rf /var/lib/apt/lists/* \
    && ln -sf /usr/share/zoneinfo/Asia/Shanghai /etc/localtime \
    && echo "Asia/Shanghai" > /etc/timezone \
    && npm install -g pnpm@9.15.9

ENV TZ=Asia/Shanghai
