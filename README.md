# pipeline-manifests

> 基于 Argo Workflows 实现 CI/CD 流水线的全部 Kubernetes 清单文件，涵盖原子任务模板、流水线编排、基础设施配置与完整的设计文档。

本项目是流水线平台的清单文件仓库，平台还包含以下关联仓库：

| 仓库 | 说明 |
|------|------|
| [pipeline-server](https://github.com/SeaYang/pipeline-server) | 流水线平台后端 |
| [pipeline-frontend](https://github.com/SeaYang/pipeline-frontend) | 流水线平台前端 |
| [cix-cli](https://github.com/SeaYang/cix-cli) | 基础命令行工具 |

## 目录

- [仓库结构](#仓库结构)
- [核心模块](#核心模块)
- [流水线架构](#流水线架构)
- [快速开始：开发一条完整 CI 流水线](#快速开始开发一条完整-ci-流水线)
- [效果展示](#效果展示)

---

## 仓库结构

```
pipeline-manifests/
├── 环境搭建/                  # 从零搭建完整运行环境的教程与清单
│   ├── 虚拟机安装.md            #   虚拟机与 Linux 系统安装
│   ├── 镜像加速.md              #   Docker 镜像拉取加速方案
│   ├── k8s/                    #   Kubernetes 集群搭建（v1.23.3）
│   ├── docker/                 #   Docker 安装（v28.2.2）
│   ├── argo-workflows/         #   Argo Workflows 部署（v3.4.8）
│   ├── metrics-server/         #   metrics-server 部署（v0.6.1）
│   └── 制品仓库/               #   Nexus3 制品仓库搭建
├── basetasktemplate/          # 原子任务模板（WorkflowTemplate）
│   ├── code/                   #   代码同步
│   ├── build/                  #   编译与镜像构建
│   ├── deploy/                 #   K8s 部署（三种方案）
│   ├── nexus3/                 #   制品/镜像推送
│   └── tools/                  #   构建工具（buildkitd）
├── pipelinetemplate/          # 流水线模板（编排原子任务）
├── testtemplate/              # 测试用模板
├── config/                    # ConfigMap 配置
├── secrets/                   # Secret 凭据
├── pvc/                       # NFS 共享存储 PV/PVC
├── rbac/                      # RBAC 权限配置（部署角色、metrics 读取）
├── dockerfile/                # 自定义镜像 Dockerfile（运行时底座 + CI 构建容器）
└── docs/                      # 设计文档
```

---

## 核心模块

### basetasktemplate（原子任务模板）

每个文件是一个独立的 `WorkflowTemplate`，完成一个原子化的 CI/CD 步骤，可单独测试、复用和组合。按功能分为以下子目录：

| 目录 | 职责 |
|------|------|
| `code/` | 代码同步——SSH 拉取 Git 仓库并生成版本元数据（如 `git-sync`） |
| `build/` | 编译与镜像构建——编译原始制品比如jar、go二进制; 用 buildkitd 打包运行镜像 tar |
| `deploy/` | K8s 部署——提供三种方案：kubectl 直部署、调用部署服务 API、直调 k8s REST API |
| `nexus3/` | 制品推送——将镜像 tar 或原始制品（二进制/jar/dist 等）推送到 Nexus3 |
| `tools/` | 构建工具——部署 buildkitd 构建引擎，供镜像构建节点远程连接 |

### pipelinetemplate（流水线模板）

编排 basetasktemplate 中的原子任务，以 DAG 方式串联完整链路。例如 `go-cicd-pipeline` 将拉码 → 编译 → 打镜像 → 推送 → 部署组装为一条 Go 应用全链路 CICD 流水线。

### config / secrets / pvc（基础设施配置）

- **config/** — ConfigMap 配置：`pipeline-server-config`（pipeline-server 后端地址，各任务通过 envFrom 注入用于制品信息回传）、`nexus-config`（nexus3 仓库根地址：`NEXUS_MAVEN_URL` 供 maven-deploy 拼接上传地址；`NEXUS_GO_URL` 供 go-build 拼 GOPROXY，均通过 envFrom 注入）、`maven-settings-configmap`（Maven 任务共用的 settings.xml，subPath 挂载到 `/root/.m2/settings.xml`：mirror 指 maven-public，`<servers>` 为 deploy 上传凭证）、`log-config`（统一日志函数库 LOG_SH，颜色+时间戳，各任务 envFrom 注入后 `eval "$LOG_SH"` 使用）
- **secrets/** — 凭据管理，包括 Git 仓库 SSH 私钥（`gitlab-ssh-secret`，git-sync 拉主仓库）、GitLab HTTPS token（`gitlab-netrc-secret`，go-build 拉私有模块）、Nexus3 登录凭据等
- **pvc/** — 基于 NFS 的共享存储 PV/PVC，跨 Pod 传递构建产物
- **rbac/** — RBAC 权限配置，包括部署角色的 Role/RoleBinding（`deploy-role.yml`，供部署节点操作 K8s 资源）与 Argo Server 节点指标读取权限（`argo-server-node-metrics-reader.yml`）

### dockerfile（自定义镜像）

存放自定义镜像的 Dockerfile（一个目录一个镜像 tag：`<镜像名>/<tag>/Dockerfile`）。运行时底座：`go-runtime-base/alpine-3.22`（Go 静态二进制）、`java-runtime-base/temurin-{8,17}`（Java JRE）；构建容器：`maven-ci/3.9.9-temurin-{8,17}`、`golang-ci/1.26.4-alpine`（Go + git，官方 alpine 没有 git）。构建/推送见 docs/构建/自定义镜像构建与推送指南.md。

### testtemplate（测试模板）

用于验证 templateRef 编排与参数衔接机制的测试模板，例如 `loop-print` 循环打印当前时间。

### docs（设计文档）

| 目录 | 文档 |
|------|------|
| **代码** | [git-sync 设计](docs/代码/git-sync设计.md) |
| **构建** | [go-build 设计](docs/构建/go-build设计.md)、[Go 私有模块设计](docs/构建/go私有模块设计.md)（.netrc 认证 / GOMODCACHE 挂 PVC / Nexus go 代理）、[maven-build 设计](docs/构建/maven-build设计.md)、[maven-deploy 设计](docs/构建/maven-deploy设计.md)、[镜像构建与推送设计](docs/构建/镜像构建与推送设计.md) |
| **部署** | [go-k8s-deploy 设计](docs/部署/go-k8s-deploy设计.md)、[via-service 设计](docs/部署/go-k8s-deploy-via-service设计.md)、[via-api 设计](docs/部署/k8s-deploy-via-api设计.md) |
| **存储** | [基于 NFS 的 PV/PVC 共享存储搭建](docs/存储/基于NFS的PV-PVC共享存储搭建.md) |
| **工具** | [Go 运行时基础镜像构建](docs/工具/go运行时基础镜像构建.md) |
| **流水线模板** | [go-cicd-pipeline 设计](docs/流水线模板/go-cicd-pipeline设计.md)、[java-maven-package-deploy-pipeline 设计](docs/流水线模板/java-maven-package-deploy-pipeline设计.md)、[java-maven-sdk-deploy-pipeline 设计](docs/流水线模板/java-maven-sdk-deploy-pipeline设计.md) |

---

## 流水线架构

以 `go-cicd-pipeline` 为例，5 个原子任务以 DAG 方式编排，通过 **共享 PVC 传递大文件产物** + **Argo output parameter 传递元数据** 实现节点间衔接：

```mermaid
flowchart LR
    A["1. git-sync<br/>拉取代码 + 版本元数据"] --> B["2. go-build<br/>编译静态二进制"]
    B --> C["2.5 push-raw-nexus3<br/>上传原始制品"]
    B --> D["3. go-build-image<br/>打包运行镜像 tar"]
    D --> E["4. push-image-nexus3<br/>推送镜像到 Nexus3"]
    C --> F["5. k8s-deploy-via-api<br/>部署到 K8s"]
    E --> F
```

**数据流转说明：**

- **大文件产物**（源码、二进制、镜像 tar）通过共享 PVC（`nfs-pvc`）在节点间传递，每个 pipeline-run 使用隔离的子目录
- **小元数据**（commit-id、产物路径、镜像 ref 等）通过 Argo 的 `tasks.<name>.outputs.parameters` 在 DAG 中传递
- **部署节点**同时依赖镜像推送和制品上传，确保部署前所有制品就绪

---

## 快速开始：开发一条完整 CI 流水线

以 Go Web 项目为例，从零到一跑通完整的 CICD 流水线。

### 1. 环境准备

按顺序完成以下环境搭建（教程见 `环境搭建/` 目录）：

| 步骤 | 文档 | 说明 |
|------|------|------|
| ① 虚拟机 | [虚拟机安装.md](环境搭建/虚拟机安装.md) | VMware + Ubuntu |
| ② 镜像加速 | [镜像加速.md](环境搭建/镜像加速.md) | 解决国内拉取 Docker 镜像问题 |
| ③ Docker | [docker_v28.2.2.md](环境搭建/docker/docker_v28.2.2.md) | 容器运行时 |
| ④ K8s 集群 | [v1.23.3.md](环境搭建/k8s/v1.23.3.md) | Kubernetes 集群 |
| ⑤ Argo Workflows | [v3.4.8.md](环境搭建/argo-workflows/v3.4.8.md) | 流水线引擎 |
| ⑥ metrics-server | [v0.6.1搭建.md](环境搭建/metrics-server/v0.6.1搭建.md) | 集群资源指标（kubectl top） |
| ⑦ Nexus3 | [nexus3搭建.md](环境搭建/制品仓库/nexus3搭建.md) | 制品与镜像仓库 |
| ⑧ NFS 共享存储 | [基于NFS的PV-PVC共享存储搭建.md](docs/存储/基于NFS的PV-PVC共享存储搭建.md) | 跨 Pod 共享构建产物 |

### 2. 部署基础设施清单

```bash
# Secret 凭据（按需修改其中的私钥/密码）
kubectl apply -f secrets/   # 含 gitlab-netrc-secret（go 私有模块 token），使用前先填入真实 token

# 共享存储
kubectl apply -f pvc/

# ConfigMap（pipeline-server 地址 + 统一日志函数库 log-config）
kubectl apply -f config/

# 构建工具（buildkitd 构建引擎）
kubectl apply -f basetasktemplate/tools/

# RBAC（部署权限 + pipeline-server 节点读取权限）
kubectl apply -f rbac/
```

### 3. 部署原子任务模板

```bash
kubectl apply -f basetasktemplate/code/
kubectl apply -f basetasktemplate/build/
kubectl apply -f basetasktemplate/nexus3/
kubectl apply -f basetasktemplate/deploy/
```

### 4. 部署流水线模板

```bash
kubectl apply -f pipelinetemplate/
```

### 5. 提交运行

**方式一：Argo UI**

打开 Argo Workflows Web UI → Submit New Workflow → 选择 `go-cicd-pipeline` 模板 → 填写参数 → Submit。

**方式二：Argo CLI**

```bash
argo submit --from workflowtemplate/go-cicd-pipeline \
  -p app-name=go-web-demo \
  -p git-url=git@gitlab.com:your-org/go-web-demo.git \
  -p git-branch=master \
  -p env=dev \
  -n argo
```

### 6. 自定义扩展

| 需求 | 做法 |
|------|------|
| **构建不同项目** | 修改 `app-name`、`git-url`、`git-branch` 等参数 |
| **切换部署方案** | 将流水线中 `k8s-deploy-via-api` 的 `templateRef.name` 改为 `go-k8s-deploy`（kubectl）或 `go-k8s-deploy-via-service`（部署服务） |
| **新增测试节点** | 在 DAG 中添加 task，`depends: go-build`，编写对应的 basetasktemplate |
| **并行上传制品** | 参考 `push-raw-nexus3` 与 `go-build-image` 的并行编排方式 |
| **新增语言支持** | 在 `basetasktemplate/build/` 下新增对应语言的编译模板，复用 `push-image-nexus3` 和部署模板 |

---

## 效果展示

以`go-cicd-pipeline`为例，在 Argo Workflows 中的运行效果：

<img src="./环境搭建/images/go-cicd-pipeline.png" alt="go-cicd-pipeline" width="100%">
