# maven-ci:3.9.9-temurin-17 —— maven-build 任务模板的构建容器（JDK 17 线）
#
# 内容：官方 maven 镜像（Temurin JDK 17 + Maven 3.9.9）+ CI 工具层（同 temurin-8 线）。
# 与 3.9.9-temurin-8 仅 FROM 一行不同：JDK 版本切换 = 换 tag，模板零改动。
#
# 目标架构：linux/arm64（集群节点 aarch64；构建时务必 --platform linux/arm64）。
# 目标 ref：192.168.10.134:8082/maven-ci:3.9.9-temurin-17
# 构建/推送步骤见：docs/构建/自定义镜像构建与推送指南.md
FROM maven:3.9.9-eclipse-temurin-17

RUN apt-get update && apt-get install -y --no-install-recommends \
      rsync bash tzdata ca-certificates \
    && rm -rf /var/lib/apt/lists/* \
    && ln -sf /usr/share/zoneinfo/Asia/Shanghai /etc/localtime \
    && echo "Asia/Shanghai" > /etc/timezone

ENV TZ=Asia/Shanghai
