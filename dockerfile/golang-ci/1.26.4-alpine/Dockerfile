# golang-ci:1.26.4-alpine —— go-build 任务模板的构建容器
#
# 内容：官方 golang alpine 镜像 + CI 工具层：git（拉私有模块必需，官方 alpine 变体不带）、
#       ca-certificates、tzdata、coreutils。
# 不含任何凭证：token 全部走运行时 Secret 挂载（.netrc），不要 COPY 进镜像层。
# 多版本扩展：复制本目录新建版本目录、仅改 FROM 一行；用户经 build-go-image 入参换 tag 选择。
#
# 目标架构：linux/arm64（集群节点 aarch64；构建时务必 --platform linux/arm64）。
# 目标 ref：192.168.10.134:8082/golang-ci:1.26.4-alpine
# 构建/推送步骤见：docs/构建/自定义镜像构建与推送指南.md
FROM golang:1.26.4-alpine

RUN apk add --no-cache \
      git \
      ca-certificates \
      tzdata \
      coreutils \
    && cp /usr/share/zoneinfo/Asia/Shanghai /etc/localtime \
    && echo "Asia/Shanghai" > /etc/timezone

ENV TZ=Asia/Shanghai
