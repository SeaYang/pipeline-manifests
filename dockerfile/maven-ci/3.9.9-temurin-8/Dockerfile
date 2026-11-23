# maven-ci:3.9.9-temurin-8 —— maven-build 任务模板的构建容器（JDK 8 线）
#
# 内容：官方 maven 镜像（Temurin JDK 8 + Maven 3.9.9，ubuntu/jammy 系）+ CI 工具层：
#       - rsync：产物搬运备用
#       - tzdata + /etc/localtime：容器内时间用 Asia/Shanghai
#       - bash：任务脚本 shell（pipefail 等）
#
# 目标架构：linux/arm64（集群节点 aarch64；构建时务必 --platform linux/arm64）。
# 目标 ref：192.168.10.134:8082/maven-ci:3.9.9-temurin-8
# 构建/推送步骤见：docs/构建/自定义镜像构建与推送指南.md
FROM maven:3.9.9-eclipse-temurin-8

RUN apt-get update && apt-get install -y --no-install-recommends \
      rsync bash tzdata ca-certificates \
    && rm -rf /var/lib/apt/lists/* \
    && ln -sf /usr/share/zoneinfo/Asia/Shanghai /etc/localtime \
    && echo "Asia/Shanghai" > /etc/timezone

ENV TZ=Asia/Shanghai
