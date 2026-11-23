# java-runtime-base:temurin-8 —— Java 运行时基础镜像（JDK 8 线，对应 maven-ci:3.9.9-temurin-8）
#
# 作用：预装 tzdata + ca-certificates + 上海时区，供 java-build-image 模板生成的运行时镜像直接 FROM。
#       把「装包」从『集群内构建期（buildkitd Pod 里）』前移到『一次性本地构建』，
#       使最终镜像构建不再需要 apt-get、不再依赖外网。
#
# 目标架构：linux/arm64（集群 buildkitd 节点 aarch64；构建时务必 --platform linux/arm64）。
# 目标 ref：192.168.10.134:8082/java-runtime-base:temurin-8
# 构建/推送步骤见：docs/构建/自定义镜像构建与推送指南.md
FROM eclipse-temurin:8-jre-jammy

RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates tzdata \
    && rm -rf /var/lib/apt/lists/* \
    && ln -sf /usr/share/zoneinfo/Asia/Shanghai /etc/localtime \
    && echo "Asia/Shanghai" > /etc/timezone

ENV TZ=Asia/Shanghai
