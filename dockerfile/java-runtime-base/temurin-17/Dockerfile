# java-runtime-base:temurin-17 —— Java 运行时基础镜像（JDK 17 线，对应 maven-ci:3.9.9-temurin-17）
#
# 内容：Temurin 17 JRE（ubuntu/noble 系）+ 时区/证书层（同 temurin-8 线）。
# 与 temurin-8 仅 FROM 基础版本不同：运行 JRE 版本切换 = 换 tag。
#
# 目标架构：linux/arm64（集群 buildkitd 节点 aarch64；构建时务必 --platform linux/arm64）。
# 目标 ref：192.168.10.134:8082/java-runtime-base:temurin-17
# 构建/推送步骤见：docs/构建/自定义镜像构建与推送指南.md
FROM eclipse-temurin:17-jre-noble

RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates tzdata \
    && rm -rf /var/lib/apt/lists/* \
    && ln -sf /usr/share/zoneinfo/Asia/Shanghai /etc/localtime \
    && echo "Asia/Shanghai" > /etc/timezone

ENV TZ=Asia/Shanghai
