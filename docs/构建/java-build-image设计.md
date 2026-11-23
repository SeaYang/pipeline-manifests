# java-build-image 任务模板设计

> 目标清单：`basetasktemplate/build/java-build-image.yaml`（本文第六节为完整内容）
> 运行时基础镜像：`dockerfile/java-runtime-base/temurin-{8,17}/Dockerfile`（本文第七节为完整内容，构建/推送步骤见 [自定义镜像构建与推送指南](./自定义镜像构建与推送指南.md)）

---

## 一、定位与上下游

`java-build-image` 是 Java 流水线的**镜像打包节点**：在上游 maven-build 产出的可执行 jar 基础上，
用 buildctl（直连集群内 buildkitd）把它包装成最小运行镜像，导出为 docker tar 落到共享 PVC，
并把 tar 路径与镜像 ref 暴露给下游（push-image-nexus3）。

```
git-sync ──► maven-build ──► java-build-image ──► push-image-nexus3 ──► k8s 部署
 （已有）     （新模板）        （本文）              （已有，零改动复用）
```

**本节点只做"打包装镜像"，不重新编译**——编译由上游 maven-build 完成；与 go-build-image 的分工
完全对称（那边 COPY 静态二进制，这边 COPY 可执行 jar）。

## 二、设计要点

| # | 要点 | 说明 |
|---|---|---|
| 1 | **运行时基础镜像外部传入** | 入参 `build-runtime-base-image` 决定最终镜像 FROM 谁（JRE 在镜像里）。多版本 JDK = 换一个 tag，模板零改动。默认 `192.168.10.134:8082/java-runtime-base:temurin-17`，jdk8 应用传 `...temurin-8` |
| 2 | **构建/运行 JDK 版本必须对应** | jdk17 编译的字节码（class file 55+）跑不了 jre8。对应关系由**镜像 tag 命名规范**保证：`maven-ci:3.9.9-temurin-X` ↔ `java-runtime-base:temurin-X`，父流水线用单一参数 `build-jdk-version` 派生两者（见 [java-maven-package-deploy-pipeline设计](../流水线模板/java-maven-package-deploy-pipeline设计.md)），一处填写、两处生效，不可能配错 |
| 3 | **构建期零外网** | 基础镜像内预置 tzdata/ca-certificates/上海时区，生成的运行时 Dockerfile 不再有 `apt-get install`——集群内 buildkitd 构建时只需拉基础镜像本身，无外网 DNS 依赖 |
| 4 | **私有基础镜像凭据经 session 转发** | buildkitd 拉构建期镜像不走 Pod imagePullSecrets（那是 kubelet 拉容器镜像用的）；buildctl 客户端从 `$DOCKER_CONFIG/config.json` 读凭据经 build session 转发。模板挂载 nexus-registry-credentials（dockerconfigjson 恰为该格式）到 /docker-config 并设 `DOCKER_CONFIG=/docker-config` |
| 5 | **非 root 运行** | 生成的 Dockerfile 建 app 用户跑 jar，端口 >1024 无需特权 |
| 6 | **JAVA_OPTS 运行时可调** | ENTRYPOINT 用 `sh -c "exec java $JAVA_OPTS -jar ..."`，运行时改 JVM 参数（堆大小等）只需在部署侧覆盖 env，不用重打镜像 |
| 7 | **退出码语义化** | 100 = 用户参数错误（jar 不存在）；170 = 外部依赖错误（buildkitd 不可达/基础镜像拉取失败）；110 = 构建产物异常（tar 为空） |

## 三、参数表

### 3.1 入参（10 个）

| 参数 | 默认值 | 说明 |
|---|---|---|
| `pipeline-run-name` | - | 本次运行名称，镜像 tar 输出目录的隔离前缀 |
| `build-artifact-path` | - | 上游 maven-build 出参 `build-artifact-path`（PVC 上 jar 绝对路径） |
| `build-artifact-name` | - | jar 在镜像内的目标文件名（= maven-build 的归档名，不含扩展名） |
| `build-image-name` | - | 目标镜像名（repo 部分，如 `app-name/env`） |
| `build-image-tag` | - | 目标镜像 tag（如 revision） |
| `build-runtime-base-image` | `192.168.10.134:8082/java-runtime-base:temurin-17` | 运行时基础镜像（最终镜像 FROM 它）。jdk8 应用换 `...temurin-8` |
| `build-java-opts` | （空） | 写入镜像的默认 JAVA_OPTS（如 `-Xms512m -Xmx1g`）；运行时可在部署侧覆盖 |
| `build-app-port` | `8080` | 应用监听端口，仅 EXPOSE 文档化 |
| `buildkit-addr` | `tcp://buildkitd:1234` | buildkitd 远程地址（集群内 Deployment+Service） |
| `buildkit-image` | `moby/buildkit:v0.31.1` | buildctl 客户端镜像，需与 buildkitd 版本匹配 |
| `build-image-target-path` | `/shared-data/image` | PVC 上镜像 tar 根目录 |

### 3.2 出参（2 个）

| 输出 | 内容 | 消费方 |
|---|---|---|
| `build-image-tar-path` | docker tar 绝对路径 | push-image-nexus3 |
| `build-image-ref` | `name:tag`（不含 registry） | 父流水线记录 / 排查 |

## 四、生成的运行时 Dockerfile

模板内 `cat` 生成，构建上下文只有 jar + Dockerfile（最小化）：

```dockerfile
FROM ${base_image}
RUN groupadd -r app && useradd -r -g app app
WORKDIR /app
COPY ${artifact_name} /app/${artifact_name}
ENV JAVA_OPTS="${java_opts}"
USER app
EXPOSE ${app_port}
ENTRYPOINT ["sh", "-c", "exec java $JAVA_OPTS -jar /app/${artifact_name}"]
```

要点：

- **时区/证书已内建**：基础镜像预置 Asia/Shanghai + ca-certificates，运行镜像不再装包；
- **exec java**：java 成为 PID 1 直接收 SIGTERM，优雅停机（Spring Boot actuator shutdown 生效）；
- **shell 形式 ENTRYPOINT**：仅为展开 `$JAVA_OPTS`；配合 exec 保证信号不丢。

### 为什么把端口写进 EXPOSE（而不是运行时才指定）

先摆事实：**k8s 中 EXPOSE 不在任何生效链路上**——它不发布、不映射、不监听，只是镜像元数据里的"文档"。真正功能性的端口是部署侧的 `deploy-container-port`（容器端口+探针端口）与 `deploy-service-port`（Service 端口）：

```
应用实际监听端口（server.port，默认 8080）   ← 真正的源头，应用自己决定
        ↑ 必须一致（否则 readiness 探针打不通）
deploy-container-port ← 功能性
        ↑
deploy-service-port（可≠容器端口）           ← 功能性

EXPOSE（镜像元数据）                        ← 纯文档，什么都不开放
```

保留 EXPOSE 的理由：

1. **参数反正省不掉**：`build-app-port` 的真正消费者是部署节点（containerPort/servicePort），EXPOSE 只是顺带的镜像自描述；删掉它不减少任何配置面；
2. **单一来源**：一个参数同时驱动 EXPOSE 与部署两侧端口，声明一次处处一致；拆成两处反而引入"containerPort 与应用实际监听对不上"（探针挂）这种真故障的缝隙；
3. **运行时灵活性并未损失**：ENTRYPOINT 用 `$JAVA_OPTS`，部署侧覆盖 env 加 `-Dserver.port=xxx` 即可换端口，不用重打镜像；Service 的 targetPort 也可与 containerPort 不同。

> 入参为空/非数字时脚本兜底回落 8080（曾因流水线缺参数定义导致裸 EXPOSE 令 Dockerfile 解析失败，已封死）。
> 真正要保证的一致性只有一条：**build-app-port 必须等于应用实际监听端口**（Spring Boot 默认 8080）。

## 五、执行流程

```
1. 校验上游 jar    build-artifact-path 必须存在且非空（→ exit 100）
2. 准备上下文      <tar根>/<run>/ctx/：拷贝 jar + 生成 Dockerfile（rm -rf 重建，幂等）
3. buildctl 构建   --local context/dockerfile 指向 ctx 目录；
                  type=docker,dest=tar 导出 docker 格式（下游 skopeo 可读）
4. 校验产物        tar 非空（→ exit 110）
5. 写出参          tar 路径 + image ref
```

## 六、完整清单：java-build-image.yaml

文件：`basetasktemplate/build/java-build-image.yaml`

```yaml
apiVersion: argoproj.io/v1alpha1
kind: WorkflowTemplate
metadata:
  name: java-build-image
  namespace: argo
  labels:
    app.kubernetes.io/name: java-build-image
    app.kubernetes.io/version: "0.0.1"
    app.kubernetes.io/part-of: pipeline
    kubernetes.io/os: linux
  annotations:
    app.kubernetes.io/description: "在上游 maven-build 产出的可执行 jar 基础上，用 buildctl（直连集群内 buildkitd）包装成最小运行镜像，导出为 docker tar 落到共享 PVC，并把 tar 路径暴露给下游（镜像上传 nexus3）。运行时基础镜像由入参 build-runtime-base-image 决定（java-runtime-base:temurin-8 / 17，须与构建 JDK 版本对应）。注意：本节点只做『打包装镜像』，不重新编译——编译由上游 maven-build 完成。"
spec:
  workflowMetadata:
    labels:
      app.kubernetes.io/name: java-build-image
      app.kubernetes.io/part-of: pipeline
  serviceAccountName: argo
  entrypoint: entrypoint
  # 声明本模板依赖的卷。
  # 说明：当父 Workflow 通过 templateRef 调用本模板时，Argo 不会自动带入这里的 volumes，
  #       父 Workflow 需在自身的 spec.volumes 中声明同名卷（shared-data）。
  #       这里保留声明是为了：1) 文档化依赖；2) 支持以 workflowTemplateRef 整体引用或独立测试。
  volumes:
    # 共享存储 PVC（基于 NFS，搭建见 docs/存储/基于NFS的PV-PVC共享存储搭建.md）
    - name: shared-data
      persistentVolumeClaim:
        claimName: nfs-pvc
    # buildctl 拉私有基础镜像（java-runtime-base）的凭据。
    # 机制：buildkitd 拉构建期镜像的凭据不由 Pod imagePullSecrets 提供（那是 kubelet 拉容器镜像用的），
    #       而是由 buildctl 客户端读取本机 docker config（$DOCKER_CONFIG/config.json）经 build session
    #       转发；dockerconfigjson 类型的 Secret 内容恰为该格式，挂出 + DOCKER_CONFIG 指向即可。
    - name: docker-config
      secret:
        secretName: nexus-registry-credentials
        items:
          - key: .dockerconfigjson
            path: config.json
  templates:
    - name: entrypoint
      activeDeadlineSeconds: 1800
      nodeSelector:
        kubernetes.io/os: linux
      inputs:
        parameters:
          - name: pipeline-run-name
            # default: "{{workflow.name}}"
            default: "git-sync-qdpkt"
            description: "本次运行名称，用作镜像 tar 输出目录的隔离前缀（避免并发构建互相覆盖）"
          - name: build-artifact-path
            default: "/shared-data/target/git-sync-qdpkt/java-web-demo.jar"
            description: "上游 maven-build 输出的可执行 jar 绝对路径（在共享 PVC 上）"
          - name: build-artifact-name
            default: "java-web-demo"
            description: "jar 在镜像内的目标文件名（不含扩展名），即 maven-build 的归档产物名"
          - name: build-image-name
            default: "java-web-demo/dev"
            description: "目标镜像名（repo 部分，不含 registry），如 app-name/env"
          - name: build-image-tag
            # default: "latest"
            default: "0.0.1"
            description: "目标镜像 tag，如 1.0 / revision（时间戳.分支.short）"
          - name: build-runtime-base-image
            default: "192.168.10.134:8082/java-runtime-base:temurin-17"
            description: "运行时基础镜像（最终镜像 FROM 的镜像，内含 Temurin JRE + 时区/证书）。JDK 版本须与上游构建镜像对应：jdk17 应用用 temurin-17，jdk8 用 temurin-8（父流水线以 build-jdk-version 统一派生，见 pipelinetemplate/java-maven-package-deploy-pipeline.yaml）。镜像构建见 docs/构建/自定义镜像构建与推送指南.md"
          - name: build-java-opts
            default: ""
            description: "写入镜像的默认 JAVA_OPTS（如 -Xms512m -Xmx1g）；运行时可在部署侧覆盖 env，无需重打镜像"
          - name: build-app-port
            default: "8080"
            description: "应用监听端口，仅写入 EXPOSE 做文档化，不影响实际监听"
          - name: buildkit-addr
            default: "tcp://buildkitd:1234"
            description: "buildkitd 远程监听地址（remote 模式）；集群内需部署 buildkitd 的 Deployment+Service"
          - name: buildkit-image
            default: "moby/buildkit:v0.31.1"
            description: "buildctl 客户端镜像（自带 buildctl 二进制），需与 buildkitd 版本匹配；国内建议预加载后改 imagePullPolicy: Never"
          - name: build-image-target-path
            default: "/shared-data/image"
            description: "pv 中保存镜像 tar 的根目录（挂在共享 PVC 上，每次 run 在其下建子目录隔离）"
      outputs:
        parameters:
          - name: build-image-tar-path
            valueFrom:
              path: /tmp/build-image-tar-path
          - name: build-image-ref
            valueFrom:
              path: /tmp/build-image-ref
      script:
        resources:
          requests:
            cpu: "0.5"
            memory: "512Mi"
          limits:
            cpu: "1"
            memory: "1Gi"
        volumeMounts:
          # 共享存储：读上游 maven-build 的 jar、写镜像 tar。
          - mountPath: /shared-data/
            name: shared-data
          # buildctl 的 docker config（含 nexus3 凭据）：配合 env DOCKER_CONFIG，
          # 构建期 FROM 192.168.10.134:8082/... 的凭据经 build session 转发给 buildkitd。
          - mountPath: /docker-config
            name: docker-config
            readOnly: true
        envFrom:
          # 统一日志函数库（LOG_SH：颜色 + 时间戳），脚本开头 eval "$LOG_SH" 后即可用 info/error
          - configMapRef:
              name: log-config
        env:
          # POSIX 时区格式（UTC+8），busybox date 直接解析，不依赖镜像内 tzdata 库
          - name: TZ
            value: CST-8
          # buildctl 从此目录读 config.json（由 nexus-registry-credentials 挂出），
          # 把 nexus3 凭据经 build session 转发给 buildkitd（拉私有基础镜像用）。
          - name: DOCKER_CONFIG
            value: /docker-config
        # 运行 buildctl 客户端（在 moby/buildkit 镜像里）。
        # 关键：buildctl 处于 remote 模式时，读取的是『本 Pod 的本地文件系统（PVC）』并把上下文流式发给 buildkitd，
        #       故 buildkitd 不需要挂 PVC；本 Pod 负责读 jar、写 tar。
        image: "{{inputs.parameters.buildkit-image}}"
        imagePullPolicy: IfNotPresent
        command: [ sh ]
        source: |
          set -eu

          # ---------- 日志函数（来自 ConfigMap log-config，含时间戳/颜色）----------
          eval "$LOG_SH"

          # ---------- 错误码（集中定义，语义与 maven-build / go-build-image 保持一致）----------
          readonly EXIT_USER_ERROR=100       # 用户参数/配置错误（jar 不存在等）
          readonly EXIT_BUILD_ERROR=110      # 产物异常（tar 为空）
          readonly EXIT_EXTERNAL_ERROR=170   # 外部依赖错误（buildkitd 不可达 / 基础镜像拉取失败）

          # ---------- 入参 -> shell 变量 ----------
          artifact_path="{{inputs.parameters.build-artifact-path}}"
          artifact_name="{{inputs.parameters.build-artifact-name}}"
          image_name="{{inputs.parameters.build-image-name}}"
          image_tag="{{inputs.parameters.build-image-tag}}"
          image_target_path="{{inputs.parameters.build-image-target-path}}"
          base_image="{{inputs.parameters.build-runtime-base-image}}"
          java_opts="{{inputs.parameters.build-java-opts}}"
          app_port="{{inputs.parameters.build-app-port}}"
          buildkit_addr="{{inputs.parameters.buildkit-addr}}"
          run_name="{{inputs.parameters.pipeline-run-name}}"

          # app_port 兜底：入参为空（上游流水线引用了未定义的 workflow 参数会被 Argo 替换为
          # 空串，显式传空也会覆盖模板 default）时，EXPOSE 变裸指令直接令 Dockerfile 解析失败
          #（EXPOSE requires at least one argument）。空/非数字一律回落默认端口。
          case "$app_port" in
            ''|*[!0-9]*) app_port="8080" ;;
          esac

          buildctl -v

          # ---------- 1. 校验上游 jar ----------
          if [ ! -f "$artifact_path" ]; then
            error "上游 jar 不存在: $artifact_path（请确认 maven-build 是否成功、出参是否正确）"
            exit "$EXIT_USER_ERROR"
          fi
          info "上游 jar: $artifact_path"

          # ---------- 2. 准备构建上下文目录（PVC 上，按 run 隔离）----------
          ctx_dir="${image_target_path}/${run_name}/ctx"
          rm -rf "$ctx_dir"
          mkdir -p "$ctx_dir"
          # 拷贝 jar 到上下文，构建上下文最小化：只有『jar + Dockerfile』。
          cp -f "$artifact_path" "${ctx_dir}/${artifact_name}.jar"

          # ---------- 3. 生成运行时 Dockerfile ----------
          # 设计要点：
          #   - 时区(tzdata)+ca-certificates 已预装进基础镜像 java-runtime-base，构建期不再 apt install、
          #     不依赖外网——规避集群内 buildkitd 无全局 IPv6 路由时 apt 源解析失败的问题；
          #   - 非 root 运行（端口 >1024 无需特权）；
          #   - ENTRYPOINT 用 sh -c 展开 $JAVA_OPTS（运行时可覆盖），exec java 让 JVM 成为 PID 1，
          #     直接收 SIGTERM 优雅停机。
          # 注意：heredoc 未加引号（需展开 ${base_image} 等本脚本变量），因此 $JAVA_OPTS 必须
          #       写成 \$JAVA_OPTS——它属于【生成的 Dockerfile】运行期变量，不能在这里被展开
          #       （本脚本 set -u，未转义会直接报 unbound variable）。
          cat > "${ctx_dir}/Dockerfile" <<EOF
          # 由 java-build-image 自动生成：把 maven-build 产出的可执行 jar 包装成最小运行镜像
          #（不再编译、不再装包——时区/证书已内建进基础镜像 java-runtime-base）。
          FROM ${base_image}
          RUN groupadd -r app && useradd -r -g app app
          WORKDIR /app
          COPY ${artifact_name}.jar /app/${artifact_name}.jar
          ENV JAVA_OPTS="${java_opts}"
          USER app
          EXPOSE ${app_port}
          ENTRYPOINT ["sh", "-c", "exec java \$JAVA_OPTS -jar /app/${artifact_name}.jar"]
          EOF

          info "生成的 Dockerfile："
          sed 's/^/    /' "${ctx_dir}/Dockerfile"

          # ---------- 4. 计算 tar 输出路径 ----------
          tar_dir="${image_target_path}/${run_name}"
          mkdir -p "$tar_dir"
          image_ref="${image_name}:${image_tag}"
          # 磁盘上的 tar 文件名：把 image_name 里的 / 替换成 -（父流水线传入的是 app-name/env，
          # 含斜杠；斜杠会被当成目录分隔符，导致 buildctl 的 dest 父目录不存在而报
          # 'no such file or directory'）。仅影响文件名，tar 内部镜像 ref 仍为 image_name:image_tag。
          image_file_name="${image_name//\//-}"
          tar_path="${tar_dir}/${image_file_name}-${image_tag}.tar"

          # ---------- 5. buildctl 构建并导出 docker tar ----------
          # type=docker,dest=tar：导出 docker 格式 tar，下游既可 docker load，也可被 skopeo 以 docker-archive: 读取推送。
          info "开始构建镜像 ${image_ref} -> ${tar_path} ..."
          if ! buildctl --addr "${buildkit_addr}" build \
              --frontend dockerfile.v0 \
              --local context="${ctx_dir}" \
              --local dockerfile="${ctx_dir}" \
              --progress=plain \
              --output type=docker,name="${image_ref}",dest="${tar_path}"; then
            error "镜像构建失败，常见原因：1) buildkitd 不可达（${buildkit_addr}）；2) 基础镜像 ${base_image} 不存在或拉取失败"
            exit "$EXIT_EXTERNAL_ERROR"
          fi

          # ---------- 6. 校验产物 ----------
          if [ ! -s "$tar_path" ]; then
            error "镜像 tar 未生成或为空: $tar_path"
            exit "$EXIT_BUILD_ERROR"
          fi
          ls -lh "$tar_path"

          # ---------- 7. 写出参 ----------
          echo -n "$tar_path" > /tmp/build-image-tar-path
          echo -n "$image_ref" > /tmp/build-image-ref
          success "java-build-image 完成，镜像 tar: $tar_path（ref: ${image_ref}）"
```

## 七、运行时基础镜像：java-runtime-base（Dockerfile 完整内容）

`java-runtime-base` 是 java-build-image 生成的运行镜像的**统一 FROM 底座**：Temurin JRE 之上
预置时区与证书。与 maven-ci 的版本命名一一对应（`maven-ci:3.9.9-temurin-X` ↔
`java-runtime-base:temurin-X`），**构建 JDK 与运行 JRE 的版本对应由 tag 命名规范保证**。

构建/推送的详细步骤见 [自定义镜像构建与推送指南](./自定义镜像构建与推送指南.md)。

### 7.1 dockerfile/java-runtime-base/temurin-8/Dockerfile

```dockerfile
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
```

### 7.2 dockerfile/java-runtime-base/temurin-17/Dockerfile

```dockerfile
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
```

## 八、独立验收示例

```bash
argo submit -n argo --from workflowtemplate/java-build-image \
  -p pipeline-run-name=java-image-test \
  -p build-artifact-path=/shared-data/target/<某次maven-build运行名>/<产物名>.jar \
  -p build-artifact-name=<产物名> \
  -p build-image-name=java-web-demo/dev \
  -p build-image-tag=0.0.1 \
  -p build-runtime-base-image=192.168.10.134:8082/java-runtime-base:temurin-17
```

验收点：

| 检查 | 预期 |
|---|---|
| Pod 日志打印生成的 Dockerfile | FROM java-runtime-base:temurin-17，非 root，JAVA_OPTS 展开 |
| 出参 `build-image-tar-path` | `/shared-data/image/<run>/xxx.tar` 存在且非空 |
| tar 内镜像架构 | `skopeo inspect docker-archive:<tar>` 应为 arm64/linux |
| docker load 后启动 | `java -version` 为 17（与 tag 对应）；`date` 为上海时区 |
