# java-maven-sdk-deploy-pipeline 流水线模板设计

> 目标清单：`pipelinetemplate/java-maven-sdk-deploy-pipeline.yaml`（本文第四节为完整内容）
> 任务模板：git-sync（已有）、maven-deploy（见 [maven-deploy 设计](../构建/maven-deploy设计.md)）
> 与应用流水线的分工：`java-maven-package-deploy-pipeline` 面向**应用**（打 jar → 打镜像 → 部署）；
> 本流水线面向 **SDK**（`mvn deploy` 按原始坐标发布到 maven 仓库，供 `<dependency>` 引用）。两条车道互不替代。

---

## 一、定位与整体链路

Java SDK 发布流水线（DAG），节点全部以 templateRef 引用 basetasktemplate 下已发布的 WorkflowTemplate，
本清单只做**编排与参数衔接**：

```
git-sync ──► maven-deploy ──► nexus3 maven-releases / maven-snapshots ──► 其他项目 <dependency> 引用
（已有）      （新）
```

只有两个节点。没有打镜像、没有部署、没有制品回传 pipeline-server（后端 `ArtifactTypeEnum` 暂无 MAVEN 类型，
强行按 RAW 回传会污染 RAW 列表——见 maven-deploy 设计 6.4）。

## 二、核心机制：两个路径参数直通，流水线零推断

发布范围由 `deploy-context-path` / `deploy-module-path` 两个相对工作区根的路径决定，**都由前端 git 树选目录产出**，
流水线原样透传给 maven-deploy，不做任何找根 / 改写：

| 两个路径的关系 | maven-deploy 的行为 |
|---|---|
| 指向同一目录（含默认 `.` + `.`） | 整树发布：`cd ctx && mvn clean deploy` |
| 不同，且 module 在 ctx 之下 | 单模块：`cd ctx && mvn clean deploy -pl ./<相对路径> [-am]` |
| module 不在 ctx 之下 | exit 100（配置期拒绝） |

为什么不自动找根、以及各种 monorepo 布局下该怎么填，见 maven-deploy 设计 5.1（含 8 种布局的验收表）。

## 三、参数衔接总表

| 来源 → 去向 | 说明 |
|---|---|
| `git-sync.build-workspace-path` → `maven-deploy.build-workspace-path` | 源码工作区（PVC 绝对路径），两个路径参数都相对它解析 |
| `workflow.deploy-context-path` → `maven-deploy.deploy-context-path` | mvn 执行目录，前端 git 树产出 |
| `workflow.deploy-module-path` → `maven-deploy.deploy-module-path` | 发布目标目录，前端 git 树产出 |
| `workflow.deploy-with-dependencies` → `maven-deploy.deploy-with-dependencies` | 单模块时是否连带上游（`-am`） |
| `workflow.build-jdk-version` → `maven-deploy.build-maven-image` | 派生 `maven-ci:3.9.9-temurin-<X>`（与应用流水线同一参数名、同一镜像） |
| `workflow.deploy-append-args` → `maven-deploy.deploy-append-args` | mvn 逃生舱，黑名单校验在任务模板内做 |
| `maven-deploy.deploy-artifact-ids` / `deploy-artifact-count` / `deploy-target-repo` → workflow outputs | 透出到 workflow 级，Argo UI 顶部直接可见，`argo get -o json` 可读 |

`git-sync.env` 固定传 `none`：SDK 不产出 raw / 镜像制品，env 只参与 git-sync 的目录命名，不需要区分环境
（SDK 的"环境"就是 pom 里的版本号：`-SNAPSHOT` 进 snapshots 仓，正式版本进 releases 仓）。

## 四、完整清单：java-maven-sdk-deploy-pipeline.yaml

```yaml
apiVersion: argoproj.io/v1alpha1
kind: WorkflowTemplate
metadata:
  name: java-maven-sdk-deploy-pipeline
  namespace: argo
  labels:
    app.kubernetes.io/name: java-maven-sdk-deploy-pipeline
    app.kubernetes.io/version: "0.0.1"
    app.kubernetes.io/part-of: pipeline
    kubernetes.io/os: linux
  annotations:
    app.kubernetes.io/description: "Java SDK 发布流水线（DAG）：git-sync 拉源码 → maven-deploy 执行 mvn deploy，把构件按原始 Maven 坐标发布到 nexus3 maven 仓库（-SNAPSHOT → maven-snapshots，否则 → maven-releases），供其他项目 <dependency> 引用。不打包镜像、不部署、不回传 pipeline-server（后端暂无 MAVEN 制品类型）。deploy-context-path / deploy-module-path 由前端 git 树选目录产出：两者指向同一目录即整树发布，否则 -pl 单模块（可选 -am 连带上游）。"
spec:
  workflowMetadata:
    labels:
      app.kubernetes.io/name: java-maven-sdk-deploy-pipeline
      app.kubernetes.io/part-of: pipeline
  serviceAccountName: argo
  # 拉取私有构建镜像（maven-ci）的凭据。
  # workflow 级声明兜底所有 templateRef 子任务 Pod（含 maven-deploy 的 maven-ci 构建镜像）；
  # Secret 为 dockerconfigjson 类型（type=kubernetes.io/dockerconfigjson，含 Nexus 凭据），
  # 需存在于 argo namespace。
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
    # Maven 私服配置（见 config/maven-settings-configmap.yaml，含上传凭证 <servers>；templateRef 不传播卷，须在此声明）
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
  arguments:
    parameters:
      # ======================== 源码（必填）================================
      - name: app-name
        value: "java-sdk-demo"
        description: "应用唯一标识（用作 git-sync 的仓库缓存/锁命名前缀，须 DNS-1123）"
      - name: git-url
        value: "git@gitlab.com:SeaYang2/java-sdk-demo.git"
        description: "GitLab 仓库 SSH URL，如 git@gitlab.com:xxx/yyy.git"
      - name: git-branch
        value: "master"
        description: "目标分支（发布 release 时通常为 master/main，SDK 版本以 pom 为准）"
      # ======================== 发布范围（必填，前端 git 树选目录产出）=================
      # 两个路径都相对工作区根（git-sync 同步出的仓库根目录）。模板不做任何推断：
      #   指向同一目录 → 整树发布（不加 -pl）；不同 → 单模块 -pl ./<相对路径>
      - name: deploy-context-path
        value: "."
        description: "mvn 执行目录（Reactor 根），相对工作区根，由前端 git 树选目录产出（如 .、./proj-a）。仓库根无 pom.xml 时选具体项目目录。默认 . 即仓库根"
      - name: deploy-module-path
        value: "."
        description: "发哪个目录，同样相对工作区根、由 git 树选目录产出（如 ./proj-a/api）。与 deploy-context-path 指向同一目录 = 整树发布；不同 = 单模块。两个默认 . 组合 = 仓库根整树"
      - name: deploy-with-dependencies
        value: "false"
        description: "两个路径不同（单模块）时生效：true 追加 -am，连带 Reactor 内上游模块（依赖 + 继承链）。整树时忽略"
      # ======================== 构建（可选）================================
      - name: build-jdk-version
        value: "17"
        description: "JDK 版本线（8 / 17）。派生构建镜像 maven-ci:3.9.9-temurin-<X>。扩展新版本时需先把对应镜像推入 nexus3"
      - name: deploy-append-args
        value: ""
        description: "追加到 mvn 命令尾部的参数（逃生舱），如 -P release、-Dmaven.javadoc.skip=true；会被黑名单校验，禁止覆盖 -s/-f/-pl/-am/-DdeployAtEnd 等"
  templates:
    - name: main
      dag:
        # git-sync → maven-deploy
        # 节点名与 templateRef 引用的模板名保持一致（与应用/Go 流水线惯例相同），UI/日志/出参引用不产生两套名字。
        tasks:
          # ============ 1. 代码同步 ============
          - name: git-sync
            templateRef:
              name: git-sync
              template: entrypoint
            arguments:
              parameters:
                - name: app-name
                  value: "{{workflow.parameters.app-name}}"
                # SDK 不产出 raw/镜像制品，env 只参与 git-sync 的目录命名；固定 none 与 git-sync 默认一致
                - name: env
                  value: "none"
                - name: pipeline-run-name
                  value: "{{workflow.name}}"
                - name: git-url
                  value: "{{workflow.parameters.git-url}}"
                - name: git-branch
                  value: "{{workflow.parameters.git-branch}}"

          # ============ 2. 发布到 nexus3 maven 仓库 ============
          - name: maven-deploy
            depends: git-sync
            templateRef:
              name: maven-deploy
              template: entrypoint
            arguments:
              parameters:
                - name: build-workspace-path
                  value: "{{tasks.git-sync.outputs.parameters.build-workspace-path}}"
                - name: deploy-context-path
                  value: "{{workflow.parameters.deploy-context-path}}"
                - name: deploy-module-path
                  value: "{{workflow.parameters.deploy-module-path}}"
                - name: deploy-with-dependencies
                  value: "{{workflow.parameters.deploy-with-dependencies}}"
                # JDK 版本线派生构建镜像：maven-ci:3.9.9-temurin-<X>
                - name: build-maven-image
                  value: "192.168.10.134:8082/maven-ci:3.9.9-temurin-{{workflow.parameters.build-jdk-version}}"
                - name: deploy-append-args
                  value: "{{workflow.parameters.deploy-append-args}}"
      # 把发布结果透出到 workflow 级，便于 Argo UI 顶部直接查看 / 外部脚本读取
      outputs:
        parameters:
          - name: deploy-artifact-ids
            valueFrom:
              parameter: "{{tasks.maven-deploy.outputs.parameters.deploy-artifact-ids}}"
          - name: deploy-artifact-count
            valueFrom:
              parameter: "{{tasks.maven-deploy.outputs.parameters.deploy-artifact-count}}"
          - name: deploy-target-repo
            valueFrom:
              parameter: "{{tasks.maven-deploy.outputs.parameters.deploy-target-repo}}"
```

## 五、前置条件

| 依赖 | 说明 |
|---|---|
| 基础任务模板已发布 | git-sync（已有）；maven-deploy（新增，清单见 [maven-deploy 设计](../构建/maven-deploy设计.md)第八节） |
| ConfigMap | `maven-settings-configmap`（0.0.2 起，含上传凭证 `<servers>`）、`nexus-config`（新增，`NEXUS_MAVEN_URL`）、`log-config`（已有）——**两个任务模板都通过 envFrom 读 ConfigMap，父流水线只需声明卷，不需要再声明 envFrom** |
| 卷 | 父流水线 `spec.volumes` 必须声明 `shared-data` / `maven-settings` / `gitlab-ssh`（templateRef 不传播卷） |
| 自定义镜像已推 nexus3 | `maven-ci:3.9.9-temurin-{8,17}`（与应用流水线共用，见 [自定义镜像构建与推送指南](../构建/自定义镜像构建与推送指南.md)） |
| nexus3 仓库 | `maven-releases`（hosted，Deployment policy = Disable Redeploy）、`maven-snapshots`（hosted，Allow Redeploy），二者均为 `maven-public` 组成员；`<server id>` 与仓库名同名 |
| Secret | `gitlab-ssh-secret`（拉源码）、`nexus-registry-credentials`（拉 maven-ci 镜像；流水线 `spec.imagePullSecrets` 已声明） |

## 六、验收清单

`argo submit --from workflowtemplate/java-maven-sdk-deploy-pipeline` 提交一次，逐项核对：

| 节点 | 检查点 |
|---|---|
| git-sync | 出参 `build-workspace-path` 正常；两个路径参数所选目录在工作区内存在 |
| maven-deploy | 日志 `执行目录（Reactor 根）` / `范围参数` 与所填路径一致；`legacy syntax` WARNING 为 0；无 401 / 400 |
| workflow outputs | `deploy-artifact-ids` 为 `groupId:artifactId:version` 逗号清单；`deploy-artifact-count` 等于清单条数；`deploy-target-repo` 为 `maven-snapshots` 或 `maven-releases` |
| nexus3 UI | Browse → 对应仓库下坐标目录可见，含 jar / pom / `.sha1` / `maven-metadata.xml` |
| 下游引用 | 另一个项目 pom 加 `<dependency>`（版本与 `deploy-artifact-ids` 一致），`mvn -U dependency:resolve` 能从 maven-public 解析到 |
| 失败路径 | 故意让某模块编译失败 → maven-deploy exit 110，nexus3 对应坐标目录 **0 个新文件**（deployAtEnd 生效） |
| 整树 vs 单模块 | 两个路径都选 `.` 跑一次（整树）；再把 `deploy-module-path` 改成某个子模块跑一次（单模块），对比 `deploy-artifact-count` |
