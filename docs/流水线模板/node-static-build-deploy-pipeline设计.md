# node-static-build-deploy-pipeline 技术设计

> 清单文件（规划）：[node-static-build-deploy-pipeline.yaml](../../pipelinetemplate/node-static-build-deploy-pipeline.yaml)
>
> 面向 **Vue / React 等前端静态应用** 的构建、打包、发布流水线：拉代码 → 装依赖构建 → nginx 静态镜像 → 推送制品库 → 部署到 k8s，旁路并行留档一份 zip 制品用于追溯与回滚。

---

## 目录

- [一、背景与定位](#一背景与定位)
- [二、设计目标](#二设计目标)
- [三、整体架构](#三整体架构)
- [四、核心任务设计](#四核心任务设计)
  - [1. node-build：装依赖 + 构建 + 产物归集](#1-node-build装依赖--构建--产物归集)
  - [2. node-static-build-image：nginx 静态镜像构建](#2-node-static-build-imagenginx-静态镜像构建)
  - [3. artifact-archive → push-raw-nexus3：产物留档](#3-artifact-archive--push-raw-nexus3产物留档)
  - [4. k8s-deploy-via-api：部署发布](#4-k8s-deploy-via-api部署发布)
- [五、环境差异化设计（双模）](#五环境差异化设计双模)
- [六、nginx 静态资源基础镜像设计](#六nginx-静态资源基础镜像设计)
- [七、依赖下载加速设计（Nexus3）](#七依赖下载加速设计nexus3)
- [八、错误码约定](#八错误码约定)
- [九、优化与扩展方向](#九优化与扩展方向)
- [十、清单落位规划](#十清单落位规划)
- [十一、完整文件清单内容](#十一完整文件清单内容)
- [十二、自测方案](#十二自测方案)

---

## 一、背景与定位

前端静态应用（Vue / React 等）经构建工具（Vite / webpack）编译后，产出的是纯静态资源（html / js / css / 图片），运行时只需要一个静态文件服务器。本流水线为这类应用提供标准发布路径：

```
git-sync ──> node-build ──> node-static-build-image ──> push-image-nexus3 ──> k8s-deploy-via-api
 (拉源码)     (装依赖+构建)      (打 nginx 静态镜像 tar)      (推到 nexus3)         (直调 k8s API 部署)
                  │
                  └──> artifact-archive ──> push-raw-nexus3
                       (产物 zip 压缩)         (传 raw 仓库留档)
```

流水线模板本身是 **纯编排层**：只定义 DAG 与参数衔接，所有具体逻辑下沉到基础任务模板（`WorkflowTemplate`），通过 `templateRef` 按名引用。

**节点职责一览**：

| 子任务 | 定位 | 状态 |
| --- | --- | --- |
| `git-sync` | 同步 Git 仓库到共享 PVC，算出版本元数据（commit、时间戳、revision） | 复用 [git-sync.yaml](../../basetasktemplate/code/git-sync.yaml) |
| `node-build` | 装依赖 + 执行构建脚本 + 必要校验 + 产物归集到 PVC | **本次新增** |
| `node-static-build-image` | 用 buildkitd 把 dist 包装成 nginx 静态镜像，导出 docker tar | **本次新增** |
| `push-image-nexus3` | 用 skopeo 把 docker tar 推送到 nexus3 docker-hosted 仓库 | 复用 [push-image-nexus3.yaml](../../basetasktemplate/nexus3/push-image-nexus3.yaml) |
| `k8s-deploy-via-api` | 直调 k8s API（Server-Side Apply）创建/更新 Deployment+Service，轮询就绪 | 复用 [k8s-deploy-via-api.yaml](../../basetasktemplate/deploy/k8s-deploy-via-api.yaml) |
| `artifact-archive` | 产物目录压缩为 zip（留档用） | **本次新增** |
| `push-raw-nexus3` | zip 上传 nexus3 raw-hosted 仓库（留档/回滚用） | 复用 [push-raw-nexus3.yaml](../../basetasktemplate/nexus3/push-raw-nexus3.yaml) |

运行环境：k8s + Argo Workflows + 基于 NFS 的共享 PVC（`nfs-pvc`），全部任务在 `argo` 命名空间。

---

## 二、设计目标

| 目标 | 说明 |
| --- | --- |
| **职责单一** | 流水线只做编排与参数衔接；任务模板可独立迭代、独立测试 |
| **三包管理器一套逻辑** | npm / yarn（classic v1）/ pnpm 共用一个构建模板，差异以「策略表」分发，不拆模板 |
| **双模环境差异** | 以「按环境构建」为默认主线（公司主流实践，构建脚本区分环境）；镜像基础设施同时内置「一次构建多处部署」能力（nginx 模板渲染 + 运行时 config.js），作为演进方向预留 |
| **简单优先、可演进** | v1 依赖加速只走 Nexus3 代理一层；本地缓存、CDN、lint/test 均作为明确的后续优化方向预留扩展位 |
| **最少必填** | 用户只需提供 `app-name`、`git-url`、`git-branch` 即可跑通，其余带合理默认 |
| **单一制品版本** | 整条链共享同一个 `revision`（git-sync 算出）作为镜像 tag 与留档路径，保证唯一、可追溯 |
| **小数据走 param，大产物走 PVC** | 节点间只传路径/元数据（parameters），源码、dist、镜像 tar 都落在共享 PVC |
| **必要校验内建** | package.json / lock 文件 / dist / index.html 缺失即快速失败，错误信息可指导修复 |

---

## 三、整体架构

所有构建相关 Pod 挂载**同一个 NFS PVC** 到 `/shared-data`，节点间只传「路径」不传文件。`k8s-deploy-via-api` 不挂 PVC（用 in-cluster ServiceAccount token + CA 直连 k8s API）。

```mermaid
flowchart TD
    PVC[("PVC: nfs-pvc<br/>RWX (NFS) / 挂载点 /shared-data")]
    SEC[("Secret: git ssh 凭据<br/>挂载点 /git-ssh")]
    NPMRC[("ConfigMap: npmrc<br/>.npmrc 指向 nexus3 npm-group")]

    subgraph DAG["WorkflowTemplate: node-static-build-deploy-pipeline"]
        T1["git-sync<br/>拉源码 + 算 revision"]
        T2["node-build<br/>装依赖 + 构建 + 校验 + 归集"]
        T3["node-static-build-image<br/>FROM nginx-base + COPY dist<br/>导出镜像 tar"]
        T4["push-image-nexus3<br/>skopeo 推送镜像"]
        T5["k8s-deploy-via-api<br/>部署 + 轮询就绪<br/>(不挂 PVC)"]
        T6["artifact-archive<br/>产物 zip 压缩"]
        T7["push-raw-nexus3<br/>zip 传 raw 仓库留档"]
        T1 --> T2 --> T3 --> T4 --> T5
        T2 --> T6 --> T7 --> T5
    end

    PVC -.挂载.-> T1
    PVC -.挂载.-> T2
    PVC -.挂载.-> T3
    SEC -.挂载.-> T1
    NPMRC -.挂载.-> T2
```

**任务间数据传递的两种方式**：

| 方式 | 机制 | 用途 |
| --- | --- | --- |
| 文件传递 | 共享 PVC（挂载 `/shared-data`） | 源码工作区、dist 产物、镜像 tar、zip 留档 |
| 参数传递 | 任务内写 `/tmp/xxx` 文件 + `outputs.parameters.valueFrom.path` | 产物路径、revision、镜像名等元数据 |

**关键参数衔接**：

| 参数 | 生产者 | 消费者 | 说明 |
| --- | --- | --- | --- |
| `build-workspace-path` | git-sync | node-build | 源码在 PVC 上的绝对路径 |
| `revision` | git-sync | 全链路 | 版本号（时间戳+短 commit），作镜像 tag 与留档路径 |
| `build-artifact-path` | node-build | node-static-build-image / artifact-archive | dist 归集后的产物目录 |
| `nexus-image-ref` | push-image-nexus3 | k8s-deploy-via-api | 完整镜像引用（registry/repo:tag） |

---

## 四、核心任务设计

### 1. node-build：装依赖 + 构建 + 产物归集

名字叫 build，实际做 **「装依赖 + 构建 + 必要校验 + 产物归集」四合一**。

**构建镜像**：自维护的 `node-ci` 镜像（[dockerfile/node-ci/](../../dockerfile/node-ci)，首版 `22.21.1` = Node 22 LTS）：官方完整版 node 镜像（自带 npm / yarn 1.22 / corepack，且基于 buildpack-deps 自带 git 与 gcc/make/python3 编译链，覆盖 npm 的 git 依赖与 node-gyp 原生编译场景）+ CI 工具层（rsync / jq / zip 等）+ pnpm 全局回退版本。镜像 tag 固定、推送内网 nexus3，构建一致性不依赖 docker.io 浮动 tag。**多版本扩展**：复制版本目录、仅改 FROM 一行即可新增版本线（如将来加 24.x），用户经 `node-build-image` 入参换 tag 选择（与 maven-ci 的多 JDK 线同一约定）。

**入参（重点）**：

| 入参 | 默认 | 说明 |
| --- | --- | --- |
| `build-workspace-path` | — | git-sync 输出的源码路径 |
| `build-context-path` | `.` | 构建子目录（支持 monorepo 单包构建） |
| `node-package-manager` | `npm` | 包管理器：`npm` / `yarn` / `pnpm`（保留 node 前缀，与其他技术栈任务的同类参数区分） |
| `node-build-arguments` | `build` | 构建脚本名；「按环境构建」的项目传 `build:test` / `build:prod` 等（见 [五、环境差异化设计](#五环境差异化设计双模)） |
| `node-build-dist-path` | `./dist` | 构建产物目录（相对构建目录） |
| `build-artifact-name` | — | 产物归档名 |

> **两个刻意收敛的点**：
>
> - 产物归档根目录 `/shared-data/target` **收敛为模板内常量，不作为入参**——PVC 挂载路径是平台内部约定、不会变；ConfigMap 留给真正跨模板共享且可能变更的值（如 Nexus 地址），路径常量直接写在模板里最直白；
> - **index.html 校验固定开启、不设开关**——本模板服务的就是前端静态应用，dist 下没有 index.html 一定是构建出了问题，必须快速失败。

**出参**：

| 出参 | 值 | 消费者 |
| --- | --- | --- |
| `build-artifact-path` | `/shared-data/target/{{workflow.name}}/{{build-artifact-name}}` | node-static-build-image / artifact-archive |

#### 1.1 包管理器：为什么共用一套构建逻辑

npm / yarn / pnpm 三者**形似而神不同**：共享 `package.json` 这个「意图清单」，都产出 `node_modules`，但 lock 文件、安装命令、缓存目录、node_modules 结构各不相同：

| 维度 | npm | yarn classic (v1) | pnpm |
| --- | --- | --- | --- |
| 清单文件 | package.json | package.json | package.json |
| lock 文件 | package-lock.json | yarn.lock | pnpm-lock.yaml |
| 可复现安装命令 | `npm ci` | `yarn install --frozen-lockfile` | `pnpm install --frozen-lockfile` |
| 包缓存目录 | `~/.npm` | `yarn cache dir`（默认 `~/.cache/yarn`） | pnpm store（content-addressable） |
| node_modules 结构 | 扁平提升 | 扁平提升 | **符号链接 → 全局 store** |
| 配置文件 | .npmrc | **.yarnrc**（不读 .npmrc，CI 通过 `YARN_REGISTRY` 环境变量注入） | .npmrc |

差异虽多，但**构建主流程 80% 完全一致**（校验 lock → 装依赖 → 跑 build → 校验 dist → 归集产物），真正不同的只有「lock 文件名 / 安装命令 / 缓存目录」三个值。因此采用**单模板 + 策略表分发**，不拆成三个模板（拆开后缓存逻辑、归集逻辑等任何调整都要改三遍，必然腐化）：

```sh
pm="{{inputs.parameters.node-package-manager}}"
case "$pm" in
  npm)  LOCK_FILE="package-lock.json"; INSTALL_CMD="npm ci";                          ;;
  yarn) LOCK_FILE="yarn.lock";         INSTALL_CMD="yarn install --frozen-lockfile";  ;;
  pnpm) LOCK_FILE="pnpm-lock.yaml";    INSTALL_CMD="pnpm install --frozen-lockfile";  ;;
  *)    echo "[Error] 不支持的包管理器: $pm（仅支持 npm / yarn / pnpm）"; exit 110    ;;
esac
```

三个命令都是各自生态的**可复现安装**模式：严格按 lock 文件安装、不解析新版本、不更新 lock 文件，保证「这次构建和下次构建装出来的东西一致」。

**版本管理**：CI 镜像内置 corepack，项目 `package.json` 声明了 `packageManager` 字段（如 `"packageManager": "pnpm@9.15.0"`）时自动激活对应版本，避免「CI 镜像里的 yarn 版本和开发者本地不一致」这类玄学问题。两个边界：① node-ci 镜像对三种包管理器都内置了回退版本（npm / yarn 随官方完整版镜像，pnpm 全局安装固定版本），corepack 失效时降级为镜像自带版本、仅告警不失败；② corepack 新版本对无 integrity hash 的 `packageManager` 声明行为有收紧趋势，若激活失败可在字段中补 hash（如 `pnpm@9.15.0+sha512....`）。

**yarn 支持范围说明**：仅支持 yarn classic（v1）。yarn berry（v2+）默认 PnP 模式**不产生 node_modules**、配置文件换成 `.yarnrc.yml`，属于另一套体系，v1 不支持；berry 项目若设了 `nodeLinker: node-modules` 则行为与 v1 接近，可顺带兼容，但不做保证。

**yarn.lock 公网 URL 处理**：yarn classic 把生成 lock 时的 registry **原样写进 `resolved`**（开发者在公网环境执行 `yarn install`，lock 里就是 `https://registry.yarnpkg.com/...`），且 `--frozen-lockfile` 安装阶段对该 URL **原样请求，不受 `YARN_REGISTRY` 影响**——内网 CI 直连公网就会 `ENOTFOUND`。npm / pnpm 的 lock 本身存相对路径，没有这个问题。模板在安装前**只把公网 npm registry（`registry.yarnpkg.com` / `registry.npmjs.org`）的整段前缀替换为 `YARN_REGISTRY`**（Nexus），`#sha1` 校验保留、frozen 模式不报不一致。**其余 URL 一律原样保留**：内网 Nexus lock、GitHub tarball、私有 registry、已是相对路径的条目都不会被动——尤其不能"砍 host 留路径"，否则 Nexus 的 `/repository/npm-group/` 会被当成包路径导致 404。其他公网 registry（如 npmmirror）不改写、只告警，交由用户决定。这是对存量仓库的兜底；治本仍是开发者在本地配好 Nexus registry 后重新生成 lock。

#### 1.2 lock 文件：以声明为准，不做优先级猜测

lock 文件是**可复现构建的前提**（没有 lock，今天装 4.17.20、明天装 4.17.21，构建不可复现）。脚本按「声明的包管理器 → lock 文件」严格映射：

```sh
# 1. 声明的 lock 文件必须存在
if [ ! -f "$LOCK_FILE" ]; then
  echo "[Error] 声明使用 $pm，但缺少 $LOCK_FILE"
  echo "[提示] 请在本地执行 $pm install 生成 lock 文件后提交"
  exit 110
fi

# 2. 反向校验：存在"别人"的 lock 文件 → 警告（不强制失败，兼容历史仓库）
for f in package-lock.json yarn.lock pnpm-lock.yaml; do
  if [ "$f" != "$LOCK_FILE" ] && [ -f "$f" ]; then
    echo "[Warning] 检测到多余的 lock 文件 $f，与声明的包管理器 $pm 不符，建议删除"
  fi
done
```

不做「存在多个 lock 时猜一个」的优先级探测——以声明为准，报错更精准（「缺 package-lock.json」比「缺三种 lock 之一」更能指导修复），逻辑也更直白。

#### 1.3 安装失败：直接失败，不做花哨重试

v1 的依赖全部走 Nexus 内网代理下载，**没有本地包缓存，`--prefer-offline` 无缓存可命中、没有意义，不带**。install 失败即 exit 110；瞬时网络抖动如需兜底，由 Argo 层面的 `retryStrategy` 负责，不塞进脚本逻辑。

#### 1.4 构建与产物归集

```
install（失败 exit 110）
  → run <node-build-arguments>（构建，失败 exit 110）
  → 校验 dist 目录存在（缺失 exit 110）
  → 校验 dist/index.html 存在（缺失 exit 110，固定检查）
  → cp -a dist → 产物根/dist/，package.json + lock 文件 → 产物根/
  → 写出 build-artifact-path（= 产物根目录）
```

产物目录结构刻意设计为「**dist 收进子目录、依赖清单放产物根**」：

```
/shared-data/target/<run-name>/<artifact-name>/
├── dist/              # 纯静态产物（镜像只 COPY 这个子目录）
├── package.json       # 依赖清单（留档追溯用）
└── package-lock.json  # 精确依赖版本（留档追溯用）
```

**为什么不能平铺**：镜像构建只 COPY `dist/` 子目录，若依赖清单与 dist 平铺且一并进镜像，package.json / lock 会经 nginx 被公开下载（依赖版本信息泄露）。留档 zip 则打包整个产物根，证据链完整。

产物里**附带 package.json 与 lock 文件**：留档 zip 内可追溯「这份产物是用什么依赖版本构建的」。

### 2. node-static-build-image：nginx 静态镜像构建

在上游 node-build 产出的 dist 基础上，用 buildctl（直连集群内 buildkitd，`tcp://buildkitd:1234`）包装成 nginx 静态镜像，导出 docker tar 落到共享 PVC，并把 tar 路径暴露给下游 push-image-nexus3。**本节点只做「打包装镜像」，不重新构建前端**。

构建上下文极简，Dockerfile 由模板内联生成（无需独立 Dockerfile 仓库）：

```dockerfile
ARG BUILD_STATIC_BASE_IMAGE_NAME
FROM ${BUILD_STATIC_BASE_IMAGE_NAME}
COPY dist/ /usr/share/nginx/html/
```

注意只 COPY 产物根下的 `dist/` 子目录——产物根附带的 package.json / lock 文件不进镜像（避免经 nginx 暴露依赖清单）。

| 入参 | 说明 |
| --- | --- |
| `build-artifact-path` | node-build 归集的产物目录（在共享 PVC 上） |
| `build-image-name` / `build-image-tag` | 镜像名 / tag（tag 取 git-sync 的 revision） |
| `build-static-base-image-name` | nginx 静态基础镜像（见 [六、nginx 静态资源基础镜像设计](#六nginx-静态资源基础镜像设计)） |
| `build-image-target-path` | PVC 中镜像 tar 输出根目录（默认 `/shared-data/image`） |
| `buildkit-addr` / `buildkit-image` | buildkitd 地址 / buildctl 客户端镜像（与 buildkitd 版本匹配） |

出参：`build-image-tar-path`（供 push-image-nexus3 消费）。

### 3. artifact-archive → push-raw-nexus3：产物留档

与主链路（镜像）并行的旁路：产物目录 `zip -rq` 整体压缩（产物根只含 dist/ + package.json + lock，无需排除规则），上传 nexus3 raw-hosted 仓库，路径 `<app-name>/<env>/<revision>.zip`（zip 文件名 = build-artifact-name = revision，同 env 下多版本天然可区分）。

价值：**与部署无关的「事实存档」**——镜像仓库可能被清理，raw 留档是回滚与审计的兜底；zip 内附带的 package.json + lock 文件构成完整的构建证据链。

### 4. k8s-deploy-via-api：部署发布

复用现有部署模板：Server-Side Apply 创建/更新 Deployment + Service，轮询 `availableReplicas` 就绪。前端静态应用的部署参数特征：

| 入参 | 前端场景取值 | 说明 |
| --- | --- | --- |
| `image-ref` | push-image-nexus3 输出的完整镜像名 | — |
| `deploy-container-port` | `80` | nginx 静态基础镜像监听端口（官方 nginx 镜像，监听 80） |
| `deploy-health-path` | `/healthz` | 由基础镜像提供 |
| 环境变量注入 | 暂不支持 | **现有部署模板无 env 注入参数**，模式二落地需为 k8s-deploy-via-api 扩展 `deploy-env-vars`（小型改动，见 [九、优化与扩展方向](#九优化与扩展方向)） |


注意 DAG 上部署节点同时依赖推镜像与留档（`depends: push-image-nexus3 && push-raw-nexus3`）——这是刻意设计：保证「发布出去的版本一定有留档」；代价是 raw 留档失败会阻塞发布，若希望解耦可改为只依赖 push-image-nexus3。

---

## 五、环境差异化设计（双模）

### 5.1 问题：前端产物不是「一次构建、处处运行」的

与 Java 产物（jar/class 字节码环境无关）不同，主流前端构建工具的环境变量是**构建期静态替换**进产物的：

- **Vite 官方文档**：`import.meta.env` 下的变量在 build 时被静态替换（为了 tree-shaking 生效）；`vite build --mode staging` 会加载 `.env.staging`。→ [Vite - Env Variables and Modes](https://vite.dev/guide/env-and-mode.html)
- **Create React App 官方文档**："The environment variables are embedded during the build time. Since Create React App produces a static HTML/CSS/JS bundle, it can't possibly read them at runtime." → [CRA - Adding Custom Environment Variables](https://create-react-app.dev/docs/adding-custom-environment-variables/)

所以「不同环境后端域名不同」这类差异，必须显式设计解决方案。业界有两大流派，本流水线**两种都支持**。

### 5.2 先把「环境差异」拆成两类

| 差异类型 | 例子 | 能否挪到运行时 |
| --- | --- | --- |
| **只是值不同** | 后端 API 域名、WebSocket 地址、埋点 key | ✅ 能（nginx 反代 / 运行时 config.js）→ 一次构建可行 |
| **行为/代码不同** | sourcemap 开关、vconsole 调试面板、feature flag、压缩混淆策略 | ❌ 不能 → 只能按环境构建 |

多数项目 90% 的差异是「值不同」，少数是「行为不同」。

### 5.3 模式一：按环境构建（主线，默认）

**这是公司内部的主流实践**，也是本流水线的默认推荐。每个环境跑一条流水线实例，环境差异体现在**构建脚本**上：

```
node-build-arguments: build:test     →  vite build --mode test       → 加载 .env.test
node-build-arguments: build:prod     →  vite build --mode production → 加载 .env.production
```

- ✅ 简单直接，支持环境差异化代码（feature flag、调试工具、sourcemap）；
- ✅ 与国内前端团队主流协作习惯一致；
- ❌ 各环境产物不是同一份字节，「test 测的不完全是 prod 发的」；
- ❌ 构建次数 × 环境数。

流水线层面的支持：`env` 参数参与镜像 repo 名（`app-name/env`，如 `node-static-demo/test:<revision>`）与留档路径（`<app-name>/<env>/`），tag 仍取全链路统一的 revision；`node-build-arguments` 由调用方按环境传入。

### 5.4 模式二：一次构建，多处部署（镜像基础设施内置）

前提：把所有「只是值不同」的配置挪出构建期。两个手段：

**a) nginx 反向代理（主用）**：前端代码**永远只写相对路径** `/api/...`，后端域名差异完全下沉到部署层：

```nginx
# pipeline-templates/api-proxy.conf.template —— 注入 BACKEND_UPSTREAM 时由 entrypoint 渲染到
# /etc/nginx/pipeline-extra/（server 块内 include 该目录；裸 location 不能直接进 conf.d——那是 http 上下文）
location /api/ {
    proxy_pass ${BACKEND_UPSTREAM};   # 由 Deployment 环境变量注入
    proxy_set_header Host $host;
}
```

nginx 官方 docker 镜像**原生内置**模板渲染机制：启动时自动对 `/etc/nginx/templates/*.template` 执行 envsubst 输出到 `/etc/nginx/conf.d/`。→ [nginx/docker-nginx 官方 entrypoint 脚本](https://github.com/nginx/docker-nginx/blob/master/stable/debian/20-envsubst-on-templates.sh)

**b) 运行时 config.js（辅助）**：前端必须直连外部域名、不能走同域代理时（跨域第三方服务、独立 WebSocket 域名），用容器 entrypoint 生成运行时配置：

```sh
# entrypoint 片段：按白名单变量 envsubst 生成 config.js（默认白名单 API_BASE / APP_ENV）
envsubst '${API_BASE} ${APP_ENV}' < config.template.js > /usr/share/nginx/html/config.js
```

```js
// config.template.js —— index.html 在业务 bundle 之前 <script src="/config.js">
window.__APP_CONFIG__ = { API_BASE: "${API_BASE}" };
```

代码里读 `window.__APP_CONFIG__` 而不是 `import.meta.env`。这是社区公认的 SPA「build once, deploy anywhere」标准做法。→ [Vite Discussion #23326: Injecting runtime environment variables](https://github.com/vitejs/vite/discussions/23326)

**注意点**：

| 事项 | 说明 |
| --- | --- |
| config.js 加载顺序 | 必须在业务 bundle **之前**加载（放 `<head>`、不参与打包），否则读到 undefined |
| config.js 缓存 | nginx 必须对其 `no-store`，否则改了环境变量浏览器还拿旧的 |
| 不放密钥 | 前端配置对浏览器天然公开，密钥必须留在后端 |
| read-only rootfs | 容器只读根文件系统时，config.js 所在目录要挂 emptyDir |
| 白名单变量 | entrypoint 只对 `CONFIG_JS_VARS`（默认 `API_BASE APP_ENV`）声明的变量做替换；应用自带 config.template.js 用到新变量时需同步注入该环境变量，未声明的变量会原样留在产物里 |

### 5.5 双模如何共存于一条流水线

流水线与任务模板**不强制任何一种模式**：

- 模式一的用户：传 `node-build-arguments=build:test`，镜像 repo 名带环境（`app-name/env`，tag 仍为统一 revision）；
- 模式二的用户：构建命令恒为 `build`（产物环境无关），差异由部署层环境变量注入（`BACKEND_UPSTREAM` / `API_BASE`）、nginx 基础镜像负责渲染——镜像侧能力已内置进基础镜像，部署侧需先为部署模板扩展 env 注入参数（小型改动，见 [九、优化与扩展方向](#九优化与扩展方向)）。

**如何判断一个项目该用哪种模式**：看代码里环境差异的注入方式——用了 `import.meta.env` / `process.env.REACT_APP_*` 写死环境值 → 只能模式一；代码里只请求相对路径 `/api`、配置走运行时注入 → 模式二。

**实测案例**：个人项目 [pipeline-frontend](https://github.com/SeaYang/pipeline-frontend) 恰好是模式二的实践——无 `.env` 分环境文件、无 `build:test` / `build:prod` 脚本，代码只请求相对路径 `/api`，容器启动时由 entrypoint 把 `BACKEND_URL` 环境变量注入 nginx 反代配置，一份构建产物即可部署到所有环境。但要注意：**这只是模式二「长什么样」的参考样本，公司级项目的主流做法是模式一**——本流水线以模式一为默认主线，模式二作为演进方向预留（环境数量增多、构建耗时变长时，应用只需改代码读配置的方式 + 部署参数，流水线零改动）。

---

## 六、nginx 静态资源基础镜像设计

### 6.1 两层镜像结构

| 层 | 镜像 | 内容 | 构建频率 |
| --- | --- | --- | --- |
| 基础层 | `nginx-static-base` | 官方 nginx + 通用 nginx.conf 骨架 + conf 模板 + config.js entrypoint + 健康检查端点 | 一次构建，所有前端应用共用，推 nexus3 docker-hosted |
| 应用层 | `<app-name>:<revision>` | `FROM nginx-static-base` + `COPY dist` | 每次发布由 node-static-build-image 构建 |

选官方 `nginx` 镜像做底（非 `nginx-unprivileged`）：自带 envsubst 模板机制，配置路径常规，学习项目阶段最省事；非 root 化列为优化方向。

### 6.2 nginx.conf 必须注意的坑

| 项 | 配置 | 原因 |
| --- | --- | --- |
| **SPA history 路由** | `location / { try_files $uri $uri/ /index.html; }` | vue-router / react-router 的 history 模式下，没有这条刷新二级路由直接 404 |
| **缓存分级** | 带 hash 的静态资源：`location /assets/ { add_header Cache-Control "public, max-age=31536000, immutable"; }` | 文件名带内容 hash，内容变了文件名就变，可永久缓存；路径前缀按 Vite 默认布局（`/assets/`），CRA 等产物在 `/static/` 的项目需在基础镜像补对应 location |
| **index.html 禁缓存** | `location = /index.html { add_header Cache-Control "no-cache"; }` | 入口 html 必须每次校验，否则发版后用户拿不到新页面（它是所有 hash 资源的引用源） |
| **config.js 禁缓存** | `location = /config.js { add_header Cache-Control "no-store"; }` | 运行时配置改了必须立刻生效 |
| **gzip** | `gzip on; gzip_types text/css application/javascript application/json image/svg+xml;` | 静态文本资源压缩，省带宽 |
| **安全响应头** | `X-Content-Type-Options: nosniff`、`X-Frame-Options: DENY` 等 | 基础防护 |
| **健康检查** | `location = /healthz { return 200 "ok"; }` | 供 k8s readinessProbe 使用 |
| **反代模板** | `location /api/ { proxy_pass ${BACKEND_UPSTREAM}; }`（独立模板，条件渲染到 server 块 include 的 `pipeline-extra/` 目录） | 模式二的环境差异注入点；`BACKEND_UPSTREAM` 未注入时不渲染该文件（include 用 glob，空目录不报错），兼容模式一 |

### 6.3 环境变量渲染的边界

官方镜像的 envsubst 默认会替换模板中**所有** `$VAR`，nginx 自身变量（`$host`、`$uri` 等）会被误伤。应对：entrypoint 中用**显式变量列表**渲染：

```sh
envsubst '${SERVER_NAME}' \
  < /etc/nginx/pipeline-templates/default.conf.template \
  > /etc/nginx/conf.d/default.conf
```

只替换白名单变量，nginx 内置变量原样保留。

---

## 七、依赖下载加速设计（Nexus3）

### 7.1 Nexus3 仓库规划

| 仓库 | 类型 | 用途 |
| --- | --- | --- |
| `npm-proxy` | npm (proxy) → https://registry.npmjs.org | 代理官方源，Nexus 缓存后二次拉取即内网速度 |
| `npm-hosted` | npm (hosted) | 私有包存放（v1 可暂不使用，先建好） |
| `npm-group` | npm (group) = hosted + proxy | **统一出口，.npmrc 的 registry 指向它** |
| `raw-proxy-nodejs` | raw (proxy) → https://nodejs.org | node-gyp 编译下载 node 头文件加速 |
| `raw-hosted` | raw (hosted) | 产物 zip 留档（push-raw-nexus3 的目标） |
| `docker-hosted` | docker (hosted) | 镜像仓库（push-image-nexus3 的目标，已有） |

**仓库创建要点**（Nexus 控制台 → Repository → Create repository，前三者需新建）：

| 仓库 | Recipe | 关键属性 | 注意点 |
| --- | --- | --- | --- |
| `npm-proxy` | `npm (proxy)` | Remote storage: `https://registry.npmjs.org` | ① **Negative cache TTL**（默认 1440 分钟）：官方源刚发的新包，Nexus 可能还缓存着「不存在」，学习环境建议调到 1~5 分钟；② **Metadata max age**（默认 1440 分钟）：元数据刷新间隔，想尽快看到新版本可调低；③ 其余默认即可 |
| `npm-hosted` | `npm (hosted)` | Deployment policy | 学习期选 `Allow redeploy`（同版本可覆盖重传，调试方便）；生产纪律选 `Disable redeploy` |
| `npm-group` | `npm (group)` | Members 成员与顺序 | **成员顺序即查找优先级**：`npm-hosted` 在前、`npm-proxy` 在后——保证同名包优先命中本地私有仓库，避免 dependency confusion（公网恶意同名包被代理进来） |
| `raw-proxy-nodejs` | `raw (proxy)` | Remote storage: `https://nodejs.org` | 默认即可；Negative cache TTL 同样建议调低 |

补充说明：

- **匿名访问**：.npmrc 不配凭据的前提是 Nexus 开启匿名读（Administration → Security → Anonymous Access 勾选）；不允许匿名的环境则需在 .npmrc 配置 `_auth`（`user:password` 的 base64）；
- **npm Bearer Token Realm**：仅在需要 `npm publish` 到 `npm-hosted` 时才需在 Realms 里启用，v1 只读用不到；
- `docker-hosted`（8082 连接器）与 `raw-hosted` 已存在，无需新建。

### 7.2 .npmrc 设计（ConfigMap 下发）

`.npmrc` 是 npm 生态的通用配置文件（npm / yarn classic / pnpm 都读它），以 ConfigMap 挂载进 node-build 容器，脚本 `cp` 到 `$HOME/.npmrc`：

```ini
registry=http://192.168.10.134:8081/repository/npm-group/
disturl=http://192.168.10.134:8081/repository/raw-proxy-nodejs/
nodejs_org_mirror=http://192.168.10.134:8081/repository/raw-proxy-nodejs/
# 私有包需要认证时（v1 一般用不到，内网匿名可读）：
# //192.168.10.134:8081/repository/npm-group/:_auth=<base64>
```

> **前置准备**：`npm-proxy`、`npm-group`、`raw-proxy-nodejs` 三个仓库的创建步骤与属性要点见 [7.1](#71-nexus3-仓库规划) 的「仓库创建要点」表。

**解决的问题**：

1. **下载慢/超时**：依赖包全部经 Nexus 内网代理拉取，Nexus 缓存官方源内容，第二次拉取就是内网速度；
2. **统一出口**：私有包发布、安全审计、license 管控将来都经 Nexus 一个出口；
3. **node-gyp 头文件加速**：原生模块编译时 node-gyp 要从 nodejs.org 下载 node 头文件（超时重灾区），`disturl` 将其重定向到内网 raw 代理。注意覆盖边界：`disturl` 只管 node-gyp；esbuild 的平台二进制走 optionalDependencies（经 registry，已被 npm-group 覆盖），sharp / node-sass 等 prebuild-install 系各有专用镜像配置（`sharp_binary_host` / `sass_binary_site` 等），不在本配置覆盖范围内。

**为什么用 ConfigMap 而不是 Secret**：这里只有下载源配置、没有凭据（内网 Nexus 匿名可读）；改配置不用动模板。

### 7.3 v1 只做这一层，本地缓存留作后续优化

v1 的依赖加速**只有 Nexus 代理一层**：每次构建全量 install（走内网 Nexus），首次慢、之后 Nexus 有缓存即快。这样省掉了所有本地缓存的比较/失效逻辑，实现最简单、行为最可预期。后续若构建耗时成为瓶颈，再考虑把包管理器的本地缓存（npm 的 `~/.npm`、yarn 的 cache、pnpm 的 store）挂到 PVC 上做跨构建复用。

---

## 八、错误码约定

与 git-sync / go-build 等现有模板保持一致的语义化错误码：

| 退出码 | 类别 | 例子 |
| --- | --- | --- |
| `100` | 用户参数/配置错误 | 不支持的包管理器、入参非法、上游产物路径不存在 |
| `110` | 构建失败（用户代码/仓库问题） | 缺 package.json / lock 文件、install 失败、build 失败、dist / index.html 缺失 |
| `170` | 外部依赖问题 | git 拉取失败、Nexus 不可达、buildkitd 不可达、镜像推送失败 |

语义化错误码便于平台分类统计与告警归因：**100/110 找应用开发者，170 找平台**。

---

## 九、优化与扩展方向

按建议的演进优先级排序：

| 方向 | 内容 | 触发时机 |
| --- | --- | --- |
| **1. 本地缓存** | 依赖本地缓存挂 PVC 跨构建复用（见 [7.3](#73-v1-只做这一层本地缓存留作后续优化)） | 构建耗时成为瓶颈时 |
| **2. 质量节点** | lint / 单元测试 / 产物体积检查，做成可开关的 DAG 节点插入 node-build 之前 | 团队协作规范化时 |
| **3. CDN 分发** | 见下方专项 | 访问量上来、静态资源加载成为瓶颈时 |
| **4. build-once 推广** | 应用从「按环境构建」迁移到「一次构建多处部署」（模式一 → 模式二） | 环境数量增多、构建耗时长时 |
| **5. 镜像加固** | 基础镜像换 `nginxinc/nginx-unprivileged` 非 root 运行；read-only rootfs | 安全合规要求时 |
| **6. 部署模板 env 注入** | k8s-deploy-via-api 扩展 `deploy-env-vars` 参数（把环境变量写进 Deployment 的容器 env）——**模式二落地的前提** | 有应用采用模式二时 |
| **7. GitOps 部署** | k8s-deploy-via-api 演进为 ArgoCD / Helm 驱动的声明式部署 | 部署管理复杂化时 |
| **8. node 服务端应用** | 新增 `node-server-build-image`（FROM node 运行时基础镜像 + CMD node），node-build 零改动复用 | 有 Nest/Express 类应用接入时 |

### CDN 分发专项（参考方案，本次不实现）

标准做法：**index.html 走 nginx（no-cache），带 hash 的静态资源走 CDN（长缓存）**。对应到流水线是在 node-build 与 node-static-build-image 之间插入 `cdn-upload` 任务：

- **版本化对象路径**：`<app-name>/<env>/<revision>/`，每次发布是新对象，天然支持多版本共存与快速回滚；
- **前端配合**：构建时 `publicPath`（webpack）/ `base`（vite）指向 CDN 域名 + 版本路径，index.html 中的资源引用即带版本，无缓存一致性问题；
- **上传排除**：`.map` 文件（源码保护）、package.json / lock 文件（依赖清单不外发）；
- **任务模板按「对象存储上传」抽象接口设计**（入参：本地目录、远端路径、cache-control、include/exclude 规则），具体厂商作为参数路由，接入时只改实现不改编排。

三家云的对应能力（基本等价，任选其一）：

| 云厂商 | 对象存储 | CDN 产品 | CLI 工具 |
| --- | --- | --- | --- |
| 腾讯云 | COS | CDN / EdgeOne | coscli / coscmd |
| 阿里云 | OSS | CDN / DCDN | ossutil |
| 华为云 | OBS | CDN | obsutil / KooCLI |

---

## 十、清单落位规划

| 文件 | 类型 | 说明 |
| --- | --- | --- |
| [pipelinetemplate/node-static-build-deploy-pipeline.yaml](../../pipelinetemplate/node-static-build-deploy-pipeline.yaml) | 流水线模板 | 纯编排：DAG + 参数衔接 + 卷声明 |
| [basetasktemplate/build/node-build.yaml](../../basetasktemplate/build/node-build.yaml) | 任务模板（新增） | 装依赖 + 构建 + 校验 + 归集，npm/yarn/pnpm 策略分发 |
| [basetasktemplate/build/node-static-build-image.yaml](../../basetasktemplate/build/node-static-build-image.yaml) | 任务模板（新增） | buildctl → buildkitd，FROM nginx-static-base + COPY dist，导出 tar |
| [basetasktemplate/build/artifact-archive.yaml](../../basetasktemplate/build/artifact-archive.yaml) | 任务模板（新增） | 产物目录 zip 压缩 |
| [dockerfile/nginx-static-base/](../../dockerfile/nginx-static-base) | 基础镜像（新增） | Dockerfile + nginx.conf + pipeline-templates/（server 块模板 / 反代模板 / config.js 默认模板）+ entrypoint |
| [dockerfile/node-ci/](../../dockerfile/node-ci) | 构建基础镜像（新增） | node-build 的构建容器：官方完整版 node + CI 工具层 + pnpm 回退版本；一目录一版本，换 tag 多版本 |
| [config/npmrc-configmap.yaml](../../config/npmrc-configmap.yaml) | ConfigMap（新增） | .npmrc 指向 Nexus npm-group |
| 复用 | — | git-sync / buildkitd / push-image-nexus3 / push-raw-nexus3 / k8s-deploy-via-api |

**命名约定说明**：构建节点命名为通用的 `node-build`（装依赖+构建+归集的逻辑对静态/服务端应用一致），应用类型差异体现在镜像节点：`node-static-build-image`（nginx 打包，本次）/ 将来的 `node-server-build-image`（node 运行时打包）。流水线模板以 static 命名（`node-static-build-deploy-pipeline`），因为编排层选定的是 static 镜像节点。

---

## 十一、完整文件清单内容

> 以下为全部新增文件的完整内容（已落盘生成真实文件，本节内容与落盘文件保持一致；后续修改以落盘文件为准并同步本节）。复用文件（git-sync / push-image-nexus3 / push-raw-nexus3 / k8s-deploy-via-api / buildkitd）不在此列。

### 11.1 config/npmrc-configmap.yaml

```yaml
apiVersion: v1
kind: ConfigMap
metadata:
  name: npmrc
  namespace: argo
  labels:
    app.kubernetes.io/name: npmrc
    app.kubernetes.io/version: "0.0.1"
    app.kubernetes.io/part-of: pipeline
data:
  # npm 生态通用配置（npm / yarn classic / pnpm 均读取）。
  # 只有下载源配置、没有凭据（内网 Nexus 匿名可读），故用 ConfigMap 而非 Secret。
  # 前置：Nexus3 需已创建 npm-proxy / npm-group / raw-proxy-nodejs（要点见 7.1）。
  .npmrc: |
    registry=http://192.168.10.134:8081/repository/npm-group/
    disturl=http://192.168.10.134:8081/repository/raw-proxy-nodejs/
    nodejs_org_mirror=http://192.168.10.134:8081/repository/raw-proxy-nodejs/
```

### 11.2 basetasktemplate/build/node-build.yaml

```yaml
apiVersion: argoproj.io/v1alpha1
kind: WorkflowTemplate
metadata:
  name: node-build
  namespace: argo
  labels:
    app.kubernetes.io/name: node-build
    app.kubernetes.io/version: "0.0.1"
    app.kubernetes.io/part-of: pipeline
    kubernetes.io/os: linux
  annotations:
    app.kubernetes.io/description: "Node 前端静态应用构建任务：装依赖（npm/yarn/pnpm 策略分发，源走 Nexus npm-group；yarn.lock 指向公网 npm registry 的 resolved 自动改道到 Nexus，其余 URL 原样保留）→ 执行构建脚本 → 校验 dist/index.html → 产物归集到共享 PVC（dist 子目录 + 依赖清单），输出 build-artifact-path 供下游打镜像/留档。lock 文件以声明的包管理器为准（缺失即失败，多余仅告警）。"
spec:
  workflowMetadata:
    labels:
      app.kubernetes.io/name: node-build
      app.kubernetes.io/part-of: pipeline
  serviceAccountName: argo
  entrypoint: entrypoint
  # 说明：父 Workflow 通过 templateRef 调用本模板时，Argo 不会带入这里的 volumes，
  #       父流水线需在自身 spec.volumes 中声明同名卷（shared-data / npmrc）。
  #       这里保留声明是为了：1) 文档化依赖；2) 支持独立测试。
  volumes:
    - name: shared-data
      persistentVolumeClaim:
        claimName: nfs-pvc
    - name: npmrc
      configMap:
        name: npmrc
        items:
          - key: .npmrc
            path: .npmrc
  templates:
    - name: entrypoint
      activeDeadlineSeconds: 1800
      nodeSelector:
        kubernetes.io/os: linux
      inputs:
        parameters:
          - name: pipeline-run-name
            default: "node-build-demo"
            description: "本次运行名称，用作产物输出目录的隔离前缀（避免并发构建互相覆盖）"
          - name: build-workspace-path
            default: "/shared-data/workspace/node-static-demo"
            description: "git-sync 输出的源码工作区绝对路径（在共享 PVC 上）"
          - name: build-context-path
            default: "."
            description: "构建子目录（相对工作区根，支持 monorepo 单包构建），默认仓库根"
          - name: build-artifact-name
            default: "node-static-demo"
            description: "产物归档名（产物目录名），通常取 git-sync 的同名出参（= revision）"
          - name: node-package-manager
            default: "npm"
            description: "包管理器：npm / yarn / pnpm。保留 node 前缀，与其他技术栈任务的同类参数区分"
          - name: node-build-arguments
            default: "build"
            description: "构建脚本名（package.json scripts 的 key）；按环境构建的项目传 build:test / build:prod 等"
          - name: node-build-dist-path
            default: "./dist"
            description: "构建产物目录（相对构建目录）；Vite/webpack 默认为 ./dist，CRA 默认为 ./build"
          - name: node-build-image
            default: "192.168.10.134:8082/node-ci:22.21.1"
            description: "Node CI 构建镜像（dockerfile/node-ci 构建：官方完整版 node 自带 npm/yarn 1.22/corepack/git+编译链，外加 CI 工具层与 pnpm 回退版本）。多版本线靠换 tag 选择（镜像构建见 docs/构建/自定义镜像构建与推送指南.md）"
      outputs:
        parameters:
          - name: build-artifact-path
            valueFrom:
              path: /tmp/build-artifact-path
      script:
        resources:
          requests:
            cpu: "0.5"
            memory: "2Gi"
          limits:
            cpu: "2"
            memory: "6Gi"
        volumeMounts:
          - mountPath: /shared-data/
            name: shared-data
          - mountPath: /npmrc
            name: npmrc
            readOnly: true
        envFrom:
          # 统一日志函数库（LOG_SH：颜色 + 时间戳），eval 后可用 info/warn/error
          - configMapRef:
              name: log-config
        env:
          - name: TZ
            value: CST-8
        image: "{{inputs.parameters.node-build-image}}"
        imagePullPolicy: IfNotPresent
        command: [ sh ]
        source: |
          set -eu
          eval "$LOG_SH"

          # ---------- 错误码（语义与 git-sync / go-build 等模板一致）----------
          readonly EXIT_USER_ERROR=100       # 用户参数/配置错误（不支持的包管理器等）
          readonly EXIT_BUILD_ERROR=110      # 构建失败（缺 lock、install/build 失败、产物校验不过）
          readonly EXIT_EXTERNAL_ERROR=170   # 外部依赖错误（Nexus 不可达等）

          # ---------- 入参 -> shell 变量 ----------
          run_name="{{inputs.parameters.pipeline-run-name}}"
          workspace="{{inputs.parameters.build-workspace-path}}"
          context_path="{{inputs.parameters.build-context-path}}"
          artifact_name="{{inputs.parameters.build-artifact-name}}"
          pm="{{inputs.parameters.node-package-manager}}"
          build_script="{{inputs.parameters.node-build-arguments}}"
          dist_rel="{{inputs.parameters.node-build-dist-path}}"

          # 产物归档根目录：平台内部约定（PVC 挂载点下），收敛为常量、不作为入参
          readonly TARGET_ROOT="/shared-data/target"

          # Node 构建（vue-tsc/webpack 等）吃内存，默认堆上限 4G；堆上限需低于容器 memory limit（6Gi），
          # 为 esbuild/vue-tsc 的 native 内存留出余量，避免 OOMKilled。可用环境变量覆盖
          export NODE_OPTIONS="${NODE_OPTIONS:---max-old-space-size=4096}"

          # ---------- 1. 包管理器策略表：lock 文件与安装命令的唯一分发点 ----------
          # 三个命令均为各自生态的可复现安装模式：严格按 lock 安装、不解析新版本、不更新 lock。
          case "$pm" in
            npm)  LOCK_FILE="package-lock.json"; INSTALL_CMD="npm ci" ;;
            yarn) LOCK_FILE="yarn.lock";         INSTALL_CMD="yarn install --frozen-lockfile" ;;
            pnpm) LOCK_FILE="pnpm-lock.yaml";    INSTALL_CMD="pnpm install --frozen-lockfile" ;;
            *) error "不支持的包管理器: $pm（仅支持 npm / yarn / pnpm）"; exit "$EXIT_USER_ERROR" ;;
          esac
          info "包管理器: $pm（lock: $LOCK_FILE，安装命令: $INSTALL_CMD）"

          # ---------- 2. .npmrc 生效：registry 指向 Nexus npm-group 内网代理 ----------
          cp /npmrc/.npmrc "$HOME/.npmrc"
          info ".npmrc 已生效：$(grep '^registry=' "$HOME/.npmrc")"

          # ---------- 3. corepack：按 package.json 的 packageManager 字段激活对应版本 ----------
          # 避免「CI 镜像里的 yarn/pnpm 版本与开发者本地不一致」；corepack 下载包管理器也走
          # npm registry，显式指向内网代理避免直连外网。
          export COREPACK_NPM_REGISTRY="$(sed -n 's/^registry=//p' "$HOME/.npmrc" | head -1)"
          # corepack 为首选（按 packageManager 字段激活项目声明的版本）；失效时回退镜像
          # 自带版本——node-ci 镜像对三种包管理器均有内置（npm/yarn 随 node 镜像，pnpm 为全局安装）
          corepack enable 2>/dev/null || warn "corepack enable 失败（镜像未内置），回退到镜像自带的 $pm"

          # ---------- 3.1 yarn classic 不读 .npmrc：补齐它自己的 registry 配置 ----------
          # npm / pnpm 从 .npmrc 读 registry，yarn classic（v1）只认 .yarnrc / YARN_REGISTRY。
          # 注意：这里只管「解析阶段」（yarn add / 无 lock 时解析版本）；按 lock 安装时
          # yarn 对 resolved 里的完整 URL 原样请求、不会改写到此 registry，那一步见 4.1。
          export YARN_REGISTRY="$COREPACK_NPM_REGISTRY"
          export npm_config_registry="$COREPACK_NPM_REGISTRY"
          info "registry: $COREPACK_NPM_REGISTRY（.npmrc + $YARN_REGISTRY）"

          # ---------- 4. 进入构建目录，校验 package.json 与 lock 文件 ----------
          build_dir="${workspace}/${context_path#./}"
          cd "$build_dir"
          if [ ! -f package.json ]; then
            error "缺少 package.json: $build_dir（build-context-path 是否指对？）"
            exit "$EXIT_BUILD_ERROR"
          fi
          # lock 文件以声明的包管理器为准（严格映射），不做优先级猜测：
          # 报错更精准，缓存/复现语义不失真。
          if [ ! -f "$LOCK_FILE" ]; then
            error "声明使用 $pm，但缺少 $LOCK_FILE（请在本地执行 $pm install 生成后提交）"
            exit "$EXIT_BUILD_ERROR"
          fi
          # 反向校验：存在"别人"的 lock 文件 → 警告（不强制失败，兼容历史仓库）
          for f in package-lock.json yarn.lock pnpm-lock.yaml; do
            if [ "$f" != "$LOCK_FILE" ] && [ -f "$f" ]; then
              warn "检测到多余的 lock 文件 $f，与声明的包管理器 $pm 不符，建议删除"
            fi
          done

          # ---------- 4.1 yarn.lock 公网 registry 改道：把公网 npm registry 前缀替换为 YARN_REGISTRY ----------
          # yarn classic 把生成 lock 时的 registry 原样写进 resolved，且 --frozen-lockfile 安装阶段对该
          # URL 原样请求、不受 YARN_REGISTRY 影响 → 内网 CI 直连公网 → ENOTFOUND。
          # 只精确替换公网 npm registry（registry.yarnpkg.com / registry.npmjs.org）的整段前缀，
          # 其余 URL（内网 Nexus、GitHub tarball、私有 registry、已是相对路径）一律原样保留——
          # 不能砍 host 留路径：Nexus 的 /repository/npm-group/ 会被当成包路径导致 404。
          # #sha1 校验保留，安全性不打折。npm / pnpm 的 lock 本身存相对路径，无需处理。
          if [ "$pm" = "yarn" ]; then
            registry="${COREPACK_NPM_REGISTRY%/}/"
            hits="$(grep -c -E '^  resolved "https://registry\.(yarnpkg\.com|npmjs\.org)/' "$LOCK_FILE" || true)"
            if [ "${hits:-0}" -gt 0 ]; then
              warn "yarn.lock 有 $hits 处 resolved 指向公网 npm registry，改道到 $registry 后安装"
              sed -i.bak -E \
                -e "s|^(  resolved \")https://registry\.yarnpkg\.com/|\1${registry}|" \
                -e "s|^(  resolved \")https://registry\.npmjs\.org/|\1${registry}|" \
                "$LOCK_FILE" && rm -f "$LOCK_FILE.bak"
            fi
            # 其他公网 registry（如 npmmirror）或其他绝对 URL 不改写：内网可能不可达，但无法安全地
            # 判断其路径结构与 Nexus 是否一致，交由用户决定；只告警提示。
            others="$(grep -E '^  resolved "https?://' "$LOCK_FILE" \
              | sed -E 's#^  resolved "(https?://[^/]+)/.*#\1#' | sort -u | tr '\n' ' ')"
            if [ -n "$others" ]; then
              warn "yarn.lock 仍含其他绝对 URL（$others），未改写；若内网不可达将安装失败"
            fi
          fi

          # ---------- 5. 安装依赖（v1 全量走 Nexus 内网代理）----------
          # 没有本地包缓存，--prefer-offline 无缓存可命中、无意义，不带；
          # 瞬时网络抖动由 Argo 层面的 retryStrategy 兜底，不塞进脚本逻辑。
          info "安装依赖: $INSTALL_CMD"
          if ! $INSTALL_CMD; then
            error "依赖安装失败（$INSTALL_CMD）"
            # 精准定位：按 lock 安装时 yarn 对 resolved 原样请求，残留的绝对 URL host 即是嫌疑对象
            left="$(grep -E '^  resolved "https?://' "$LOCK_FILE" \
              | sed -E 's#^  resolved "(https?://[^/]+)/.*#\1#' | sort -u | tr '\n' ' ')"
            if [ "$pm" = "yarn" ] && [ -n "$left" ]; then
              error "yarn.lock 仍含绝对 URL: ${left}（内网可能不可达；公网 npm registry 已自动改道，其他需在源头处理）"
            else
              error "若大量包 404/超时，检查 Nexus npm-group 是否可用: $COREPACK_NPM_REGISTRY"
            fi
            exit "$EXIT_BUILD_ERROR"
          fi

          # ---------- 6. 执行构建脚本 ----------
          info "执行构建: $pm run $build_script"
          if ! "$pm" run "$build_script"; then
            error "构建失败（$pm run $build_script）"
            exit "$EXIT_BUILD_ERROR"
          fi

          # ---------- 7. 产物校验与归集 ----------
          dist_dir="${build_dir}/${dist_rel#./}"
          if [ ! -d "$dist_dir" ]; then
            error "构建产物目录不存在: $dist_dir（node-build-dist-path 是否指对？）"
            exit "$EXIT_BUILD_ERROR"
          fi
          # 本模板服务前端静态应用：没有 index.html 一定是构建出了问题，固定校验、不设开关
          if [ ! -f "$dist_dir/index.html" ]; then
            error "产物缺少 index.html: $dist_dir"
            exit "$EXIT_BUILD_ERROR"
          fi

          # 归集结构：dist 收进子目录（镜像只 COPY dist/，依赖清单不进镜像、不经 nginx 暴露），
          # package.json + lock 放产物根（留档追溯用）。
          dest="${TARGET_ROOT}/${run_name}/${artifact_name}"
          rm -rf "$dest"
          mkdir -p "$dest"
          cp -a "$dist_dir" "$dest/dist"
          cp package.json "$LOCK_FILE" "$dest/"
          info "产物已归集: $dest"

          echo -n "$dest" > /tmp/build-artifact-path
```

### 11.3 basetasktemplate/build/node-static-build-image.yaml

```yaml
apiVersion: argoproj.io/v1alpha1
kind: WorkflowTemplate
metadata:
  name: node-static-build-image
  namespace: argo
  labels:
    app.kubernetes.io/name: node-static-build-image
    app.kubernetes.io/version: "0.0.1"
    app.kubernetes.io/part-of: pipeline
    kubernetes.io/os: linux
  annotations:
    app.kubernetes.io/description: "在上游 node-build 产出的 dist 基础上，用 buildctl（直连集群内 buildkitd）包装成 nginx 静态资源镜像，导出为 docker tar 落到共享 PVC，并把 tar 路径暴露给下游（push-image-nexus3）。只 COPY 产物根的 dist/ 子目录（依赖清单不进镜像）。本节点只做打包装镜像，不重新构建前端。"
spec:
  workflowMetadata:
    labels:
      app.kubernetes.io/name: node-static-build-image
      app.kubernetes.io/part-of: pipeline
  serviceAccountName: argo
  entrypoint: entrypoint
  # 说明：父 Workflow 需在自身 spec.volumes 中声明同名卷（shared-data / docker-config）。
  volumes:
    - name: shared-data
      persistentVolumeClaim:
        claimName: nfs-pvc
    # buildctl 拉私有基础镜像（nginx-static-base）的凭据：buildkitd 拉构建期镜像的凭据不由
    # Pod imagePullSecrets 提供，而是由 buildctl 客户端读 $DOCKER_CONFIG/config.json 经
    # build session 转发；dockerconfigjson 类型 Secret 内容恰为该格式。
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
            default: "node-build-demo"
            description: "本次运行名称，用作镜像 tar 输出目录的隔离前缀"
          - name: build-artifact-path
            default: "/shared-data/target/node-build-demo/node-static-demo"
            description: "上游 node-build 输出的产物根目录（在共享 PVC 上），其下须有 dist/ 子目录"
          - name: build-image-name
            default: "node-static-demo/dev"
            description: "目标镜像 repo 名（不含 registry/端口），约定 app-name/env"
          - name: build-image-tag
            default: "0.0.1"
            description: "目标镜像 tag，约定取 git-sync 的 revision（build-artifact-name 出参）"
          - name: build-image-target-path
            default: "/shared-data/image"
            description: "镜像 tar 输出根目录（共享 PVC 上，每次 run 在其下建子目录隔离）"
          - name: build-static-base-image-name
            default: "192.168.10.134:8082/nginx-static-base:1.27-alpine-r2"
            description: "nginx 静态资源基础镜像（dockerfile/nginx-static-base 构建，已预置 nginx.conf 骨架 + 模板渲染 entrypoint + /healthz）"
          - name: buildkit-addr
            default: "tcp://buildkitd:1234"
            description: "buildkitd 远程监听地址（集群内需部署 buildkitd 的 Deployment+Service）"
          - name: buildkit-image
            default: "moby/buildkit:v0.31.1"
            description: "buildctl 客户端镜像，需与 buildkitd 版本匹配；国内建议预加载后改 imagePullPolicy: Never"
      outputs:
        parameters:
          - name: build-image-tar-path
            valueFrom:
              path: /tmp/build-image-tar-path
      script:
        resources:
          requests:
            cpu: "0.5"
            memory: "512Mi"
          limits:
            cpu: "1"
            memory: "1Gi"
        volumeMounts:
          - mountPath: /shared-data/
            name: shared-data
          - mountPath: /docker-config
            name: docker-config
            readOnly: true
        envFrom:
          - configMapRef:
              name: log-config
        env:
          - name: TZ
            value: CST-8
          - name: DOCKER_CONFIG
            value: /docker-config
        image: "{{inputs.parameters.buildkit-image}}"
        imagePullPolicy: IfNotPresent
        command: [ sh ]
        source: |
          set -eu
          eval "$LOG_SH"

          readonly EXIT_USER_ERROR=100
          readonly EXIT_BUILD_ERROR=110
          readonly EXIT_EXTERNAL_ERROR=170

          artifact_path="{{inputs.parameters.build-artifact-path}}"
          image_name="{{inputs.parameters.build-image-name}}"
          image_tag="{{inputs.parameters.build-image-tag}}"
          image_target_path="{{inputs.parameters.build-image-target-path}}"
          base_image="{{inputs.parameters.build-static-base-image-name}}"
          buildkit_addr="{{inputs.parameters.buildkit-addr}}"
          run_name="{{inputs.parameters.pipeline-run-name}}"

          buildctl -v

          # ---------- 1. 校验上游产物 ----------
          if [ ! -d "${artifact_path}/dist" ]; then
            error "上游产物缺少 dist/ 子目录: $artifact_path（请确认 node-build 是否成功）"
            exit "$EXIT_USER_ERROR"
          fi
          info "上游产物: ${artifact_path}/dist"

          # ---------- 2. 准备构建上下文（最小化：只有 dist/ + Dockerfile）----------
          ctx_dir="${image_target_path}/${run_name}/ctx"
          rm -rf "$ctx_dir"
          mkdir -p "$ctx_dir"
          cp -a "${artifact_path}/dist" "${ctx_dir}/dist"

          # ---------- 3. 生成 Dockerfile（极薄：FROM 基础镜像 + COPY dist）----------
          cat > "${ctx_dir}/Dockerfile" <<EOF
          # 由 node-static-build-image 自动生成：把已构建的 dist 包装成 nginx 静态镜像
          # （nginx 配置/入口脚本/健康检查均已内建进基础镜像 nginx-static-base）。
          FROM ${base_image}
          COPY dist/ /usr/share/nginx/html/
          EOF
          info "生成的 Dockerfile："
          sed 's/^/    /' "${ctx_dir}/Dockerfile"

          # ---------- 4. 计算 tar 输出路径（镜像名含 / 时文件名替换为 -）----------
          tar_dir="${image_target_path}/${run_name}"
          mkdir -p "$tar_dir"
          image_ref="${image_name}:${image_tag}"
          image_file_name="${image_name//\//-}"
          tar_path="${tar_dir}/${image_file_name}-${image_tag}.tar"

          # ---------- 5. buildctl 构建并导出 docker tar ----------
          info "开始构建镜像 ${image_ref} -> ${tar_path} ..."
          if ! buildctl --addr "${buildkit_addr}" build \
              --frontend dockerfile.v0 \
              --local context="${ctx_dir}" \
              --local dockerfile="${ctx_dir}" \
              --progress=plain \
              --output type=docker,name="${image_ref}",dest="${tar_path}"; then
            error "镜像构建失败，常见原因：1) buildkitd 不可达（${buildkit_addr}）；2) 基础镜像 ${base_image} 拉取失败"
            exit "$EXIT_EXTERNAL_ERROR"
          fi

          info "镜像 tar 已导出: ${tar_path}"
          echo -n "$tar_path" > /tmp/build-image-tar-path
```

### 11.4 basetasktemplate/build/artifact-archive.yaml

```yaml
apiVersion: argoproj.io/v1alpha1
kind: WorkflowTemplate
metadata:
  name: artifact-archive
  namespace: argo
  labels:
    app.kubernetes.io/name: artifact-archive
    app.kubernetes.io/version: "0.0.1"
    app.kubernetes.io/part-of: pipeline
    kubernetes.io/os: linux
  annotations:
    app.kubernetes.io/description: "把上游产物目录压缩为 zip（与目录同级的兄弟文件），供 push-raw-nexus3 留档上传。产物根包含 dist/ + package.json + lock 文件，留档 zip 即完整构建证据链。"
spec:
  workflowMetadata:
    labels:
      app.kubernetes.io/name: artifact-archive
      app.kubernetes.io/part-of: pipeline
  serviceAccountName: argo
  entrypoint: entrypoint
  # 说明：父 Workflow 需在自身 spec.volumes 中声明同名卷（shared-data）。
  volumes:
    - name: shared-data
      persistentVolumeClaim:
        claimName: nfs-pvc
  templates:
    - name: entrypoint
      activeDeadlineSeconds: 900
      nodeSelector:
        kubernetes.io/os: linux
      inputs:
        parameters:
          - name: build-artifact-path
            default: "/shared-data/target/node-build-demo/node-static-demo"
            description: "待压缩的产物目录绝对路径（在共享 PVC 上）"
          - name: archive-image
            default: "yangtu/cix:0.1.2"
            description: "提供 zip 的镜像（cix 基于 alpine，已装 zip/jq/curl/coreutils 等）；换镜像需确认含 zip"
      outputs:
        parameters:
          - name: build-artifact-archive-path
            valueFrom:
              path: /tmp/build-artifact-archive-path
      script:
        resources:
          requests:
            cpu: "0.1"
            memory: "256Mi"
          limits:
            cpu: "0.5"
            memory: "512Mi"
        volumeMounts:
          - mountPath: /shared-data/
            name: shared-data
        envFrom:
          - configMapRef:
              name: log-config
        env:
          - name: TZ
            value: CST-8
        image: "{{inputs.parameters.archive-image}}"
        imagePullPolicy: IfNotPresent
        command: [ sh ]
        source: |
          set -eu
          eval "$LOG_SH"

          readonly EXIT_USER_ERROR=100
          readonly EXIT_BUILD_ERROR=110

          artifact_path="{{inputs.parameters.build-artifact-path}}"

          command -v zip >/dev/null 2>&1 || { error "镜像内缺少 zip 命令（archive-image 需包含 zip）"; exit "$EXIT_USER_ERROR"; }
          [ -d "$artifact_path" ] || { error "产物目录不存在: $artifact_path"; exit "$EXIT_USER_ERROR"; }

          zip_path="${artifact_path}.zip"
          rm -f "$zip_path"
          info "压缩产物: $artifact_path -> $zip_path"
          ( cd "$artifact_path" && zip -rq "$zip_path" . ) || { error "zip 压缩失败"; exit "$EXIT_BUILD_ERROR"; }

          info "压缩完成: $zip_path（$(du -h "$zip_path" | cut -f1)）"
          echo -n "$zip_path" > /tmp/build-artifact-archive-path
```

### 11.5 dockerfile/nginx-static-base/（nginx 静态资源基础镜像）

目录结构：

```
dockerfile/nginx-static-base/
├── Dockerfile
├── nginx.conf                    # 主配置（gzip / 安全响应头 / server_tokens off）
├── pipeline-templates/
│   ├── default.conf.template     # server 块模板（SPA 回退 / 缓存分级 / healthz / pipeline-extra 挂接点）
│   ├── api-proxy.conf.template   # /api 反代模板（仅注入 BACKEND_UPSTREAM 时渲染到 pipeline-extra）
│   └── config.template.js        # 运行时前端配置默认模板（模式二；应用自带 html/config.template.js 时优先）
└── 40-render-conf.sh             # 模板渲染 entrypoint（/docker-entrypoint.d/）
```

**Dockerfile**：

```dockerfile
# nginx 静态资源基础镜像：所有前端静态应用共用。
# 基于官方 nginx（自带 /docker-entrypoint.d 机制：启动时先执行目录内脚本再起 nginx）。
FROM nginx:1.27-alpine

COPY nginx.conf /etc/nginx/nginx.conf
# 模板放在自定义目录（而非官方默认的 /etc/nginx/templates）：
# 官方 20-envsubst-on-templates.sh 会全量替换变量，我们的 40-render-conf.sh 用白名单替换，
# 避免 nginx 内置变量（$host/$uri 等）与未设置的环境变量被误伤。
COPY pipeline-templates/ /etc/nginx/pipeline-templates/
# config.template.js 随模板目录一起进镜像、不直接放 html 目录：
# 应用 dist 自带静态 config.js（无自带模板）时，避免被默认模板渲染结果覆盖（见 40-render-conf.sh）。
COPY 40-render-conf.sh /docker-entrypoint.d/40-render-conf.sh
RUN chmod +x /docker-entrypoint.d/40-render-conf.sh

EXPOSE 80
```

**nginx.conf**：

```nginx
user  nginx;
worker_processes  auto;
error_log  /var/log/nginx/error.log notice;
pid        /var/run/nginx.pid;

events {
    worker_connections  1024;
}

http {
    include       /etc/nginx/mime.types;
    default_type  application/octet-stream;
    sendfile      on;
    keepalive_timeout  65;
    server_tokens  off;

    # 安全响应头（注意 nginx 继承规则：location 内一旦有自己的 add_header，
    # http 级的 add_header 对该 location 不再生效——带缓存头的 location 需自行补全）
    add_header X-Content-Type-Options nosniff always;
    add_header X-Frame-Options DENY always;

    # 静态文本资源压缩
    gzip  on;
    gzip_types  text/plain text/css application/json application/javascript image/svg+xml;
    gzip_min_length  1024;

    access_log  /var/log/nginx/access.log;

    include /etc/nginx/conf.d/*.conf;
}
```

**pipeline-templates/default.conf.template**：

```nginx
# 前端静态应用 server 块模板。仅 ${SERVER_NAME} 会被 entrypoint 白名单替换。
server {
    # 双栈监听显式写出：官方 10-listen-on-ipv6-by-default.sh 在本脚本之前运行、只改写官方自带的
    # default.conf，之后被本模板渲染结果覆盖，故不能依赖它自动补 IPv6。
    listen       80;
    listen       [::]:80;
    server_name  ${SERVER_NAME};
    root   /usr/share/nginx/html;
    index  index.html;

    # 带 hash 的静态资源：长缓存（文件名含内容 hash，内容变则文件名变）
    location /assets/ {
        add_header Cache-Control "public, max-age=31536000, immutable" always;
        add_header X-Content-Type-Options nosniff always;
        add_header X-Frame-Options DENY always;
        try_files $uri =404;
    }

    # 运行时前端配置：禁止缓存（环境变量改动须立即生效）
    location = /config.js {
        add_header Cache-Control "no-store" always;
        add_header X-Content-Type-Options nosniff always;
        add_header X-Frame-Options DENY always;
    }

    # 入口 html：每次回源校验（它是所有 hash 资源的引用源，缓存旧入口 = 发版不生效）
    location = /index.html {
        add_header Cache-Control "no-cache" always;
        add_header X-Content-Type-Options nosniff always;
        add_header X-Frame-Options DENY always;
    }

    # 健康检查（k8s readinessProbe）
    location = /healthz {
        access_log off;
        default_type text/plain;
        return 200 "ok";
    }

    # 可选扩展配置挂接点：api-proxy.conf 等由 entrypoint 条件渲染到该目录。
    # 必须经 server 块内 include 引入——裸 location 直接放 conf.d 是 http 上下文，nginx 启动即报错；
    # glob 匹配不到文件时 include 不报错，未注入 BACKEND_UPSTREAM 时该目录为空、配置保持最小。
    include /etc/nginx/pipeline-extra/*.conf;

    # SPA history 路由：vue-router / react-router 没有这条，刷新二级路由直接 404
    location / {
        try_files $uri $uri/ /index.html;
    }
}
```

**pipeline-templates/api-proxy.conf.template**：

```nginx
# /api 反向代理（模式二注入点）：仅当容器注入了 BACKEND_UPSTREAM 环境变量时由 entrypoint 渲染。
# BACKEND_UPSTREAM 值形如 http://backend-svc:9000/ （结尾 / 表示转发时去掉 /api 前缀，
# 与开发环境 Vite proxy 行为一致：/api/demo/list → http://backend-svc:9000/demo/list）。
location /api/ {
    proxy_pass ${BACKEND_UPSTREAM};
    proxy_set_header Host $host;
    proxy_set_header X-Real-IP $remote_addr;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto $scheme;

    # WebSocket 支持（日志流、终端等场景）
    proxy_http_version 1.1;
    proxy_set_header Upgrade $http_upgrade;
    proxy_set_header Connection "upgrade";
}
```

**pipeline-templates/config.template.js**：

```js
// 运行时前端配置默认模板（模式二）：容器启动时由 entrypoint 用环境变量渲染为 html/config.js。
// 应用可在 dist 根放置自己的 config.template.js 覆盖本默认模板；自定义模板若用到新变量，
// 需在容器环境变量 CONFIG_JS_VARS（空格分隔，默认 "API_BASE APP_ENV"）中声明。
// 前端在 index.html 的 <head> 里以 <script src="/config.js"> 先于业务 bundle 加载，
// 代码读 window.__APP_CONFIG__ 而不是 import.meta.env。
// 严禁放密钥——此文件对浏览器公开。
window.__APP_CONFIG__ = {
  API_BASE: "${API_BASE}",
  APP_ENV: "${APP_ENV}"
};
```

**40-render-conf.sh**：

```sh
#!/bin/sh
# 自定义模板渲染 entrypoint（官方镜像启动时自动执行 /docker-entrypoint.d/*.sh）。
# 与官方 20-envsubst-on-templates.sh 的区别：只用「白名单变量」做 envsubst，
# nginx 内置变量（$host/$uri 等）与未设置的变量原样保留、不被置空。
set -e

TEMPLATE_DIR=/etc/nginx/pipeline-templates
EXTRA_CONF_DIR=/etc/nginx/pipeline-extra
mkdir -p "$EXTRA_CONF_DIR"

# 默认值必须 export：envsubst 是子进程，只读环境变量，未 export 的 shell 变量它看不到，
# ${SERVER_NAME} 会被替换成空串 → server_name 指令参数缺失 → nginx 启动 [emerg] 失败。
export SERVER_NAME="${SERVER_NAME:-_}"

envsubst '${SERVER_NAME}' \
  < "${TEMPLATE_DIR}/default.conf.template" \
  > /etc/nginx/conf.d/default.conf
echo "[entrypoint] default.conf 已渲染（SERVER_NAME=${SERVER_NAME}）"

# 可选：/api 反代（模式二）。渲染到 server 块内 include 的 pipeline-extra 目录
# （裸 location 不能直接放 conf.d——conf.d 在 http 上下文，location 只允许在 server 内）。
# 未注入 BACKEND_UPSTREAM 则不生成，nginx 配置保持最小。
if [ -n "${BACKEND_UPSTREAM:-}" ]; then
  envsubst '${BACKEND_UPSTREAM}' \
    < "${TEMPLATE_DIR}/api-proxy.conf.template" \
    > "${EXTRA_CONF_DIR}/api-proxy.conf"
  echo "[entrypoint] api-proxy.conf 已渲染（BACKEND_UPSTREAM=${BACKEND_UPSTREAM}）"
fi

# 可选：运行时前端配置 config.js（模式二）。
# 模板选取：应用 dist 自带的 html/config.template.js 优先，否则用基础镜像默认模板；
# 应用自带静态 config.js（且无自带模板）时不生成、不覆盖。
# CONFIG_JS_VARS：空格分隔的 envsubst 白名单变量，默认 "API_BASE APP_ENV"；
# 应用自定义模板用到其他变量时，通过该环境变量扩展（未声明的变量原样保留）。
# 仅当白名单中至少一个变量被注入时才渲染：模式一（按环境构建、无运行时配置）的项目
# 不注入任何变量，此时不生成 config.js，避免凭空产生一份空配置。
config_vars="${CONFIG_JS_VARS:-API_BASE APP_ENV}"
config_tpl=""
if [ -f /usr/share/nginx/html/config.template.js ]; then
  config_tpl=/usr/share/nginx/html/config.template.js
elif [ ! -f /usr/share/nginx/html/config.js ]; then
  config_tpl="${TEMPLATE_DIR}/config.template.js"
fi
any_set=0
varlist=""
for v in $config_vars; do
  varlist="${varlist} \${${v}}"
  eval "val=\${$v:-}"
  [ -n "$val" ] && any_set=1
done
if [ -n "$config_tpl" ] && [ "$any_set" = 1 ]; then
  envsubst "$varlist" \
    < "$config_tpl" \
    > /usr/share/nginx/html/config.js
  echo "[entrypoint] config.js 已渲染（模板: ${config_tpl}，白名单: ${config_vars}）"
elif [ -n "$config_tpl" ]; then
  echo "[entrypoint] 未注入运行时配置变量（${config_vars}），跳过 config.js 渲染"
fi
```

### 11.6 pipelinetemplate/node-static-build-deploy-pipeline.yaml

```yaml
apiVersion: argoproj.io/v1alpha1
kind: WorkflowTemplate
metadata:
  name: node-static-build-deploy-pipeline
  namespace: argo
  labels:
    app.kubernetes.io/name: node-static-build-deploy-pipeline
    app.kubernetes.io/version: "0.0.1"
    app.kubernetes.io/part-of: pipeline
    kubernetes.io/os: linux
  annotations:
    app.kubernetes.io/description: "Node 前端静态应用 CICD 流水线（DAG）：git-sync 拉源码 → node-build 装依赖构建（npm/yarn/pnpm，源走 Nexus npm-group）→ 主链 node-static-build-image 打 nginx 镜像 → push-image-nexus3 推送 → k8s-deploy-via-api 部署；旁路 artifact-archive 打 zip → push-raw-nexus3 留档。单一制品版本（revision）贯穿全链。"
spec:
  workflowMetadata:
    labels:
      app.kubernetes.io/name: node-static-build-deploy-pipeline
      app.kubernetes.io/part-of: pipeline
  serviceAccountName: argo
  # 拉取私有镜像（构建镜像、基础镜像）的凭据，workflow 级声明兜底所有 templateRef 子任务 Pod
  imagePullSecrets:
    - name: nexus-registry-credentials
  entrypoint: main
  # 卷声明：templateRef 调用子任务时 Argo 不带入子模板 spec.volumes，
  #         父流水线必须在自身 spec.volumes 声明全部同名卷。
  volumes:
    # 共享存储 PVC（基于 NFS）：源码工作区、产物、镜像 tar 全走这里
    - name: shared-data
      persistentVolumeClaim:
        claimName: nfs-pvc
    # GitLab SSH 凭据（见 secrets/gitlab-ssh-secret.yaml）
    - name: gitlab-ssh
      secret:
        secretName: gitlab-ssh-secret
    # npm 下载源配置（见 config/npmrc-configmap.yaml，registry 指向 Nexus npm-group）
    - name: npmrc
      configMap:
        name: npmrc
        items:
          - key: .npmrc
            path: .npmrc
    # buildctl 拉私有基础镜像的凭据（见 basetasktemplate/build/node-static-build-image.yaml 注释）
    - name: docker-config
      secret:
        secretName: nexus-registry-credentials
        items:
          - key: .dockerconfigjson
            path: config.json
  arguments:
    parameters:
      # ======================== 源码（必填）================================
      - name: app-name
        value: "node-static-demo"
        description: "应用唯一标识（git-sync 缓存/锁命名前缀、镜像 repo 名前缀，须 DNS-1123）"
      - name: git-url
        value: "git@gitlab.com:SeaYang2/node-static-demo.git"
        description: "Git 仓库 SSH URL"
      - name: git-branch
        value: "main"
        description: "目标分支（自测三分支：demo-npm / demo-yarn / demo-pnpm）"
      - name: env
        value: "dev"
        description: "环境标识（dev/test/prod），参与镜像 repo 名（app-name/env）与留档路径"
      # ======================== 构建（可选）================================
      - name: build-context-path
        value: "."
        description: "构建子目录（相对仓库根，monorepo 单包构建用），默认仓库根"
      - name: node-package-manager
        value: "npm"
        description: "包管理器：npm / yarn / pnpm"
      - name: node-build-arguments
        value: "build"
        description: "构建脚本名；按环境构建的项目传 build:test / build:prod 等"
      - name: node-build-dist-path
        value: "./dist"
        description: "构建产物目录（相对构建目录）"
      - name: node-build-image
        value: "192.168.10.134:8082/node-ci:22.21.1"
        description: "Node CI 构建镜像（node-ci:<版本>，多版本线靠换 tag 选择）"
      - name: build-static-base-image-name
        value: "192.168.10.134:8082/nginx-static-base:1.27-alpine-r2"
        description: "nginx 静态资源基础镜像"
      # ======================== 部署 =====================================
      # 只声明与部署模板默认值不同的参数。namespace / replicas / health-path 等沿用模板
      # 默认值（argo / 2 / /healthz），与前端场景一致，不在此重复声明透传。
      # container/service port 必须显式传：模板默认 9000 面向 go 服务，与 nginx 监听的 80 不匹配，
      # 不传则 readinessProbe 永不通过、availableReplicas 恒为 0。
      - name: deploy-container-port
        value: "80"
        description: "容器端口（nginx 监听 80；readinessProbe/livenessProbe 也打此端口）"
      - name: deploy-service-port
        value: "80"
        description: "ClusterIP Service 端口"
  templates:
    - name: main
      nodeSelector:
        kubernetes.io/os: linux
      dag:
        tasks:
          # ============ 1. 拉源码 + 算 revision ============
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

          # ============ 2. 装依赖 + 构建 + 产物归集 ============
          - name: node-build
            depends: git-sync
            templateRef:
              name: node-build
              template: entrypoint
            arguments:
              parameters:
                - name: pipeline-run-name
                  value: "{{workflow.name}}"
                - name: build-workspace-path
                  value: "{{tasks.git-sync.outputs.parameters.build-workspace-path}}"
                - name: build-context-path
                  value: "{{workflow.parameters.build-context-path}}"
                # 产物名 = git-sync 的 revision（时间戳.分支.short），上游算出、下游直接用
                - name: build-artifact-name
                  value: "{{tasks.git-sync.outputs.parameters.build-artifact-name}}"
                - name: node-package-manager
                  value: "{{workflow.parameters.node-package-manager}}"
                - name: node-build-arguments
                  value: "{{workflow.parameters.node-build-arguments}}"
                - name: node-build-dist-path
                  value: "{{workflow.parameters.node-build-dist-path}}"
                - name: node-build-image
                  value: "{{workflow.parameters.node-build-image}}"

          # ============ 3. 打 nginx 静态镜像（主链）============
          - name: node-static-build-image
            depends: node-build
            templateRef:
              name: node-static-build-image
              template: entrypoint
            arguments:
              parameters:
                - name: pipeline-run-name
                  value: "{{workflow.name}}"
                - name: build-artifact-path
                  value: "{{tasks.node-build.outputs.parameters.build-artifact-path}}"
                - name: build-image-name
                  value: "{{workflow.parameters.app-name}}/{{workflow.parameters.env}}"
                # 镜像 tag 复用 revision：唯一、可追溯、各节点所见一致
                - name: build-image-tag
                  value: "{{tasks.git-sync.outputs.parameters.build-artifact-name}}"
                - name: build-static-base-image-name
                  value: "{{workflow.parameters.build-static-base-image-name}}"

          # ============ 4. 推送镜像到 nexus3（主链）============
          - name: push-image-nexus3
            depends: node-static-build-image
            templateRef:
              name: push-image-nexus3
              template: entrypoint
            arguments:
              parameters:
                - name: build-image-tar-path
                  value: "{{tasks.node-static-build-image.outputs.parameters.build-image-tar-path}}"
                - name: nexus-repo-name
                  value: "{{workflow.parameters.app-name}}/{{workflow.parameters.env}}"
                - name: nexus-image-tag
                  value: "{{tasks.git-sync.outputs.parameters.build-artifact-name}}"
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

          # ============ 2'. 产物 zip 留档（旁路，与主链并行）============
          - name: artifact-archive
            depends: node-build
            templateRef:
              name: artifact-archive
              template: entrypoint
            arguments:
              parameters:
                - name: build-artifact-path
                  value: "{{tasks.node-build.outputs.parameters.build-artifact-path}}"

          - name: push-raw-nexus3
            depends: artifact-archive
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
                - name: build-artifact-path
                  value: "{{tasks.artifact-archive.outputs.parameters.build-artifact-archive-path}}"
                - name: nexus-raw-repo
                  value: "raw-hosted"
                # 仓库内路径：app-name/env（脚本自动拼上文件名，与镜像制品路径结构一致）
                - name: nexus-raw-repo-path
                  value: "{{workflow.parameters.app-name}}/{{workflow.parameters.env}}"

          # ============ 5. 部署到 k8s（确保镜像与留档都完成后才部署）============
          - name: k8s-deploy-via-api
            depends: push-image-nexus3 && push-raw-nexus3
            templateRef:
              name: k8s-deploy-via-api
              template: entrypoint
            arguments:
              parameters:
                - name: image-ref
                  value: "{{tasks.push-image-nexus3.outputs.parameters.nexus-image-ref}}"
                - name: app-name
                  value: "{{workflow.parameters.app-name}}"
                - name: deploy-container-port
                  value: "{{workflow.parameters.deploy-container-port}}"
                - name: deploy-service-port
                  value: "{{workflow.parameters.deploy-service-port}}"
                - name: field-manager
                  value: "node-static-deploy"
```

---

## 十二、自测方案

### 12.1 测试仓库策略：一个仓库、三个分支

三种包管理器的差异**只在「lock 文件 + install 命令 + 版本激活方式」**，业务代码可以完全同源。因此不需要为每种包管理器各建一个仓库——**一个测试仓库 + 三个分支**即可覆盖全部三条测试路径：

| 分支 | lock 文件 | package.json 的 `packageManager` 字段 | 覆盖路径 |
| --- | --- | --- | --- |
| `demo-npm` | package-lock.json | 可省略（npm 为 Node 自带） | `npm ci` |
| `demo-yarn` | yarn.lock | `"packageManager": "yarn@1.22.22"` | `yarn install --frozen-lockfile` |
| `demo-pnpm` | pnpm-lock.yaml | `"packageManager": "pnpm@9.15.0"` | `pnpm install --frozen-lockfile`（corepack 激活） |

- 基础代码用 `npm create vite@latest` 生成最小模板（vanilla 或 vue 均可），保证 `build` 脚本产出含 index.html 的 dist 即可；
- 测试时通过流水线的 `git-branch` + `node-package-manager` 两个参数切换目标分支与包管理器——分支天然就是流水线的入参维度；
- 相比「三个仓库」：代码同源只维护一份；对比三种包管理器行为时排除了业务代码差异的干扰。

### 12.2 测试准备

1. Nexus3 建好 `npm-proxy` / `npm-group` / `raw-proxy-nodejs`（属性要点见 [7.1](#71-nexus3-仓库规划)）；
2. `kubectl apply` npmrc ConfigMap；
3. `node-ci` 构建镜像与 `nginx-static-base` 基础镜像已构建并推送到 nexus3 docker-hosted（构建/推送步骤见 [docs/构建/自定义镜像构建与推送指南.md](../构建/自定义镜像构建与推送指南.md)）；
4. buildkitd、git 凭据 Secret、NFS PVC 等基础设施就绪（与已有 go / java 流水线相同）；
5. 测试仓库三个分支已推送到代码平台。

### 12.3 正常路径测试步骤

对每个分支各跑一次流水线（以 npm 为例，yarn / pnpm 换分支与参数即可）：

```sh
argo submit --from workflowtemplate/node-static-build-deploy-pipeline \
  -p app-name=node-static-demo \
  -p git-url=<测试仓库地址> \
  -p git-branch=demo-npm \
  -p node-package-manager=npm
```

**验证点**：

| 环节 | 验证方式 |
| --- | --- |
| node-build | 日志可见 `npm ci` 经 `192.168.10.134:8081` 下载依赖；产物归集到 `/shared-data/target/<run-name>/<revision>`（产物目录名 = git-sync 的 revision 出参），内含 dist + package.json + package-lock.json |
| 镜像 | Nexus docker-hosted 出现 `node-static-demo/dev:<revision>`（repo = app-name/env） |
| zip 留档 | Nexus raw-hosted 出现 `node-static-demo/dev/<revision>.zip`，下载解压可见 dist 与 lock 文件 |
| 部署 | Pod Running；`curl http://<service-ip>/` 返回 index.html；`curl /healthz` 返回 ok |

### 12.4 异常路径用例

| 用例 | 构造方式 | 预期 |
| --- | --- | --- |
| 缺 lock 文件 | 分支里删掉 lock 文件提交 | node-build exit 110，报错精确指明缺哪个 lock |
| 多余 lock 文件 | 同一分支同时提交 package-lock.json + yarn.lock | 构建成功，日志出现 Warning 提示删除 |
| 构建脚本不存在 | `node-build-arguments=build:nonexist` | exit 110 |
| dist 无 index.html | 临时把构建脚本改成不产出 index.html 的命令 | exit 110，校验生效 |
| Nexus 不可达 | 停掉 Nexus 或故意改错 registry 地址 | exit 170，归因为外部依赖问题 |

> 测试仓库代码暂不生成，待模板清单落地后单独进行。
