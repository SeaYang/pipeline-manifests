# java-maven-package-deploy-pipeline 流水线模板设计

> 目标清单：`pipelinetemplate/java-maven-package-deploy-pipeline.yaml`（本文第四节为完整内容）

---

## 一、定位与整体链路

Java 应用全链路 CICD 流水线（DAG），与 go-cicd-pipeline 同构，节点全部以 templateRef 引用
basetasktemplate 下已发布的 WorkflowTemplate，本清单只做**编排与参数衔接**：

```
git-sync ──► maven-build ──┬─► push-raw-nexus3 ──────────────────┐
 （已有）      （新）          │                                     ├─► k8s-deploy-via-api
                              └─► java-build-image ──► push-image-nexus3
                                 （新）                 （已有，零改动）
```

- **maven-build / java-build-image / push-raw-nexus3 并行关系**：制品上传与镜像构建都只依赖
  maven 产物，二者并行互不阻塞；部署同时依赖镜像推送与制品上传完成。

## 二、核心机制：单一参数派生构建/运行镜像（版本对应保障）

构建 JDK 与运行 JRE **必须同版本**（jdk17 编译的字节码跑不了 jre8）。本流水线不让人工填两个
镜像名，而是父流水线只暴露一个 `build-jdk-version`（`8` / `17`），两处镜像引用都用它拼接：

```yaml
# maven-build 节点
- name: build-maven-image
  value: "192.168.10.134:8082/maven-ci:3.9.9-temurin-{{workflow.parameters.build-jdk-version}}"

# java-build-image 节点
- name: build-runtime-base-image
  value: "192.168.10.134:8082/java-runtime-base:temurin-{{workflow.parameters.build-jdk-version}}"
```

好处：

1. **一处填写、两处生效**——用户不可能把构建 17、运行 8 配错；
2. 版本矩阵扩展（如加 21）只需在 nexus3 里加两个镜像 tag，流水线参数说明更新一下，编排零改动；
3. 镜像名仍走 nexus3（`192.168.10.134:8082`），集群内拉取不走外网。

## 三、参数衔接总表

| 上游出参 → 下游入参 | 说明 |
|---|---|
| `git-sync.build-workspace-path` → `maven-build.build-workspace-path` | 源码工作区（PVC 绝对路径） |
| `git-sync.build-artifact-name`（revision）→ `maven-build.build-artifact-name` | jar 归档名 = revision，全链路唯一 |
| `maven-build.build-artifact-path` → `push-raw-nexus3.build-artifact-path` / `java-build-image.build-artifact-path` | jar 绝对路径（大产物走 PVC） |
| `git-sync.build-artifact-name` → `java-build-image.build-image-tag` | 镜像 tag 复用 revision（时间戳.分支.short） |
| `java-build-image.build-image-tar-path` → `push-image-nexus3.build-image-tar-path` | docker tar（PVC 大产物） |
| `push-image-nexus3.nexus-image-ref` → `k8s-deploy-via-api.image-ref` | 部署镜像完整 ref |

`push-raw-nexus3` 的仓库路径与 go 流水线一致（`app-name/env`），但制品类型为 jar：
`nexus-raw-repo=raw-hosted`，文件名自动取 jar 名（= revision）。

## 四、完整清单：java-maven-package-deploy-pipeline.yaml

文件：`pipelinetemplate/java-maven-package-deploy-pipeline.yaml`

```yaml
apiVersion: argoproj.io/v1alpha1
kind: WorkflowTemplate
metadata:
  name: java-maven-package-deploy-pipeline
  namespace: argo
  labels:
    app.kubernetes.io/name: java-maven-package-deploy-pipeline
    app.kubernetes.io/version: "0.0.1"
    app.kubernetes.io/part-of: pipeline
    kubernetes.io/os: linux
  annotations:
    app.kubernetes.io/description: "Java 应用全链路 CICD 流水线（DAG）：git-sync 拉源码并算版本元数据 → maven-build 执行 clean package 打可执行 jar → java-build-image 用 buildkitd 打运行镜像 tar → push-image-nexus3 用 skopeo 推送 nexus3 → k8s-deploy-via-api 直调 k8s API 部署。构建/运行 JDK 版本由单一参数 build-jdk-version 派生，保证 maven-ci 与 java-runtime-base 版本一致。"
spec:
  workflowMetadata:
    labels:
      app.kubernetes.io/name: java-maven-package-deploy-pipeline
      app.kubernetes.io/part-of: pipeline
  serviceAccountName: argo
  # 拉取私有镜像凭据（nexus3 docker-hosted 开了 Force basic authentication，匿名拉取被拒）。
  # workflow 级声明兜底所有 templateRef 子任务 Pod（含 maven-build 的 maven-ci 构建镜像）；
  # Secret 为 dockerconfigjson 类型（type=kubernetes.io/dockerconfigjson，含 Nexus 凭据），
  # 需存在于 argo namespace（部署节点用的同名 Secret 同源）。
  imagePullSecrets:
    - name: nexus-registry-credentials
  entrypoint: main
  # 卷声明：通过 templateRef 调用子任务时，Argo 不会带入子模板 spec.volumes 里的卷，
  #           父流水线必须在自身 spec.volumes 中声明同名卷（shared-data / maven-settings / gitlab-ssh）。
  volumes:
    # 共享存储 PVC（基于 NFS，搭建见 docs/存储/基于NFS的PV-PVC共享存储搭建.md）
    - name: shared-data
      persistentVolumeClaim:
        claimName: nfs-pvc
    # Maven 私服配置（见 config/maven-settings-configmap.yaml；templateRef 不传播卷，须在此声明）
    - name: maven-settings
      configMap:
        name: maven-settings-configmap
        items:
          - key: settings.xml
            path: settings.xml
    # GitLab SSH 凭据（见 secrets/gitlab-ssh-secret.yaml）
    - name: gitlab-ssh
      secret:
        secretName: gitlab-ssh-secret
    # buildctl 拉私有基础镜像（java-runtime-base）的凭据：
    # java-build-image 模板内已声明同名卷并设 DOCKER_CONFIG（templateRef 不传播卷，此处兜底）。
    - name: docker-config
      secret:
        secretName: nexus-registry-credentials
        items:
          - key: .dockerconfigjson
            path: config.json
  arguments:
    parameters:
      # ======================== 应用与源码（必填）========================
      - name: app-name
        value: "java-web-demo"
        description: "应用唯一标识；同时构成 nexus 镜像 repo 路径，且当 deploy-name 留空时作为 Deployment 名（须 DNS-1123）"
      - name: git-url
        value: "git@gitlab.com:SeaYang2/java-web-demo.git"
        description: "GitLab 仓库 SSH URL，如 git@gitlab.com:xxx/yyy.git"
      - name: git-branch
        value: "master"
        description: "目标构建分支"
      # ======================== 应用与环境（可选）========================
      - name: env
        value: "dev"
        description: "环境标识（dev/test/prod），构成镜像 repo 路径的一部分"
      # ======================== 构建规格（JDK 版本）======================
      # 单一参数派生两个镜像：构建镜像 maven-ci:3.9.9-temurin-X 与运行基础镜像 java-runtime-base:temurin-X，
      # 保证「编译用的 JDK」与「运行用的 JRE」版本一致（jdk17 字节码跑不了 jre8）。
      - name: build-jdk-version
        value: "17"
        description: "JDK 版本线（8 / 17）。派生：构建镜像 maven-ci:3.9.9-temurin-<X>，运行基础镜像 java-runtime-base:temurin-<X>。扩展新版本时需先把对应两个镜像推入 nexus3"
      # ======================== 编译（可选）==============================
      - name: build-context-path
        value: "."
        description: "mvn 执行目录（聚合 pom 所在目录），相对工作区路径；单模块填 . 即可，多模块仓填对应聚合层目录（如 user-service-parent）"
      - name: build-module-path
        value: "."
        description: "主程序 module 路径（可执行 jar 生成处），相对 build-context-path；单模块工程填 .，多模块填目标 module（如 user-service）"
      # ======================== 镜像（可选）==============================
      - name: build-java-opts
        value: ""
        description: "写入运行镜像的默认 JAVA_OPTS（如 -Xms512m -Xmx1g）；部署侧可覆盖 env 调整，无需重打镜像"
      - name: build-app-port
        value: "8080"
        description: "应用监听端口（EXPOSE 文档化 + 部署容器端口）"
      # ======================== 部署（可选）==============================
      # deploy-namespace / deploy-replicas 不再外暴露：默认走部署模板默认值（argo / 2 副本），
      # 需要差异化时再加回参数。
      - name: deploy-health-path
        value: "/actuator/health"
        description: "健康检查路径（Spring Boot Actuator 默认）；非 Spring 应用改 /healthz 等"
  templates:
    - name: main
      dag:
        # git-sync → maven-build → (push-raw-nexus3 ∥ java-build-image → push-image-nexus3) → deploy
        tasks:
          # ============ 1. 代码同步与版本元数据 ============
          - name: git-sync
            templateRef:
              name: git-sync
              template: entrypoint
            arguments:
              parameters:
                - name: app-name
                  value: "{{workflow.parameters.app-name}}"
                - name: env
                  value: "{{workflow.parameters.env}}"
                - name: pipeline-run-name
                  value: "{{workflow.name}}"
                - name: git-url
                  value: "{{workflow.parameters.git-url}}"
                - name: git-branch
                  value: "{{workflow.parameters.git-branch}}"

          # ============ 2. Maven 打包 ============
          - name: maven-build
            depends: git-sync
            templateRef:
              name: maven-build
              template: entrypoint
            arguments:
              parameters:
                - name: pipeline-run-name
                  value: "{{workflow.name}}"
                - name: build-workspace-path
                  value: "{{tasks.git-sync.outputs.parameters.build-workspace-path}}"
                - name: build-context-path
                  value: "{{workflow.parameters.build-context-path}}"
                - name: build-module-path
                  value: "{{workflow.parameters.build-module-path}}"
                - name: build-artifact-name
                  value: "{{tasks.git-sync.outputs.parameters.build-artifact-name}}"
                # JDK 版本线派生构建镜像：maven-ci:3.9.9-temurin-<X>
                - name: build-maven-image
                  value: "192.168.10.134:8082/maven-ci:3.9.9-temurin-{{workflow.parameters.build-jdk-version}}"

          # ============ 2.5 上传原始制品（jar）到 nexus3 ============
          # 与 java-build-image 并行（都依赖 maven-build），互不阻塞。
          - name: push-raw-nexus3
            depends: maven-build
            templateRef:
              name: push-raw-nexus3
              template: entrypoint
            arguments:
              parameters:
                - name: pipeline-run-name
                  value: "{{workflow.name}}"
                - name: app-name
                  value: "{{workflow.parameters.app-name}}"
                - name: env
                  value: "{{workflow.parameters.env}}"
                - name: git-branch
                  value: "{{workflow.parameters.git-branch}}"
                - name: git-commit-id
                  value: "{{tasks.git-sync.outputs.parameters.git-commit-id}}"
                # jar 绝对路径：maven-build 产物（PVC 上）
                - name: build-artifact-path
                  value: "{{tasks.maven-build.outputs.parameters.build-artifact-path}}"
                # nexus3 raw 仓库名（Java jar 用 raw-hosted）
                - name: nexus-raw-repo
                  value: "raw-hosted"
                # 仓库内路径：app-name/env（文件名=revision，由上游出参命名）
                - name: nexus-raw-repo-path
                  value: "{{workflow.parameters.app-name}}/{{workflow.parameters.env}}"

          # ============ 3. 打包运行镜像（buildkitd，导出 docker tar）============
          - name: java-build-image
            depends: maven-build
            templateRef:
              name: java-build-image
              template: entrypoint
            arguments:
              parameters:
                - name: pipeline-run-name
                  value: "{{workflow.name}}"
                # jar 路径：上游 maven-build 产物（PVC 大产物）
                - name: build-artifact-path
                  value: "{{tasks.maven-build.outputs.parameters.build-artifact-path}}"
                # jar 名（去扩展名）：与 maven-build 归档名一致
                - name: build-artifact-name
                  value: "{{tasks.git-sync.outputs.parameters.build-artifact-name}}"
                # 本地 tar 内部 ref 的 repo 部分（不含 registry/端口）
                - name: build-image-name
                  value: "{{workflow.parameters.app-name}}/{{workflow.parameters.env}}"
                # 镜像 tag：复用 git-sync 的 revision（时间戳.分支.short），唯一且可追溯
                - name: build-image-tag
                  value: "{{tasks.git-sync.outputs.parameters.build-artifact-name}}"
                # JDK 版本线派生运行基础镜像：java-runtime-base:temurin-<X>
                - name: build-runtime-base-image
                  value: "192.168.10.134:8082/java-runtime-base:temurin-{{workflow.parameters.build-jdk-version}}"
                - name: build-java-opts
                  value: "{{workflow.parameters.build-java-opts}}"
                - name: build-app-port
                  value: "{{workflow.parameters.build-app-port}}"

          # ============ 4. 推送镜像 ============
          - name: push-image-nexus3
            depends: java-build-image
            templateRef:
              name: push-image-nexus3
              template: entrypoint
            arguments:
              parameters:
                # 镜像 tar：上游 java-build-image 导出的 docker tar（PVC 上）
                - name: build-image-tar-path
                  value: "{{tasks.java-build-image.outputs.parameters.build-image-tar-path}}"
                # nexus3 docker-hosted：端口即仓库，repo 名为 app-name/env
                - name: nexus-repo-name
                  value: "{{workflow.parameters.app-name}}/{{workflow.parameters.env}}"
                # tag 与 java-build-image 保持一致（tar 内 ref 与推送目标同名）
                - name: nexus-image-tag
                  value: "{{tasks.git-sync.outputs.parameters.build-artifact-name}}"
                # ===== 制品回传所需参数 =====
                - name: pipeline-run-name
                  value: "{{workflow.name}}"
                - name: app-name
                  value: "{{workflow.parameters.app-name}}"
                - name: env
                  value: "{{workflow.parameters.env}}"
                - name: git-branch
                  value: "{{workflow.parameters.git-branch}}"
                - name: git-commit-id
                  value: "{{tasks.git-sync.outputs.parameters.git-commit-id}}"

          # ============ 5. 部署到 k8s ============
          # 同时依赖 push-image-nexus3 与 push-raw-nexus3：部署前镜像与制品均完成上传回传。
          - name: k8s-deploy-via-api
            depends: push-image-nexus3 && push-raw-nexus3
            templateRef:
              name: k8s-deploy-via-api
              template: entrypoint
            arguments:
              parameters:
                # 部署镜像：push 产出的完整 ref（registry/app-name/env:revision）
                - name: image-ref
                  value: "{{tasks.push-image-nexus3.outputs.parameters.nexus-image-ref}}"
                - name: app-name
                  value: "{{workflow.parameters.app-name}}"
                - name: deploy-container-port
                  value: "{{workflow.parameters.build-app-port}}"
                - name: deploy-service-port
                  value: "{{workflow.parameters.build-app-port}}"
                - name: deploy-health-path
                  value: "{{workflow.parameters.deploy-health-path}}"
```

## 五、前置条件

| 依赖 | 说明 |
|---|---|
| 基础任务模板已发布 | git-sync、push-raw-nexus3、push-image-nexus3（已有）；maven-build、java-build-image（本次新增，见对应设计文档） |
| 自定义镜像已推 nexus3 | `maven-ci:3.9.9-temurin-{8,17}`、`java-runtime-base:temurin-{8,17}`（见 [自定义镜像构建与推送指南](../构建/自定义镜像构建与推送指南.md)） |
| maven-settings-configmap | `config/maven-settings-configmap.yaml`（阿里云源起步；切 nexus3 时 mirror 指 maven-public、SDK 发布凭据见 [maven-build设计](../构建/maven-build设计.md)第九节） |
| buildkitd | 集群内 Deployment+Service（与 go 流水线共用） |
| k8s-deploy-via-api | 部署模板与语言无关（只认 image-ref），Java 直接复用 |
| nexus-credentials / nexus-registry-credentials | 推送/拉取凭据 Secret（已有）；**注意**：docker-hosted 开 Force basic authentication 后匿名拉取失效，流水线 spec.imagePullSecrets 已声明 nexus-registry-credentials 供任务 Pod 拉取 maven-ci 等私有镜像 |

## 六、验收清单

提交一次完整运行后逐项核对：

| 节点 | 检查点 |
|---|---|
| git-sync | 出参 revision、workspace 路径正常 |
| maven-build | 日志 `产物名: xxx.jar`；出参路径存在；二次运行依赖缓存生效 |
| push-raw-nexus3 | nexus3 UI 里 `raw-hosted/app-name/env/<revision>.jar` 可见 |
| java-build-image | 生成的 Dockerfile 正确；tar 非空；架构 arm64 |
| push-image-nexus3 | 出参 ref `192.168.10.134:8082/app-name/env:revision`；nexus3 UI 可见 |
| deploy | Pod Running；`kubectl logs` 显示 java 启动；readiness 通过（/actuator/health 200） |
| 端到端 | `build-jdk-version=8` 再跑一次，maven-ci:temurin-8 与 java-runtime-base:temurin-8 全链路生效 |
