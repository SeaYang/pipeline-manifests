# Go 私有模块设计

> 目标清单：`basetasktemplate/build/go-build.yaml`（[第七节](#七go-buildyaml-完整内容) 为完整内容）
> 编排清单：`pipelinetemplate/go-cicd-pipeline.yaml`（[第八节](#八go-cicd-pipelineyaml-改动点) 为改动点）
> token 申请与 Secret 清单：`secrets/gitlab-netrc-secret.yaml`（[第九节](#九申请-gitlab-token-并创建-secret)）
> 改动清单：`config/nexus-config.yaml`（[第十节](#十confignexus-configyaml-改动点)）
> 新增镜像：`dockerfile/golang-ci/1.26.4-alpine/Dockerfile`（[第十一节](#十一新增-dockerfilegolang-ci1264-alpinedockerfile)）
> Nexus 仓库：`go-proxy` + `go-group`（[第五节](#五nexus3-配置公共模块统一走代理)）
> 依赖缓存：GOMODCACHE 挂 PVC（[6.9](#69-gomodcache-实施方案对标-maven-的-pvc-缓存)，对标 Maven 的 `maven-repository`）
> token 申请与 Secret：[第九节](#九申请-gitlab-token-并创建-secret)
> 测试用的模块仓库（两种位置各一个）：[第十二节](#十二准备测试用的模块仓库两种位置各一个)
> 公司内部模块仓库怎么管（讨论，**暂未落地**）：[第十四节](#十四公司内部-go-模块仓库的管理讨论暂未落地)
> 升级附录：3.80 → 3.93（[附录 A](#附录-anexus3-380--393-升级步骤)）；实测记录：[附录 B](#附录-b实测记录)
>
> **状态：第一～十三节已落地**。第七～十一节的清单已应用到对应文件（`basetasktemplate/build/go-build.yaml`、`pipelinetemplate/go-cicd-pipeline.yaml`、`secrets/gitlab-netrc-secret.yaml`、`config/nexus-config.yaml`、`dockerfile/golang-ci/1.26.4-alpine/Dockerfile`），本文与清单保持同步；改清单时请同步改本文。文中涉及的脚本已在本地 Go 1.26.4 上按下文第六节的逻辑逐分支实跑验证（见 [附录 B](#附录-b实测记录)）。**第十四节是讨论稿，暂未落地**，不对应任何清单改动。
>
> **还需要你在集群外完成的**：Nexus 建 `go-proxy` / `go-group`（第五节）；GitLab 申请 token 并填入 Secret（第九节）；把 `go-mod-lib` 改 Private 并初始化、建 subgroup 模块仓库（第十二节）；构建推送 `golang-ci` 镜像（第十一节）。

---

## 一、背景与目标

### 1.1 现状

`go-build` 目前的依赖拉取配置是 `GOPROXY=https://goproxy.cn,direct`，没有 `GOPRIVATE`，镜像用官方 `golang:1.26.4-alpine`。它能编译只依赖公共模块的项目，但有四个问题：

| 问题 | 表现 |
| --- | --- |
| **镜像里没有 git** | 官方 `golang:*-alpine` 的最终层只装了 `ca-certificates`，没有 `git`。`direct` 路径要求 go 调用 git，所以当前镜像根本走不到私有模块这一步 |
| **拉不到内部模块** | 内部 GitLab 上的模块仓库是私有的，`direct` 走 git 时没有任何凭证，报 `permission denied (publickey)` 或 `repository not found` |
| **内部模块路径外泄** | 没有 `GOPRIVATE`，`go get gitlab.com/<内部路径>` 会先向 goproxy.cn 询问，团队名/项目名进入第三方代理日志；sumdb 校验时还会因为公共库不收录而直接 `verifying module: 404` 中止构建 |
| **公共模块每次都出外网** | 没有 Nexus 代理，每个 Pod 都向 goproxy.cn 拉一遍；容器内的 `GOMODCACHE` 随 Pod 销毁，同一版本反复下载 |

### 1.2 目标

1. 内部 Go 模块按 **git tag** 发布（Go 的标准做法：打 tag 即发布，没有"上传"步骤），`go-build` 能把它拉下来编译。
2. 认证方式对调用方**透明**：流水线不需要知道私有模块在根命名空间还是多层 subgroup 下。用 HTTPS token（`.netrc`，新增一个 Secret）一种方式覆盖两种位置，不提供 ssh 选项。
3. 公共模块统一经 Nexus 代理，全公司一个 `GOPROXY` 地址，命中缓存后不再出外网。
4. 模块缓存落在 PVC 上，**同一模块版本只向 GitLab 拉一次**，把对 GitLab 的压力从"每次构建 × 每个模块"降到"每个新版本一次"。
5. 凭证只走 Secret 运行时挂载，**不进镜像层**。

### 1.3 非目标

- 不做 Nexus `go (hosted)`：模块源码以 git 为唯一事实来源，hosted 只是补充手段（升级步骤见附录 A，本次不升级）。
- 不引入 Athens / Artifactory 这类"代理替你拉私有 VCS"的中间件。
- 不改造 `git-sync`、`go-build-image`、`push-*`、`k8s-deploy-*`：它们与模块拉取无关。

---

## 二、核心结论（先看这一节）

| 问题 | 结论 |
| --- | --- |
| 内部模块怎么发布 | **git tag**。`git tag v1.2.0 && git push origin v1.2.0`，到此为止 |
| 内部模块怎么拉取 | `GOPRIVATE=<内部路径前缀>` → 跳过代理直连 GitLab，用 `.netrc`（HTTPS 只读 token）认证 |
| 公共模块怎么拉取 | `GOPROXY=<nexus go-group>,direct`，匿名、零凭证 |
| 每次构建都会去 GitLab 拉吗 | **不会，前提是把 `GOMODCACHE` 挂到 PVC**（做法与 Maven 的 `maven-repository` 一致，见 [6.9](#69-gomodcache-实施方案对标-maven-的-pvc-缓存)）。缓存命中时 go 既不访问 GOPROXY 也不执行 git（实测见 [4.2](#42-实测缓存命中后-go-不碰任何远端)）。不挂缓存才是"每次构建都拉" |
| 认证方式 | **只有一种：`.netrc`（HTTPS 只读 token）**，不提供 ssh 选项。go 的发现请求带上 token 后，根命名空间与多层 subgroup 下的模块都能解析，调用方不用选、也不会选错 |
| 为什么不用 ssh | go 的发现请求（`?go-get=1`）由 go 自己发、不带 ssh 凭证；GitLab 对私有 subgroup 的未认证请求返回错误的仓库根。一个能覆盖所有情况的方式存在时，再留第二个只会多一种失败模式 |
| Nexus 要不要升级 | **不需要**。3.80 已有 `go (group)` 和 `go (proxy)`；只有 `go (hosted)` 才需要 ≥ 3.93 |
| 构建镜像要不要换 | **要**。官方 alpine 变体没有 git，自建 `golang-ci`（只装工具、不含凭证） |

---

## 三、Go 模块依赖的机制（只讲与本设计相关的部分）

### 3.1 发布侧：模块路径就是仓库地址，tag 就是版本

Go 没有 Maven 那样的 `mvn deploy`。消费方 `go get gitlab.com/team/lib@v1.2.0` 时，go 拿模块路径去解析仓库，版本号就是 git tag。所以：

- **库的 `go.mod` 第一行 `module` 必须严格等于仓库地址**（不含 `https://`、不含 `.git`）。路径与仓库地址不一致，`go get` 根本找不到。
- **tag 必须打**。不打 tag 消费方只能用伪版本 `v0.0.0-20261207xxxxxx-abcdef123456`，库每多一个 commit，消费方的 go.mod 就换一串时间戳，不可读也不可追溯。
- **库的 `go` 指令不要带 patch 版本**（写 `go 1.26` 而不是 `go 1.26.4`），否则会把消费方的最低工具链要求抬高。

伪版本（`v0.0.2-0.20261208125846-4f7b2adf2e60`）不是一种依赖类型，是版本号格式：含义是"最近的 tag 是 v0.0.1，这个 commit 在它之后、v0.0.2 尚未打出"。

### 3.2 消费侧：模块从哪条路来，由环境变量决定

```
GOPROXY     代理列表，逗号分隔依次尝试；末尾可以是 direct / off。URL 有无尾斜杠均可
GOPRIVATE   匹配的模块：不走代理、不走 sumdb，直接 git（= GONOPROXY + GONOSUMDB 的简写）
GONOSUMDB   匹配的模块不向 sum.golang.org 查询（go.sum 校验照常进行）
GOAUTH      go 自己发出的 HTTPS 请求如何认证，默认 netrc
GOTOOLCHAIN 设 local 禁止 go.mod 的版本要求触发静默下载新工具链
```

两条路互斥，对同一路径只能选一条：

| | 直连 VCS（本设计的路线） | 走内部代理 |
| --- | --- | --- |
| 配置 | `GOPRIVATE=gitlab.com/<team>/*` | `GONOSUMDB=gitlab.com/<team>/*`，**不设** `GOPRIVATE` |
| 模块从哪拉 | 跳过 GOPROXY，直接 git clone GitLab | 先问 GOPROXY，由代理返回 |
| 谁持有 Git 凭证 | 每个消费方（开发者本机、CI） | 代理（配置一次） |
| 支持 `@branch` / `@commit` | ✅ | 取决于代理是否回源 VCS |

一旦路径命中 `GOPRIVATE`，它就**完全绕过** `GOPROXY`——`,direct` 对它不起作用。所以内部模块走哪条路由 `GOPRIVATE` 决定，公共模块走哪条路由 `GOPROXY` 决定，两条路互不干扰。

**`GOPRIVATE` 的模式要精确**：写 `gitlab.com/<team>/*`，不要写 `gitlab.com/*`。写宽了，别人托管在 gitlab.com 上的公共仓库也会绕过代理缓存，直接走 git 拉取——慢且没必要。

### 3.3 两层校验：`GONOSUMDB` 不是"不校验"

| 层 | 机制 | 对内部模块 |
| --- | --- | --- |
| 第一层 | `go.sum`：下载时算 hash 与文件中记录比对，不一致则构建失败 | **照常工作** |
| 第二层 | `sum.golang.org`：Google 维护的公共透明日志，用于发现代理作恶、tag 被改 | **跳过**（`GOPRIVATE` 已隐含） |

对内部模块第二层**必须跳过**：公共库不收录内部模块，去查会得到 404，go 直接报 `verifying module: ... 404 Not Found` 中止构建。这不是"放松安全"——`go.sum` 入库后，任何人下载到的内容都必须与当时记录的 hash 一致。`GOSUMDB=off` 才是真正的"全部不校验"，公司环境不要用。

### 3.4 go 拉一个模块时到底发生了什么（为什么必须用 token、不能用 ssh）

这是整个设计里最容易绕晕的地方，用一张时序图说清楚。你在 `go.mod` 里写了一行 `require gitlab.com/team/lib v1.0.0`，执行 `go mod download` 时 go 做了这些事：

```mermaid
sequenceDiagram
    autonumber
    participant G as go 命令
    participant GL as GitLab 网页服务
    participant GIT as git
    participant CACHE as GOMODCACHE

    G->>CACHE: 这个版本下载过吗？
    alt 已缓存
        CACHE-->>G: 有，直接解压用
        Note over G,GL: 不发任何网络请求，GitLab 零压力
    else 未缓存
        rect 
        Note over G,GL: 第 ① 步「问路」：一个普通的 HTTPS 网页请求
        G->>GL: GET https://gitlab.com/team/lib?go-get=1
        GL-->>G: 网页里一行 meta：<br/>仓库在 gitlab.com/team/lib.git，用 git 拉
        end
        rect 
        Note over G,GL: 第 ② 步「下载」：这才轮到 git
        G->>GIT: 去 clone 上面告诉你的地址
        GIT->>GL: git fetch
        GL-->>GIT: 源码
        GIT-->>G: 源码
        G->>CACHE: 存起来，下次不再问
        end
    end
    G->>G: go build
```

**两步是两个不同的程序、两种不同的凭证：**

| | 第 ① 步「问路」 | 第 ② 步「下载」 |
| --- | --- | --- |
| 谁在发请求 | **go 自己**（Go 程序内部发 HTTPS） | **git**（go 在背后调用 git） |
| 请求的是什么 | 一个网页 URL（`?go-get=1`） | git 协议的 clone/fetch |
| 认证方式 | 只认 `.netrc` 里的 token（HTTPS Basic Auth） | ssh key **或** `.netrc` 里的 token |

**ssh 为什么不行**：你本地的 ssh key 只能用在第 ② 步，第 ① 步是 go 自己发的 HTTPS 请求，**它根本不认识 ssh key**，所以这一步是匿名的。对公开仓库，GitLab 对匿名问路也回答正确地址；但对**多层 subgroup 下的私有项目**，GitLab 为了不泄露"这个项目存不存在"，会给匿名问路一个**错误答案**（指向 subgroup 的根仓库）。go 拿着错误地址去 clone，自然失败。

**token 为什么行**：`.netrc` 里的 token 让第 ① 步变成"已登录"的问路，GitLab 就给出正确地址；第 ② 步 git 走 https 时，也读同一个 `.netrc`。**一份文件，两步都通，不管模块放在哪一层。**

> 关于 `url.insteadOf`：这是 git 的一个配置，作用是"把 https 地址自动改写成 ssh 地址"。它只影响第 ② 步（git 自己），对第 ① 步（go 发的网页请求）没有任何作用。所以就算配了它，第 ① 步照样是匿名的——这就是 ssh 方案在 subgroup 下必失败的根本原因，也是本设计不提供 ssh 选项的原因。

> 依据：Go 源码 `cmd/go/internal/vcs/vcs.go`（问路请求）、`cmd/go/internal/web/http.go`（凭证只在 https 下附加）；GitLab 官方文档 *Use a project as a Go package*："To use a private project in a subgroup as a Go package, you must authenticate Go requests"。实测记录见 [附录 B.2](#b2-gitlab-发现请求)。

---

### 3.5 本地电脑怎么拉私有模块（ssh key 和 token 可以共存）

你的疑问很自然：本地早就配好了 ssh key（公钥贴在 GitLab 网页上），平时 `git clone` / `git push` 都是走 ssh 的，没有 token。那 `go get` 私有模块怎么办？

**答案：ssh key 继续用，不冲突；另外再配一个 `.netrc`，专门给 go 的"问路"请求用。** 两者各管各的：

```mermaid
flowchart LR
    subgraph 本地电脑
        SSH["~/.ssh/id_rsa<br/>（已有）"]
        NETRC["~/.netrc<br/>（新增一行）"]
    end
    DEV["你敲 git clone / git push"] -->|git 走 ssh| SSH
    GO["你敲 go get / go mod tidy"] -->|"第①步 问路<br/>go 自己发 HTTPS"| NETRC
    GO -->|"第②步 下载<br/>go 调用 git"| GITC{"git 走哪条路？"}
    GITC -->|"没配 insteadOf：走 https<br/>读 .netrc"| NETRC
    GITC -->|"配了 insteadOf：走 ssh"| SSH
    NETRC --> GL[GitLab]
    SSH --> GL
```

- `git clone git@gitlab.com:team/lib.git` → 走 ssh key，和以前一样，**什么都不用改**。
- `go get gitlab.com/team/lib` → 第 ① 步问路必须用 token；第 ② 步 go 调 git 时，git 默认走 https，也读 `.netrc`。**不需要配 `insteadOf`**。
- 如果你本地 git 全局配过 `url."git@gitlab.com:".insteadOf "https://gitlab.com/"`，第 ② 步会改走 ssh——也没问题，ssh key 在本地是能用的。

**但要注意 `.netrc` 不是可选项**。一个常见的困惑是："我本地只配了 ssh key，没配 `.netrc`，为什么 `go get gitlab.com/SeaYang2/go-mod-lib` 能成功？"——因为根命名空间下的模块路径只有两段，go 问路失败后会**猜**`gitlab.com/SeaYang2/go-mod-lib.git`，恰好猜中真实仓库，于是第 ① 步被跳过、第 ② 步靠 ssh 拉到了。这只对根命名空间成立；换成 subgroup 下的模块，go 会去猜 subgroup 根（`go-libs2/shared.git`，不存在），ssh 再通也没用。实测（2026-12-08，`GOAUTH=off` + 无 `.netrc` + `insteadOf` 生效）：

| 模块 | 纯 ssh（无 `.netrc`） | 原因 |
| --- | --- | --- |
| `gitlab.com/SeaYang2/go-mod-lib`（根命名空间） | ✅ 成功 | 两段路径猜中真实仓库，问路被跳过 |
| `gitlab.com/go-libs2/shared/textutil`（subgroup） | ❌ 失败，`git ls-remote https://gitlab.com/go-libs2/shared.git` | 猜到 subgroup 根，必须靠带 token 的问路 |

所以结论是：**ssh key 负责 git 操作，`.netrc` 负责 go 问路，两者各管各的、缺一不可**（只要项目里有 subgroup 模块）。根命名空间模块"不配 `.netrc` 也能拉"是巧合，不要依赖它。

**本地怎么配 `.netrc`**（一次性，30 秒）：

1. 生成一个 Personal Access Token：GitLab 右上角头像 → **Edit profile** → 左侧 **Access → Personal access tokens** → **Generate token → Legacy token**；勾选 scope **`read_api`**（问路用）和 **`read_repository`**（下载用）；生成后立刻复制，页面刷新就看不到了。
2. 写入 `~/.netrc`（macOS / Linux；Windows 是 `%USERPROFILE%\_netrc`）：

   ```
   machine gitlab.com
   login seayang
   password glpat-xxxxxxxxxxxxxxxxxxxx
   ```

   `login` 随便填一个非空字符串（GitLab 不校验），`password` 填 token。
3. 收紧权限：`chmod 600 ~/.netrc`。

之后 `go get gitlab.com/SeaYang2/go-mod-lib@v0.0.1` 就能直接拉私有模块了，不需要任何 `GOPRIVATE` 以外的配置（`GOPRIVATE` 建议写进 shell 的 profile，见 3.2）。

**本地和 CI 用同一个 token 行不行？** 不建议。本地用你个人的 PAT；CI 用**另一个**独立的 token（见 [第九节](#九申请-gitlab-token-并创建-secret)）——同一个 token 两边用，任何一边泄露都得全部换掉，而且审计上分不清是人在拉还是流水线在拉。

---

## 四、"每次构建都会去 GitLab 拉吗？"——关于缓存与 GitLab 压力的讨论

这是你专门提出来要讨论的点，先给结论：**是否每次都拉，取决于 `GOMODCACHE` 有没有落在 PVC 上，与 git tag 发布方式本身无关。**

### 4.1 go 拉模块的真实行为

go **不是每次都完整 clone 仓库**。它按版本拉取，并且把结果写进 `GOMODCACHE`（默认 `$GOPATH/pkg/mod`）：

```
/go/pkg/mod/
├── cache/download/<模块路径>/@v/     ← "下载缓存"：.info / .mod / .zip / .ziphash（代理协议格式，永久只读）
└── cache/vcs/<hash>/                 ← "VCS 缓存"：direct 模式下的 bare 仓库（给 git fetch 增量用）
```

对某个模块版本：

- **下载缓存命中** → 直接解压 `.zip`，**不访问 GOPROXY、不执行 git**。
- 下载缓存未命中、VCS 缓存命中 → 对本地 bare 仓库做增量 `git fetch`（只传差异对象）。
- 两个都未命中 → 完整 `git fetch`（走 GitLab）。

所以"每次构建都去 GitLab 拉"只会在一种情况发生：**`GOMODCACHE` 没有持久化**。Pod 每次新建，容器内的 `/go/pkg/mod` 随之销毁，下一次构建两个缓存都是空的，于是每个内部模块都要重新向 GitLab 完整 fetch 一次。这就是当前 `go-build` 的状态——它没有挂 `/go/pkg/mod`。

### 4.2 实测：缓存命中后 go 不碰任何远端

本地用 Go 1.26.4 做了一组实验（私有模块用本地 `file://` 代理模拟，目录结构完全按 GOPROXY 协议）：

| 步骤 | 操作 | 结果 |
| --- | --- | --- |
| 1 | 冷缓存 `go mod download` | 下载 `.info/.mod/.zip`，写入 `GOMODCACHE/cache/download/...` |
| 2 | 再次 `go mod download` | 无任何 git 命令、无网络请求 |
| 3 | **把代理目录整个移走**，再跑完整的 `go-build` 脚本 | 仍然成功，产物可执行——证明缓存命中时 go 根本不访问模块源 |

结论：把 `GOMODCACHE` 挂到 PVC 后，**同一模块版本在整个集群里只向 GitLab 拉一次**。对 GitLab 的压力从"每次构建 × 每个模块"降为"每个新版本一次"，与构建频次解耦。

### 4.3 对 GitLab 的压力到底有多大

把场景拆开看：

| 场景 | 向 GitLab 发起的请求 | 评价 |
| --- | --- | --- |
| 不挂缓存，每次构建 | 每个内部模块 1 次发现请求（`?go-get=1`，走 GitLab 的 Rails，比 git fetch 更"贵"）+ 1 次 `git fetch` | **有压力**：并发 N 条流水线 × M 个模块 |
| 挂 PVC 缓存，首次见到新版本 | 1 次发现 + 1 次 fetch | 可忽略 |
| 挂 PVC 缓存，版本未变 | **0 次** | 无 |
| `git-sync` 拉主仓库 | 每次构建 1 次（代码同步，与模块拉取无关，本来就需要） | 不变 |

所以答案是：**你担心的"每次构建都去 Git 拉"在当前（不挂缓存）状态下确实成立，但这是可以、也应该消掉的**。挂缓存之后，GitLab 看到的模块拉取请求量 ≈ "模块新版本发布次数"，与 CI 并发量无关。真正与构建频次线性相关的只有 `git-sync` 那一次代码同步。

补充两点：

- **发现请求会随缓存减少吗？** 会。缓存命中时 go 连发现请求都不发（4.2 步骤 3 已证明）。缓存未命中时，一次构建里同一个模块只发一次发现请求，不按依赖方数量放大。
- **NFS 上放 `GOMODCACHE` 的代价**：模块缓存是大量小文件（每个模块解压后是源码树），NFS 的元数据性能比本地盘差，首次解压会慢一些；但缓存目录**写一次读多次**，且 go 对已解压目录只读，实际影响集中在冷启动阶段。完整实施方案见 [6.9](#69-gomodcache-实施方案对标-maven-的-pvc-缓存)。

### 4.4 两层缓存：PVC 上的 GOMODCACHE 与 Nexus 代理

对公共模块，Nexus `go (proxy)` 做的是同一件事——goproxy.cn 上的模块拉一次后缓存在 Nexus，所有 Pod 都从内网 Nexus 拿。它与 PVC 上的 `GOMODCACHE` 是**两层不同的缓存**：

```
Pod GOMODCACHE（PVC）  ──命中──►  不出 Pod
       │未命中
       ▼
Nexus go-group（内网） ──命中──►  不出外网
       │未命中（go-proxy 回源）
       ▼
goproxy.cn / GitHub
```

两层都挂上之后：公共模块第一次从外网拉，之后永久走内网；内部模块第一次从 GitLab 拉，之后永久走 PVC。

---

## 五、Nexus3 配置：公共模块统一走代理

**3.80.0 不需要升级**。在一台 `Nexus/3.80.0-06 (COMMUNITY)` 上核对过 REST API（`GET /service/rest/swagger.json` 筛 `/v1/repositories/go/*`）：`go/group` 和 `go/proxy` 两类端点**都已存在**，缺的只有 `go/hosted`。本设计只用 proxy + group。

### 5.1 建两个仓库

| 仓库 | 类型 | 关键配置 | 作用 |
| --- | --- | --- | --- |
| `go-proxy` | go (proxy) | Remote storage = `https://goproxy.cn`；开 Negative cache | 代理并缓存公共模块 |
| `go-group` | go (group) | Member repositories：`go-proxy` | 客户端唯一入口；以后加 hosted 只需把它插到 `go-proxy` 前面 |

操作路径：Web UI → ⚙ Administration → Repository → Repositories → **Create repository** → 选 `go (proxy)`：

- Name：`go-proxy`
- Remote storage：`https://goproxy.cn`
- Blob store：default
- Negative cache：勾选 Enabled（TTL 默认 1440 分钟）——对 404 也缓存，避免对不存在版本的反复回源

再建 `go (group)`：Name `go-group`，Member repositories 里把 `go-proxy` 移到右侧。

**Go proxy 仓库没有 Version policy**（那是 Maven 才有的概念）：3.80 的 `GolangProxyRepositoryApiRequest` 模型只有 name / online / storage / proxy / negativeCache / httpClient / cleanup 等字段。

**Member 顺序即查询顺序**：group 按成员顺序查找，第一个命中即返回。

### 5.2 可选：缓存 sumdb

`go (proxy)` 只缓存模块不缓存校验和。要对 `sum.golang.org` 也做缓存，需另建一个 `raw (proxy)` 指向 `https://sum.golang.org` 并**关闭 Strict Content Type Validation**，然后客户端配 `GOSUMDB='sum.golang.org <raw 仓库 URL>'`。本设计暂不做（公共模块走 Nexus 代理后 sumdb 查询量已经很小），列为后续演进。

### 5.3 一个硬约束：Go 不向 HTTP 代理发送凭证

`cmd/go/internal/web/http.go` 里的逻辑是 `if url.Scheme == "https" { auth.AddCredentials(...) }`，重试逻辑同样限定 https；URL 里内嵌 `user:pass@` 遇到明文 HTTP 会直接报 `refusing to pass credentials to insecure URL`。

本设计的 Nexus 走 `http://192.168.10.134:8081`，所以 **Go 相关仓库必须开匿名读**（写仍然要认证）。这与当前 `raw-hosted` / `docker-hosted` 的做法一致——学习环境已开启匿名访问。生产若要收紧，给 Nexus 上 HTTPS，Go 仓库才能"登录才能读"。

### 5.4 客户端配置

```sh
GOPROXY=http://192.168.10.134:8081/repository/go-group,direct
```

末尾的 `,direct` 对公共模块基本不触发（goproxy.cn 上都有），只在"不在 `GOPRIVATE` 且 goproxy.cn 也没有"时兜底直连源站。对内部模块它不起作用（命中 `GOPRIVATE` 后完全跳过代理链）。

---

## 六、go-build 的改造设计

先看全局：go-build 这个 Pod 里有什么、和谁打交道。

```mermaid
flowchart TB
    subgraph POD["go-build Pod（镜像 golang-ci：Go 工具链 + git，不含任何凭证）"]
        SCRIPT["脚本：export GOPROXY / GOPRIVATE<br/>拷 .netrc → /root/.netrc<br/>go mod download → go build"]
        GOMOD["/go/pkg/mod<br/>（GOMODCACHE）"]
        NETRCF["/root/.netrc"]
        WS["/shared-data/workspace/…<br/>源码（git-sync 同步来的）"]
        OUT["/shared-data/target/…<br/>产物二进制"]
    end
    SEC[("Secret<br/>gitlab-netrc-secret")] -.->|"- volumeMount -"| NETRCF
    PVC[("PVC nfs-pvc<br/>subPath go-mod-cache")] --- GOMOD
    PVC --- WS
    PVC --- OUT
    SCRIPT -->|"① 私有模块<br/>命中 GOPRIVATE"| GL["GitLab<br/>问路 + 下载（带 token）"]
    SCRIPT -->|"② 公共模块<br/>走 GOPROXY"| NX["Nexus go-group<br/>（go-proxy 缓存 goproxy.cn）"]
    NX -->|"未命中才回源"| GP["goproxy.cn"]
    SCRIPT -.->|"缓存命中则谁都不找"| GOMOD
```

一张图里要记住的三件事：**凭证只从 Secret 卷进来**（不进镜像）；**公共模块和私有模块走两条不同的路**（GOPROXY vs GOPRIVATE）；**缓存挂在 PVC 上**（命中就不出门）。

### 6.1 原则：工具进镜像，凭证走挂载

| 放进镜像的 | 运行时挂载的 |
| --- | --- |
| `git`、`ca-certificates`、`tzdata`、Go 工具链 | `.netrc`（Secret 卷 `gitlab-netrc`）：GitLab 只读 token |
| — | `GOPRIVATE` / `GOPROXY` 等非敏感配置（入参 → 环境变量） |

把 token / key COPY 进镜像层是明确禁止的：镜像层不可变，凭证会永久留在层里，后续层删除也能从层里还原；轮换要重建镜像并更新所有流水线；镜像一旦分享凭证跟着泄露。

### 6.2 构建镜像：`golang-ci:1.26.4-alpine`

官方 `golang:1.26.4-alpine` 没有 git，必须自建。Dockerfile 见第十一节，内容只有一行 `apk add`，**不含任何凭证**。按仓库规范放在 `dockerfile/golang-ci/<Go 版本>/Dockerfile`，与 `maven-ci`、`node-ci` 同一套路（目录名即 tag，换 Go 版本 = 换 tag），推到 Nexus `docker-hosted`。构建/推送步骤沿用 [自定义镜像构建与推送指南](./自定义镜像构建与推送指南.md)。

> 替代方案：直接用 Debian 变体 `golang:1.26.4`，它基于 `buildpack-deps:*-scm`，自带 git。代价是镜像大很多，且没有 tzdata 配置。零构建成本，但不推荐。

### 6.3 入参设计（新增）

| 参数 | 默认值 | 说明 |
| --- | --- | --- |
| `build-go-proxy` | `http://192.168.10.134:8081/repository/go-group,direct` | GOPROXY 列表 |
| `build-go-private-patterns` | `gitlab.com/SeaYang2/*,gitlab.com/go-libs2/*` | GOPRIVATE 模式列表。**只写自己的私有仓库前缀**；无私有模块的项目传空字符串。这个默认值反映的是当前学习环境（个人命名空间 + 一个群组）的仓库布局，**公司内部应该收敛成一个前缀**，见 [第十四节](#十四公司内部-go-模块仓库的管理讨论暂未落地) |
| `build-go-verify-sum` | `true` | 编译前 `go mod tidy -diff` 校验 go.mod/go.sum |
| `build-mod-cache-dir` | `/shared-data/go-mod-cache` | GOMODCACHE 在 PVC 上的目录 |

`build-go-image` 默认值从 `golang:1.26.4-alpine` 改为 `192.168.10.134:8082/golang-ci:1.26.4-alpine`。

**认证方式不做成入参**：一个项目的依赖里可能**同时**有根命名空间和多层 subgroup 下的模块，而 CI 无法预知、也不应该让调用方去判断该传哪种。ssh 的问题是结构性的（go 的发现请求不带 ssh 凭证，subgroup 下的模块必失败），`.netrc` 则两种位置都能解析。既然一种方式能覆盖所有情况，就不留第二个选项——少一个入参，少一种失败模式，少一条排障路径。`.netrc` 的 machine 由 Secret 内容决定，脚本只做一致性校验（见 6.5 第 3 步）。

### 6.4 卷与挂载

```text
volumes:               # 模板内声明，用于文档化依赖 + 支持整体引用
  - name: gitlab-netrc # secret/gitlab-netrc-secret（新增，唯一认证方式）
volumeMounts:
  - mountPath: /gitlab-netrc    → 拷到 /root/.netrc，chmod 600
  - mountPath: /go/pkg/mod     → subPath: go-mod-cache，挂 shared-data（模块缓存）
```

`templateRef` 不传播子模板的 `spec.volumes`，父流水线（`go-cicd-pipeline.yaml`）需在自身 `spec.volumes` 里声明 `gitlab-netrc`（**新增**）。`gitlab-ssh` 卷父流水线本来就有（git-sync 在用），但 go-build 不再挂它。

### 6.5 脚本流程

```mermaid
flowchart TD
    A(["开始"]) --> B["环境自检<br/>go version、git 必须存在"]
    B -->|"缺 git"| E100a["exit 100<br/>提示换 golang-ci 镜像"]
    B --> C["export GOTOOLCHAIN=local<br/>GOPROXY / GOPRIVATE / GOFLAGS"]
    C --> D{"build-go-private-patterns<br/>为空？"}
    D -->|是| D1["warn：跳过 .netrc 装载"]
    D -->|否| D2["拷 /gitlab-netrc/netrc → /root/.netrc<br/>chmod 600"]
    D2 --> D3{".netrc 里有对应 host<br/>的 machine 条目？"}
    D3 -->|否| E100b["exit 100<br/>提示补哪一行 machine"]
    D3 -->|是| D4["info：.netrc 已装载"]
    D1 --> E
    D4 --> E["cd 工作区 → cd 构建目录<br/>校验 go.mod 存在"]
    E -->|"目录/go.mod 不存在"| E100c["exit 100"]
    E --> F{"build-go-verify-sum<br/>= true？"}
    F -->|是| G["go mod tidy -diff"]
    G -->|"有 diff"| E100d["exit 100<br/>打印 diff，提示本地 tidy 后提交"]
    G -->|一致| H
    F -->|否| H["mkdir 产物目录 + 缓存目录"]
    H --> I["go mod download"]
    I -->|"失败"| E170["exit 170<br/>token 权限 / GOPRIVATE / machine 三方向提示"]
    I --> J["go build -trimpath"]
    J -->|"失败"| E110["exit 110<br/>编译失败"]
    J --> K["写出参 /tmp/build-artifact-path"]
    K --> Z(["结束"])
```

退出码语义沿用现有约定：**100** 用户/配置错误（改参数或仓库就能解决）、**110** 编译失败（代码问题）、**170** 外部依赖错误（网络 / 凭证 / 代理）。三条 100 分支分别对应：缺 git、`.netrc` 不匹配、go.mod/go.sum 问题。

### 6.6 错误码

沿用现有约定：100 用户/配置错误、110 编译失败、170 外部依赖错误。新增的失败场景归类如下：

| 场景 | 退出码 | 日志里给出的排障提示 |
| --- | --- | --- |
| 镜像没有 git | 100 | 改用 golang-ci 镜像 |
| 构建目录没有 go.mod | 100 | 检查 build-context-path |
| `tidy -diff` 不一致 | 100 | 本地 `go mod tidy` 并提交 go.mod/go.sum |
| `.netrc` 缺对应 host 的 machine 条目 | 100 | 按 GOPRIVATE 第一个模式的 host 校验；提示补哪一行 |
| `/gitlab-netrc/netrc` 不存在 | 100 | Secret 未创建或 key 名不对 |
| `404` / `unauthorized` | 170 | token 无 `read_api`/`read_repository` 权限或已过期 |
| `repository not found` / 404 | 170 | 模块不在 GOPRIVATE 内，走了代理 |
| `unrecognized import path` | 170 | token 对该模块无读权限，或 `.netrc` 的 machine 与模块路径 host 不一致 |

### 6.7 为什么必须先 `tidy -diff` 再 `download`（实测发现）

一个反直觉的事实：**`go mod download` 在 go.sum 缺失时会静默生成 go.sum 并返回 0**，只有 `go build` 才会因缺 go.sum 失败。实测（Go 1.26.4）：

| 操作 | go.sum 状态 | 结果 |
| --- | --- | --- |
| `go mod download` | 不存在 | **exit 0，go.sum 被自动创建** |
| `go build` | 不存在 | exit 1，`missing go.sum entry` |
| `go build` | hash 被篡改 | exit 1，`SECURITY ERROR ... checksum mismatch` |

现有脚本是"先 download 后 build"，顺序本身没问题（build 会兜底）。但加了 `GOFLAGS=-mod=mod` 之后，`download` 生成 go.sum 的行为会让"开发者忘记提交 go.sum"被**悄悄掩盖**——构建照样成功，go.sum 永远不会被提交。所以要在 download 之前用 `go mod tidy -diff` 把这类问题拦住（Go 1.23+；不一致时打印 unified diff 并非零退出，**不修改任何文件**）。

两个要注意的点：

- **`tidy -diff` 在冷缓存下会访问模块源**（它要解析全部依赖才能算 diff）。所以认证装载必须在它之前（脚本顺序正确），且它和后面的 `download` 访问同一个源、共享同一个缓存，不会额外增加对 GitLab 的压力。
- **`tidy -diff` 失败有两种原因**：① 真的不一致；② 依赖拉不下来（认证/网络）。两者都该失败，但排障时要看 diff 内容：有 diff 输出是①，输出里是 `unrecognized import path` / `permission denied` 是②。

### 6.8 并发写 GOMODCACHE 安全吗

安全。go 对 `GOMODCACHE/cache/download/.../@v/` 下每个文件用 `.lock` 文件做跨进程互斥（`flock`），多个 Pod 同时写同一模块版本时一方等锁、另一方写完后直接用。已解压的模块目录（`cache/download/<path>@<ver>/`）是只读的（文件 0444 + 目录 0555），不存在写冲突。NFS 上的 `flock` 由 NFSv4 原生支持。

### 6.9 GOMODCACHE 实施方案（对标 Maven 的 PVC 缓存）

和 Maven 的 `/root/.m2/repository` 挂 PVC 是同一个思路：**把依赖缓存从容器可写层挪到共享 PVC 上，Pod 销毁后缓存不丢，所有构建共享一份**。

#### 6.9.1 与 Maven 缓存的对照

| | Maven 本地仓库 | Go 模块缓存 |
| --- | --- | --- |
| 容器内默认位置 | `/root/.m2/repository` | `/go/pkg/mod`（官方镜像 `GOPATH=/go`） |
| 环境变量 | `-Dmaven.repo.local` | `GOMODCACHE` |
| PVC 子目录 | `maven-repository` | `go-mod-cache` |
| 挂载方式 | `subPath: maven-repository` → `/root/.m2/repository` | `subPath: go-mod-cache` → `/go/pkg/mod` |
| 存的内容 | jar / pom / metadata | `.info` `.mod` `.zip`（下载缓存）+ 解压后的源码树 + VCS bare 仓库 |
| 并发写安全 | Maven 3.9 本地仓库基本安全（有 `_remote.repositories` 等临时文件） | go 对每个版本文件用 `.lock` 做跨进程 `flock`；已解压目录只读 |
| 命中后是否还访问远端 | 不访问（`mvn` 只在缺构件时下载） | **不访问**（实测：模块源移走仍能构建，见 4.2） |
| 清理 | 按 atime 删旧 | 同左，但**删前必须 `chmod -R u+w`**（目录只读）；暂不实施 |

Maven 已有的做法（`maven-build.yaml` / `maven-deploy.yaml`）：

```yaml
          - mountPath: /root/.m2/repository
            subPath: maven-repository
            name: shared-data
```

Go 照搬：

```yaml
          - mountPath: /go/pkg/mod
            subPath: go-mod-cache
            name: shared-data
```

两者互不干扰：`maven-repository` 与 `go-mod-cache` 是同一个 PVC 上的两个不同子目录。

#### 6.9.2 为什么用 subPath 而不是整卷挂载

`shared-data` 已经整卷挂在 `/shared-data/`。如果再把同一个 PVC 整卷挂到 `/go/pkg/mod`，会有两个问题：① `/go/pkg/mod` 里会看到 `workspace/`、`target/`、`git/` 等无关目录，go 虽然只用 `cache/` 子目录，但容易误导排障；② 两个挂载点之间没有隔离，误删影响面大。`subPath` 只把 PVC 的一个子目录暴露给容器，干净且与 maven 一致。

> subPath 挂载的一个限制：**subPath 目录不存在时 kubelet 会自动创建**，但 PVC 必须是 `ReadWriteMany`（Nexus 这里是 NFS RWX），否则多 Pod 并发挂不上——这与 maven 的前提相同。

#### 6.9.3 PVC 上的目录布局

```
nfs-pvc/
├── workspace/{run}/git/           # git-sync 写入的源码（每次 run 隔离）
├── target/{run}/                  # go-build 产物（每次 run 隔离）
├── git/                           # git-sync 的仓库缓存
├── maven-repository/              # Maven 本地仓库（已有）
└── go-mod-cache/                  # GOMODCACHE（本次新增）
    ├── cache/
    │   ├── download/<模块路径>/@v/
    │   │   ├── v1.0.0.info  v1.0.0.mod  v1.0.0.zip  v1.0.0.ziphash
    │   │   └── list
    │   ├── download/<模块路径>@v1.0.0/   # 解压后的只读源码树（0555/0444）
    │   └── vcs/<hash>/                   # direct 模式下的 bare 仓库（增量 fetch 用）
    └── sumdb/…                           # sumdb 缓存（若启用）
```

#### 6.9.4 容量估算

模块缓存的大小 ≈ 项目全部依赖（含传递依赖）的源码总量，通常是 **几百 MB 到 2–3 GB**（纯 Go 项目偏小；含 cgo / 大型 SDK 的偏大）。与 Maven 不同，Go 缓存**不按版本线性增长**——同一模块的新版本会新增一个 `.zip` 和一棵解压树，但旧版本如果没有项目引用就是纯浪费，所以清理策略比容量上限更重要。

建议：PVC 给 `go-mod-cache` 预留 **5 GB**。缓存只增不减，后期如果需要清理，按 atime 删旧即可（见 6.9.6）；目前暂不实施，先观察 `du -sh /shared-data/go-mod-cache` 的增长趋势。

#### 6.9.5 冷热验证

| 验证点 | 怎么看 |
| --- | --- |
| 挂载生效 | Pod 里 `go env GOMODCACHE` 输出 `/go/pkg/mod`；`ls /go/pkg/mod/cache` 存在 |
| 冷缓存 | 首次构建日志里有 `go: downloading <模块>@<版本>`；`/shared-data/go-mod-cache/cache/download/<模块>/@v/` 下出现 `.zip` |
| 热缓存 | 同一项目第二次构建，`go mod download` 阶段**不再出现** `go: downloading` |
| 跨 Pod 复用 | 删掉 Pod 重跑，仍命中（缓存不在容器层） |
| 对 GitLab 的压力 | GitLab 的 repository pull / go-get 请求计数应≈模块新版本数，与构建次数无关 |

#### 6.9.6 缓存目录的清理（暂不实施）

模块缓存只增不减，但目前**不做清理**：容量按 6.9.4 预留，先观察增长。将来需要时，按 atime 删旧目录即可（CronWorkflow 或复用 `clean-pipeline.yaml` 的模式）。唯一要注意的坑：已解压的模块目录是只读的（0555/0444），删除前必须先 `chmod -R u+w`，否则 `rm -rf` 会报 `Permission denied`（实测踩过）。

#### 6.9.7 与 Nexus 代理的分层

GOMODCACHE（PVC）和 Nexus `go-group` 是两层缓存，职责不同，不要混：

- **GOMODCACHE** 解决"同一 Pod 集群内重复下载"——命中就不出 Pod。
- **Nexus go-group** 解决"出外网"——GOMODCACHE 未命中时先问 Nexus，命中就不出外网。

两层都开之后：公共模块第一次从 goproxy.cn 拉、之后永久走内网；内部模块第一次从 GitLab 拉、之后永久走 PVC（见 [4.4](#44-两层缓存pvc-上的-gomodcache-与-nexus-代理)）。

> 不要试图用 Nexus 代替 GOMODCACHE：Nexus 命中仍要走网络 + 解压，而且 Nexus 上的 `go (proxy)` 对内部模块无能为力（它不会去私有 VCS 拉）。

---

## 七、`go-build.yaml` 完整内容

> 相对现状的改动：`app.kubernetes.io/description` 补充私有模块说明；`spec.volumes` 增加 `gitlab-netrc`；新增 4 个入参（`build-go-proxy`、`build-go-private-patterns`、`build-go-verify-sum`、`build-mod-cache-dir`）；`volumeMounts` 增加 2 个挂载（netrc、GOMODCACHE）；脚本重写（环境配置改为 export、`.netrc` 装载、`tidy -diff` 校验、GOMODCACHE 目录创建）。`build-go-image` 默认值改为自建镜像；`envFrom` 增加 `nexus-config`，`build-go-proxy` 留空时回落到 `NEXUS_GO_URL`（见第十节）。

```yaml
apiVersion: argoproj.io/v1alpha1
kind: WorkflowTemplate
metadata:
  name: go-build
  namespace: argo
  labels:
    app.kubernetes.io/name: go-build
    app.kubernetes.io/version: "0.0.2"
    app.kubernetes.io/part-of: pipeline
    kubernetes.io/os: linux
  annotations:
    app.kubernetes.io/description: "在上游 git-sync 同步的源码基础上，用 Go 工具链容器把源码编译成静态二进制，落到共享 PVC，并把产物路径暴露给下游（制品上传 / 镜像构建）。支持私有模块：匹配 build-go-private-patterns 的模块用 HTTPS token（.netrc）直连 GitLab，其余模块走 GOPROXY；模块缓存挂 PVC 跨构建复用。"
spec:
  workflowMetadata:
    labels:
      app.kubernetes.io/name: go-build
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
    # GitLab HTTPS 只读 token（见 secrets/gitlab-netrc-secret.yaml）：拉私有模块的唯一认证方式。
    # 一份 .netrc 同时服务 go 的发现请求与 git 的 https 拉取，根命名空间与多层 subgroup 下的模块都支持。
    - name: gitlab-netrc
      secret:
        secretName: gitlab-netrc-secret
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
            description: "本次运行名称，用作产物输出目录的隔离前缀（避免并发构建互相覆盖）"
          - name: build-workspace-path
            default: "/shared-data/workspace/git-sync-qdpkt/git"
            description: "工作区根目录（上游 git-sync 同步源码的路径），脚本会 cd 进去执行构建"
          - name: build-context-path
            default: "."
            description: "构建命令执行目录（go.mod 所在目录），相对工作区的路径，默认根目录。单模块项目填 . 即可；多模块 monorepo 填对应子模块目录（如 service-a）"
          - name: build-module-path
            default: "cmd/server"
            description: "构建模块路径（main 函数所在目录），相对 build-context-path 的路径。如果 main 就在 go.mod 同级目录，填 . 即可"
          - name: build-go-env
            default: "CGO_ENABLED=0"
            description: "构建时的环境变量前缀，默认禁用 CGO 做静态链接；可改成带 GOOS/GOARCH 等"
          - name: build-artifact-name
            default: "go-web-demo"
            description: "产物二进制文件名（通常来自上游 git-sync 的同名出参，无扩展名）"
          - name: build-go-image
            default: "192.168.10.134:8082/golang-ci:1.26.4-alpine"
            description: "构建容器镜像引用（Go 工具链 + git；拉私有模块必需 git）。见 dockerfile/golang-ci/"
          - name: build-target-path
            default: "/shared-data/target"
            description: "pv 中保存制品的根目录（挂在共享 PVC 上，每次 run 在其下建子目录隔离）"
          - name: build-go-proxy
            default: ""
            description: "GOPROXY 列表，留空则用 ConfigMap nexus-config 的 NEXUS_GO_URL 拼 ${NEXUS_GO_URL}/go-group,direct（公共模块先走 nexus3 的 go (group)，成员 go-proxy → goproxy.cn，命中缓存不再出外网；全部未命中再 direct 兜底）。无 Nexus 时可显式传 https://goproxy.cn,direct。匹配 build-go-private-patterns 的模块不经过这里"
          - name: build-go-private-patterns
            default: "gitlab.com/SeaYang2/*,gitlab.com/go-libs2/*"
            description: "GOPRIVATE 模式列表（逗号分隔的 glob，匹配模块路径前缀）：命中的模块跳过 GOPROXY 与 sumdb、直连 GitLab，用 Secret gitlab-netrc-secret 的 HTTPS token 认证（见 secrets/gitlab-netrc-secret.yaml）。只写自己的私有仓库前缀，不要写 gitlab.com/*（否则别人托管在 gitlab.com 上的公共仓库也会绕过代理缓存）。无私有模块时留空字符串即可"
          - name: build-go-verify-sum
            default: "true"
            description: "编译前是否执行 go mod tidy -diff 校验 go.mod/go.sum 与源码一致（Go 1.23+）。true 时 go.sum 缺失/过期直接失败，避免 go mod download 静默生成 go.sum 掩盖漏提交；排查问题时可临时设为 false"
          - name: build-mod-cache-dir
            default: "/shared-data/go-mod-cache"
            description: "模块缓存（GOMODCACHE）在 PVC 上的目录，跨构建复用：同一模块版本只向 GitLab/goproxy 拉一次。不在 PVC 上时每次构建都会重新下载全部依赖"
      outputs:
        parameters:
          - name: build-artifact-path
            valueFrom:
              path: /tmp/build-artifact-path
      script:
        resources:
          requests:
            cpu: "0.5"
            memory: "512Mi"
          limits:
            cpu: "2"
            memory: "2Gi"
        volumeMounts:
          # 共享存储：读上游 git-sync 的源码、写编译产物。
          - mountPath: /shared-data/
            name: shared-data
          # GitLab HTTPS token（由脚本拷贝为 /root/.netrc，权限 0600）。
          - mountPath: /gitlab-netrc
            name: gitlab-netrc
            readOnly: true
          # 模块缓存：PVC 上的固定目录挂到 GOMODCACHE，同一模块版本只拉一次。
          # 用 subPath 而非整卷挂载：shared-data 已挂载在 /shared-data/，subPath 允许同卷挂到第二个路径。
          - mountPath: /go/pkg/mod
            subPath: go-mod-cache
            name: shared-data
        envFrom:
          # 统一日志函数库（LOG_SH：颜色 + 时间戳），脚本开头 eval "$LOG_SH" 后即可用 info/error
          - configMapRef:
              name: log-config
          # nexus3 go 仓库根地址 NEXUS_GO_URL（平台级配置，与 maven 的 NEXUS_MAVEN_URL 同一模式）
          - configMapRef:
              name: nexus-config
        env:
          # POSIX 时区格式（UTC+8），busybox date 直接解析，不依赖镜像内 tzdata 库
          - name: TZ
            value: CST-8
        # 构建镜像由入参 build-go-image 决定（Go 工具链 + git，而非固定镜像）。
        # 官方 golang:*-alpine 不带 git，无法直连拉私有模块，默认用自建的 golang-ci（见 dockerfile/golang-ci/）。
        # 国内拉取 Docker Hub 可能需要加速器，或在 worker 预加载后改 imagePullPolicy: Never。
        image: "{{inputs.parameters.build-go-image}}"
        imagePullPolicy: IfNotPresent
        command: [ sh ]
        source: |
          set -eu

          # ---------- 日志函数（来自 ConfigMap log-config，含时间戳/颜色）----------
          eval "$LOG_SH"

          # ---------- 错误码（集中定义，便于上游区分错误类型）----------
          readonly EXIT_USER_ERROR=100       # 用户参数/配置错误（工作区/上下文目录不存在、go.sum 未提交等）
          readonly EXIT_BUILD_ERROR=110      # 编译失败（代码问题）
          readonly EXIT_EXTERNAL_ERROR=170   # 外部依赖错误（依赖下载失败：GOPROXY/GitLab 凭证/网络）

          # ---------- 入参 -> shell 变量 ----------
          go_proxy="{{inputs.parameters.build-go-proxy}}"
          # GOPROXY 未显式指定时回落到 ConfigMap nexus-config 的 NEXUS_GO_URL（迁移 Nexus 只改 ConfigMap）
          if [ -z "$go_proxy" ]; then
            if [ -z "${NEXUS_GO_URL:-}" ]; then
              error "build-go-proxy 为空且 NEXUS_GO_URL 未注入，请检查 ConfigMap nexus-config 与 envFrom"
              exit "$EXIT_USER_ERROR"
            fi
            go_proxy="${NEXUS_GO_URL%/}/go-group,direct"
          fi
          private_patterns="{{inputs.parameters.build-go-private-patterns}}"
          verify_sum="{{inputs.parameters.build-go-verify-sum}}"
          mod_cache_dir="{{inputs.parameters.build-mod-cache-dir}}"

          go version
          # 镜像里必须有 git：私有模块落到 direct 时由 go 调用 git 拉取
          if ! command -v git >/dev/null 2>&1; then
            error "构建镜像缺少 git，无法拉取私有模块：请改用 golang-ci 镜像（dockerfile/golang-ci/）"
            exit "$EXIT_USER_ERROR"
          fi
          git --version

          # ---------- 1. Go 环境配置（export 不落盘：Pod 每次新建，go env -w 写的文件反正会丢）----------
          # GOTOOLCHAIN=local：go.mod 的 go 指令高于镜像 Go 版本时直接报错，而不是静默联网下载新工具链
          export GOTOOLCHAIN=local
          # GOPROXY：公共模块先走 nexus3 go-group（go-proxy 缓存 goproxy.cn），全部未命中再 direct
          export GOPROXY="$go_proxy"
          # GOPRIVATE：命中的私有模块跳过 GOPROXY 与 sumdb，直连 GitLab（GOPRIVATE 已隐含 GONOSUMDB）
          # 不设的后果：内部模块路径会先被发到公共代理/sumdb 查询（路径泄露 + 404 校验失败）
          export GOPRIVATE="$private_patterns"
          # GOFLAGS=-mod=mod：允许 go 命令在需要时补全 go.sum（否则 -mod=readonly 下 tidy -diff 会先报缺条目）。
          # "不许改 go.mod/go.sum"由下方 tidy -diff 校验保证，而不是靠 readonly。
          export GOFLAGS="-mod=mod"

          # ---------- 2. 私有模块认证（.netrc 一份文件两侧通吃）----------
          # 工具在镜像里，凭证只走 Secret 挂载，不进镜像层。
          # go 的发现请求（?go-get=1，GOAUTH 默认 netrc）与 git 的 https 拉取（libcurl，git http.c 默认
          # CURLOPT_NETRC=OPTIONAL）都读同一个 .netrc，所以不需要 insteadOf、不需要 credential helper。
          # 发现请求带上 token 后，GitLab 对多层 subgroup 下的私有项目也返回正确的 go-import，
          # 根命名空间与 subgroup 两种位置的模块用同一份配置，调用方不需要关心模块在哪一层。
          # 为什么 subgroup 必须带 token 问路：匿名问路时 GitLab 对私有 subgroup 返回 subgroup 根
          # （go-libs2/shared.git）这个错误地址；而根命名空间模块（如 SeaYang2/go-mod-lib）路径只有两段，
          # go 问路失败后会猜 gitlab.com/<user>/<repo>.git，恰好就是真实仓库——所以"只配 ssh key 不配 netrc"
          # 对根命名空间模块碰巧能用，对 subgroup 模块必失败。CI 里没有 ssh key，两种位置都只能靠 .netrc。
          if [ -z "$private_patterns" ]; then
            warn "build-go-private-patterns 为空，无需私有模块认证，跳过 .netrc 装载"
          else
            if [ ! -f /gitlab-netrc/netrc ]; then
              error "/gitlab-netrc/netrc 不存在：请确认 Secret gitlab-netrc-secret 已创建且 key 名为 netrc（见 secrets/gitlab-netrc-secret.yaml）"
              exit "$EXIT_USER_ERROR"
            fi
            cp /gitlab-netrc/netrc /root/.netrc
            chmod 600 /root/.netrc
            # 从 GOPRIVATE 第一个模式里取 host（gitlab.com/team/* → gitlab.com），仅用于日志与一致性校验
            netrc_host="${private_patterns%%,*}"
            netrc_host="${netrc_host%%/*}"
            netrc_host="${netrc_host#\*.}"
            netrc_host="${netrc_host%%\**}"
            # .netrc 的 machine 必须覆盖该 host，否则 go 的发现请求不带凭证 → subgroup 下解析失败 / 私有仓库 404。
            # 在这里拦住，比等到 go mod download 报一个语义模糊的 404 再去猜要好。
            if [ -z "$netrc_host" ] || ! grep -qE "^[[:space:]]*machine[[:space:]]+${netrc_host//./\\.}([[:space:]]|\$)" /root/.netrc; then
              error "gitlab-netrc-secret 的 .netrc 里没有 machine ${netrc_host:-<空>} 条目，与 build-go-private-patterns=${private_patterns} 不匹配"
              error "请在 .netrc 中添加：machine ${netrc_host} login <token-user> password <token>"
              exit "$EXIT_USER_ERROR"
            fi
            info "私有模块认证：.netrc（machine ${netrc_host}）"
          fi
          git config --global --add safe.directory "*"

          # ---------- 3. 进入工作区 ----------
          if ! cd "{{inputs.parameters.build-workspace-path}}"; then
            error "工作区目录不存在: {{inputs.parameters.build-workspace-path}}"
            exit "$EXIT_USER_ERROR"
          fi

          # ---------- 4. 校验并进入构建命令执行目录（go.mod 所在目录）----------
          ctx="{{inputs.parameters.build-context-path}}"
          if [ ! -d "$ctx" ]; then
            error "构建命令执行目录不存在: $ctx"
            exit "$EXIT_USER_ERROR"
          fi
          cd "$ctx"
          info "当前构建目录: $(pwd)"
          if [ ! -f go.mod ]; then
            error "当前目录没有 go.mod: $(pwd)（请检查 build-context-path 是否指向 go.mod 所在目录）"
            exit "$EXIT_USER_ERROR"
          fi

          # ---------- 5. go.mod / go.sum 一致性校验（go.sum 必须入库）----------
          # 为什么必须先校验再下载：实测 go mod download 在 go.sum 缺失时会静默生成 go.sum 并返回 0，
          # 只有 go build 才会因缺 go.sum 失败。若只做"先 download 后 build"，"忘记提交 go.sum"就被悄悄掩盖了。
          if [ "$verify_sum" = "true" ]; then
            info "校验 go.mod / go.sum 与源码是否一致（go mod tidy -diff）..."
            if ! tidy_diff=$(go mod tidy -diff 2>&1); then
              error "go.mod / go.sum 与源码不一致，请在本地执行 go mod tidy 并提交 go.mod、go.sum："
              printf '%s\n' "$tidy_diff" | sed 's/^/    /'
              exit "$EXIT_USER_ERROR"
            fi
          fi

          # ---------- 6. 准备产物输出目录与模块缓存目录 ----------
          # 产物路径用 pipeline-run-name 做前缀 → 并发隔离，多次 run 互不覆盖。
          build_artifact_path="{{inputs.parameters.build-target-path}}/{{inputs.parameters.pipeline-run-name}}/{{inputs.parameters.build-artifact-name}}"
          mkdir -p "$(dirname "$build_artifact_path")"
          # 模块缓存目录（挂载点 /go/pkg/mod ↔ PVC 的 subPath go-mod-cache，二者是同一物理目录）
          mkdir -p "$mod_cache_dir"

          # ---------- 7. 下载依赖（命中缓存则不访问任何远端）----------
          # 在构建命令执行目录（go.mod 所在目录）执行 go mod download。
          # 单独一步便于区分「依赖拉不下来」与「编译不过」。
          # 缓存命中（GOMODCACHE 已有该版本的 .zip）时 go 不访问 GOPROXY 也不执行 git：
          #   同一模块版本只向 GitLab / goproxy.cn 拉一次，对 GitLab 的压力从"每次构建×每个模块"降到"每个新版本一次"。
          info "下载 Go 模块依赖（GOMODCACHE=${mod_cache_dir}）..."
          if ! go mod download; then
            error "依赖下载失败，请检查："
            error "  1) GOPROXY=${go_proxy} 是否可达"
            error "  2) 私有模块：GOPRIVATE=${private_patterns}（.netrc 已装载且 machine 已校验）"
            error "     报 404 / unauthorized → gitlab-netrc-secret 的 token 无 read_api/read_repository 权限或已过期"
            error "     报 repository not found → 该模块不在 GOPRIVATE 内，走了代理被 404"
            error "     报 unrecognized import path → token 对该模块无读权限，或 .netrc 的 machine 与模块路径 host 不一致"
            exit "$EXIT_EXTERNAL_ERROR"
          fi

          # ---------- 8. 编译（核心）----------
          # build-go-env 作为环境变量前缀展开（默认 CGO_ENABLED=0 静态编译）；
          # -trimpath：裁剪源码绝对路径，利于可复现构建与安全；
          # -v：打印被编译的包名，便于 CI 日志阅读。
          #
          # build-module-path 指定 main 函数所在目录（相对 build-context-path）。
          # 规整路径：go build 把「不带 ./ ../ / 前缀」的参数当作 import path——
          # 裸的 cmd/server 会去 GOROOT/src/cmd 找，报 "is not in std"，根本不查本模块。
          # 故对裸相对路径补 ./ 强制按目录解析；入参已是目录形式（. ./xxx ../xxx /abs）
          # 则保持原样，避免 ./.、././xxx 这类冗余拼接。
          mod="{{inputs.parameters.build-module-path}}"
          if [ ! -d "$mod" ]; then
            error "构建模块路径不是一个目录: $mod"
            exit "$EXIT_USER_ERROR"
          fi
          case "$mod" in
            .*|/*) : ;;
            *) mod="./$mod" ;;
          esac
          info "开始编译..."
          if ! {{inputs.parameters.build-go-env}} go build -trimpath -v -o "$build_artifact_path" "$mod"; then
            error "编译失败，请联系应用开发人员检查代码"
            exit "$EXIT_BUILD_ERROR"
          fi

          # ---------- 9. 写出参 ----------
          echo -n "$build_artifact_path" > /tmp/build-artifact-path
          info "go-build 完成，产物: $build_artifact_path"
```

---

## 八、`go-cicd-pipeline.yaml` 改动点

流水线模板只改**两处**，不新增 task、不新增参数：

| 位置 | 改动 | 原因 |
| --- | --- | --- |
| `spec.volumes` | 新增 `gitlab-netrc`（`secretName: gitlab-netrc-secret`） | `templateRef` 不传播子模板的 volumes，父流水线必须自己声明，否则 go-build 的 Pod 挂不上卷起不来 |
| `build-go-image` 默认值 | `golang:1.26.4-alpine` → `192.168.10.134:8082/golang-ci:1.26.4-alpine` | 官方 alpine 没有 git |

`build-go-private-patterns`、`build-go-verify-sum`、`build-go-proxy`、`build-mod-cache-dir` 这四个参数**不透传**，直接用 go-build 模板的默认值。理由：它们是平台级约定（哪些路径算私有、GOPROXY 指哪、缓存放哪），不是应用级的差异；放到流水线参数里只会让前端多四个没人改的字段。需要特殊覆盖时再单独加。

> `gitlab-ssh` 卷父流水线里本来就有（git-sync 在用），go-build 不再引用它，保持原样。

### 8.1 `spec.volumes` 新增

```yaml
  volumes:
    # ……（shared-data / gitlab-ssh / docker-config 保持不变）
    # GitLab HTTPS token：go-build 拉私有模块的唯一认证方式。
    # 根命名空间与多层 subgroup 下的模块都靠它，一份 .netrc 两侧通吃。
    - name: gitlab-netrc
      secret:
        secretName: gitlab-netrc-secret
```

### 8.2 `build-go-image` 默认值

```yaml
      - name: build-go-image
        value: "192.168.10.134:8082/golang-ci:1.26.4-alpine"
        description: "自带 Go 工具链 + git 的构建镜像（官方 alpine 没有 git，拉不了私有模块）"
```

`go-build` task 的 `arguments.parameters` **不变**。

---

## 九、申请 GitLab token 并创建 Secret

CI 里 go 拉私有模块全靠这一个 token。本节：选哪种 token → 怎么在 GitLab 网页上生成 → 做成 K8s Secret → 怎么验证 token 对不对。

```mermaid
flowchart LR
    A["GitLab 网页<br/>生成 token"] -->|"复制 token 值<br/>（只显示一次）"| B["填进 Secret 清单<br/>的 .netrc"]
    B -->|"kubectl apply"| C["K8s Secret<br/>gitlab-netrc-secret"]
    C -->|"volumeMount"| D["go-build Pod<br/>/root/.netrc"]
    D -->|"第①步 问路 + 第②步 下载"| GL[GitLab]
    D -.->|"脚本校验：machine 是否<br/>覆盖 GOPRIVATE 的 host"| PASS{"一致？"}
    PASS -->|否| ERR["exit 100<br/>提示补哪一行"]
    PASS -->|是| OK["继续 go mod download"]
```

### 9.1 用哪种 token

| | Personal Access Token（PAT） | Group Deploy Token |
| --- | --- | --- |
| 绑定到 | **个人账号** | **群组**（不绑定任何人） |
| 可用 scope | `read_api` ✅、`read_repository` ✅ | 只有 `read_repository`，**没有 `read_api`** |
| 能覆盖 subgroup 下的项目 | ✅（只要本人有权限） | ✅（群组级覆盖该群组下所有子群组和项目） |
| 人离职 / 轮换 | 需要换 token 并更新 Secret | 不受影响 |
| 适合 | **本地开发**（3.5）；或**先按官方文档要求的 scope 跑通** | CI 长期使用；但需先验证问路请求是否可用（见下） |

**为什么官方文档要求 `read_api`**：GitLab 文档 *Use a project as a Go package* 写的是"A personal access token with `read_api` scope"。`read_api` 对应的是第 ① 步问路（它走的是 GitLab 的 web/API 认证）；`read_repository` 对应第 ② 步下载。

**Deploy Token 的不确定点**：它没有 `read_api`，只有 `read_repository`。按 GitLab 文档，deploy token 可用于 "Git commands"（即第 ② 步），但第 ① 步问路是否能用 deploy token 认证，官方文档没有明确说。**本设计按官方文档的主推方案走 PAT**；Deploy Token 作为备选，建议你按 9.4 的方法验证一下问路请求——如果可用，CI 长期用 Deploy Token 更好（不绑定个人）。

### 9.2 生成 Personal Access Token（GitLab 网页）

1. 右上角头像 → **Edit profile**
2. 左侧 **Access → Personal access tokens**（或直接访问 `https://gitlab.com/-/user_settings/personal_access_tokens`）
3. 右上 **Generate token → Legacy token**
4. 填写：
   - **Token name**：`ci-go-modules`（自己认得就行）
   - **Expiration date**：建议设一个（默认 365 天）；到期前 GitLab 会邮件提醒
   - **Scopes**：勾 **`read_api`** 和 **`read_repository`**。不要勾 `api`（那是可写的，CI 不需要）
5. **Generate token**。**页面会显示一次 token 值（`glpat-` 开头），立刻复制**，刷新就看不到了

> 想省事可以直接用带预填参数的链接：`https://gitlab.com/-/user_settings/personal_access_tokens?name=ci-go-modules&scopes=read_api,read_repository`，打开后只需点 Generate。

### 9.3 生成 Group Deploy Token（备选）

1. 进入群组页（如 `https://gitlab.com/go-libs2`）→ 左侧 **Settings → Repository → Deploy tokens**（展开）
2. 填写：
   - **Name**：`ci-go-modules`
   - **Expiration date**：按需（可不填，永不过期）
   - **Scopes**：勾 **`read_repository`**
   - **Username**：可自定义，不填默认是 `gitlab+deploy-token-N`
3. **Create deploy token**。页面显示 **username** 和 **token** 两个值，**都要复制**（`.netrc` 的 `login` 填 username，`password` 填 token）

> 群组级 Deploy Token 覆盖该群组下**所有**子群组和项目。如果模块分散在多个顶层群组（比如 `go-libs2` 和你的个人命名空间 `SeaYang2`），** Deploy Token 覆盖不到个人命名空间**——这是它和 PAT 的另一个区别，也是本设计主推 PAT 的原因之一。

### 9.4 创建 Secret 之前，先验证 token 能用

拿到 token 后，在本地先模拟"问路"和"下载"两步，确认 token 对**两种位置**的模块都有效，再去 create Secret：

```bash
TOKEN=glpat-xxxxxxxx            # 换成你刚复制的
USER=seayang                    # PAT 的 login 随便填非空即可；Deploy Token 填它的 username

# 第 ① 步「问路」——带 token 访问 ?go-get=1，两种位置各试一次
#   期望：返回的 meta 里 go-import 指向正确的仓库根
for m in SeaYang2/go-mod-lib go-libs2/shared/textutil; do
  echo "== $m"
  curl -s -u "$USER:$TOKEN" "https://gitlab.com/$m?go-get=1" \
    | grep -o '<meta name="go-import"[^>]*>'
done
# 期望输出：
#   SeaYang2/go-mod-lib        → content="gitlab.com/SeaYang2/go-mod-lib git https://gitlab.com/SeaYang2/go-mod-lib.git"
#   go-libs2/shared/textutil     → content="gitlab.com/go-libs2/shared/textutil git https://gitlab.com/go-libs2/shared/textutil.git"
#   如果第二个返回的是 go-libs2/shared.git（subgroup 根）→ 这个 token 不能用于问路（Deploy Token 可能如此），改用 PAT

# 第 ② 步「下载」——用 token 做一次 git ls-remote
git ls-remote "https://${USER}:${TOKEN}@gitlab.com/go-libs2/shared/textutil.git" | head -2
# 期望：列出 refs（main、v0.0.1）
```

**两个检查都过了，再把 token 做成 Secret。** 这一步能省掉大量"流水线里 404 不知道为什么"的排查。

### 9.5 Secret 清单

```yaml
# gitlab-netrc-secret.yaml
apiVersion: v1
kind: Secret
metadata:
  name: gitlab-netrc-secret
  namespace: argo
  labels:
    app.kubernetes.io/name: gitlab-netrc-secret
    app.kubernetes.io/version: "0.0.1"
    app.kubernetes.io/part-of: pipeline
  annotations:
    app.kubernetes.io/description: "GitLab HTTPS 只读 token（.netrc 格式），go-build 拉私有模块的唯一认证方式；根命名空间与多层 subgroup 下的模块都靠它。"
type: Opaque
# stringData：明文写入，kubectl apply 时自动 base64 编码存入 etcd。
# .netrc 格式：machine <host> login <用户名> password <token>
#   - machine 必须是 go.mod 里私有模块路径的 host（这里是 gitlab.com）；go-build 脚本会校验它与 GOPRIVATE 的 host 一致
#   - PAT：login 填任意非空字符串（如你的用户名），password 填 glpat-xxx
#   - Deploy Token：login 填它的 username（gitlab+deploy-token-N），password 填 token
# ⚠️ 明文进入 git 历史，仅适合学习仓库；生产请用 SealedSecrets / External Secrets / SOPS 等加密方案管理。
stringData:
  # key 名必须是 netrc（go-build 脚本按 /gitlab-netrc/netrc 读取）
  netrc: |
    machine gitlab.com
    login seayang
    password glpat-xxxxxxxxxxxxxxxxxxxx
```

应用：

```bash
kubectl apply -f secrets/gitlab-netrc-secret.yaml
# 确认 key 名和内容格式（不会打印 token 值本身）
kubectl -n argo get secret gitlab-netrc-secret -o jsonpath='{.data.netrc}' | base64 -d | sed 's/password .*/password ***/'
```

### 9.6 轮换

token 过期前 GitLab 会邮件提醒（Deploy Token 是到期前 60/30/7 天）。轮换只需两步：GitLab 上生成新 token → 改 Secret 里的 `password` → `kubectl apply`。**不需要重新构建镜像、不需要改流水线**——这也是凭证走 Secret 挂载而不打进镜像的意义。

---

## 十、`config/nexus-config.yaml` 改动点

把 Go 代理地址收敛到 ConfigMap，与 `NEXUS_MAVEN_URL` 同一模式：迁移 Nexus 时只改这里，不用动模板。

```yaml
data:
  # ……（NEXUS_MAVEN_URL 保持不变）
  # nexus3 go 仓库根地址（go (group)，成员 go-proxy → goproxy.cn）。
  # go-build 据此拼出 GOPROXY：${NEXUS_GO_URL}/go-group,direct
  NEXUS_GO_URL: "http://192.168.10.134:8081/repository"
```

[第七节](#七go-buildyaml-完整内容) 的 `go-build.yaml` 已经配好 `envFrom: nexus-config`，并在 `build-go-proxy` 留空时回落到这个变量。

---

## 十一、新增 `dockerfile/golang-ci/1.26.4-alpine/Dockerfile`

```dockerfile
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
```

同时在 [自定义镜像构建与推送指南](./自定义镜像构建与推送指南.md) 的表格里登记一行，并把下面这行加进其"一条龙"脚本：

```bash
build_and_push "$REGISTRY/golang-ci:1.26.4-alpine"   dockerfile/golang-ci/1.26.4-alpine
```

---

## 十二、准备测试用的模块仓库（两种位置各一个）

要验证"一份 `.netrc` 两种位置都能拉"，测试项目 `go-web-demo` 需要同时依赖两个私有模块：一个在**用户根命名空间**下，一个在**多层 subgroup** 下。本节从零把两个仓库建出来。

```mermaid
flowchart TD
    subgraph GitLab["GitLab 上要准备的仓库"]
        A["gitlab.com/SeaYang2/go-mod-lib<br/>（已有，用户根命名空间）<br/>改：初始化成 Go 模块 + 改 Private + 打 tag"]
        subgraph SG["新建：group → subgroup → project（多层 subgroup）"]
            B["gitlab.com/go-libs2（group，Public）"]
            C["gitlab.com/go-libs2/shared（subgroup）"]
            D["gitlab.com/go-libs2/shared/textutil<br/>（project，Private）"]
        end
    end
    A -->|"require v0.0.1"| DEMO["go-web-demo<br/>（消费方，改 go.mod 引入两个模块）"]
    D -->|"require v0.0.1"| DEMO
    DEMO -->|"流水线 go-build<br/>一份 .netrc 拉两个"| OK["两个模块都下载成功"]
```

### 12.1 现状：`go-mod-lib` 是哪种

| 项 | 现状 | 要做的事 |
| --- | --- | --- |
| 位置 | `gitlab.com/SeaYang2/go-mod-lib` —— **用户根命名空间**（`SeaYang2` 是你的用户名，不是 group） | 不用动，正好当"根命名空间"那种 |
| 内容 | 已初始化成 Go 模块（`go.mod` + `stringutil` 包） | 不用动 |
| 可见性 | **Public**（匿名 https 能访问） | **改成 Private**，否则测不出任何私有模块的逻辑 |
| tag | 已有 `v0.0.1` | 不用动；消费方 `require` 这个版本 |

> 可见性检查方法：浏览器开一个无痕窗口访问 `https://gitlab.com/SeaYang2/go-mod-lib`，能看到就是 Public。改 Private：仓库页 **Settings → General → Visibility, project features, permissions → Project visibility 选 Private → Save changes**。

### 12.2 `go-mod-lib` 当初是怎么初始化的（根命名空间那种）

> 仓库现已初始化完成（`go.mod` + `stringutil` + `v0.0.1`），下面是当时的做法，留作新建同类仓库的参考；**已经不需要再执行**。

```bash
cd /Users/seayang/Documents/gitlab/go-mod-lib

# 1. go.mod —— module 路径必须严格等于仓库地址，少一个字 go get 就找不到
cat > go.mod <<'EOF'
module gitlab.com/SeaYang2/go-mod-lib

go 1.26
EOF
# 库的 go 指令写 1.26 不写 1.26.4：带 patch 会抬高消费方的最低工具链要求

# 2. 第一个包
mkdir -p stringutil
cat > stringutil/stringutil.go <<'EOF'
package stringutil

// Reverse 反转字符串（按 rune，中文也正确）
func Reverse(s string) string {
	r := []rune(s)
	for i, j := 0, len(r)-1; i < j; i, j = i+1, j-1 {
		r[i], r[j] = r[j], r[i]
	}
	return string(r)
}

// PadLeft 左侧补零到指定宽度
func PadLeft(s string, width int) string {
	for len(s) < width {
		s = "0" + s
	}
	return s
}
EOF

cat > stringutil/stringutil_test.go <<'EOF'
package stringutil

import "testing"

func TestReverse(t *testing.T) {
	got := Reverse("hello")
	if got != "olleh" {
		t.Fatalf("Reverse(hello) = %q, want olleh", got)
	}
}

func TestPadLeft(t *testing.T) {
	if got := PadLeft("7", 3); got != "007" {
		t.Fatalf("PadLeft(7,3) = %q, want 007", got)
	}
}
EOF

printf 'bin/\n' > .gitignore

# 3. 本地自测
go test ./...

# 4. 提交 + 打 tag（打 tag 就是 Go 的"发布"，没有上传步骤）
git add . && git commit -m "init: add stringutil package"
git tag v0.0.1
git push origin main --tags
```

然后在 GitLab 网页上把仓库改成 **Private**（12.1 的方法）。改完后本地验证它真的私有化了：

```bash
# 无痕窗口/另一台机器上：匿名问路应该被拒绝或返回错误地址
curl -s -o /dev/null -w '%{http_code}\n' "https://gitlab.com/SeaYang2/go-mod-lib.git/info/refs?service=git-upload-pack"
# Public 时是 200；Private 后不再是 200（通常是 401）
```

### 12.3 新建多层 subgroup 的模块仓库

目标结构：`gitlab.com/go-libs2/shared/textutil`（group `go-libs2` → subgroup `shared` → project `textutil`），模块路径就是 `gitlab.com/go-libs2/shared/textutil`，**三层**。

**GitLab 网页操作：**

1. **建 group**：GitLab 顶部 **Create new → Group** → Group name 填 `go-libs2`（path 自动同名）→ Visibility 按需（测试用的 `go-libs2` 建成了 Public，不影响结论：起决定作用的是 **project** 的可见性，不是 group 的）→ **Create group**。
2. **建 subgroup**：进入 `go-libs2` 群组页 → **Create new → Subgroup** → Name 填 `shared` → Private → **Create subgroup**。
3. **建 project**：进入 `go-libs2/shared` → **Create new → Project** → Project name 填 `textutil` → Visibility **Private**（继承 group 也可以）→ **Create project**。不要勾选 "Initialize repository with a README"，本地推上去更干净。

**本地初始化并推送：**

```bash
cd /Users/seayang/Documents/gitlab
mkdir textutil && cd textutil

cat > go.mod <<'EOF'
module gitlab.com/go-libs2/shared/textutil

go 1.26
EOF

cat > truncate.go <<'EOF'
package textutil

// Truncate 超过 max 时截断并加省略号
func Truncate(s string, max int) string {
	r := []rune(s)
	if len(r) <= max {
		return s
	}
	if max < 1 {
		return ""
	}
	return string(r[:max]) + "..."
}
EOF

cat > truncate_test.go <<'EOF'
package textutil

import "testing"

func TestTruncate(t *testing.T) {
	if got := Truncate("hello world", 5); got != "hello..." {
		t.Fatalf("got %q", got)
	}
	if got := Truncate("hi", 5); got != "hi" {
		t.Fatalf("got %q", got)
	}
}
EOF

git init -b main . && git add . && git commit -m "init: add textutil package"
git tag v0.0.1
# ssh 推送（你本地 ssh key 已配好，这是 git 操作，走 ssh 没问题）
git remote add origin git@gitlab.com:go-libs2/shared/textutil.git
git push origin main --tags
```

> 为什么 subgroup 的模块要用 **ssh 推**、拉的时候却要用 token？推是你本人用 git，ssh key 没问题；拉是 CI 里的 go 命令，第 ① 步问路 go 自己发 HTTPS，必须 token。两件事、两套凭证，不矛盾。

### 12.4 让 `go-web-demo` 同时依赖两个模块

```bash
cd /Users/seayang/Documents/gitlab/go-web-demo

# 前提：本地 ~/.netrc 已按 3.5 配好（这两个仓库都是 Private，没 token 拉）
go get gitlab.com/SeaYang2/go-mod-lib@v0.0.1
go get gitlab.com/go-libs2/shared/textutil@v0.0.1
go mod tidy

# 检查 go.sum 里两行都在（没有就是没拉成功）
grep -E 'go-mod-lib|textutil' go.sum
```

在某个接口里调用一下，作为运行时验证：

```go
import (
	"gitlab.com/SeaYang2/go-mod-lib/stringutil"
	"gitlab.com/go-libs2/shared/textutil"
)

// 例：echo 接口里加两个字段
resp.Data["reversed"] = stringutil.Reverse(req.Name)
resp.Data["truncated"] = textutil.Truncate(req.Name, 4)
```

提交 `go.mod`、`go.sum`、业务代码。**`go.sum` 必须提交**，否则流水线会在 `tidy -diff` 校验处以 100 退出（见 6.7）。

### 12.5 本地验证两步都能通

在跑流水线之前，先在本机用和 CI 完全相同的 Go 环境变量验证一遍，排除掉"是模块仓库的问题"还是"是流水线的问题"：

```bash
cd /Users/seayang/Documents/gitlab/go-web-demo

# 用一个空缓存，强制走网络，能看到两个模块都被下载
export GOMODCACHE=$(mktemp -d) GOTOOLCHAIN=local GOPRIVATE='gitlab.com/SeaYang2/*,gitlab.com/go-libs2/*'
go mod download -x 2>&1 | grep -E 'go-mod-lib|textutil|go-get'
go build ./... && go test ./...
```

`GOPRIVATE` 两个前缀用逗号隔开。看到两行 `go: downloading gitlab.com/...` 就说明本地 `.netrc` 对两种位置都生效了。**本地通了，流水线才值得去跑**；本地不通先查 `.netrc`（12.6）。

### 12.6 本地不通时的快速排查

| 现象 | 原因 | 处理 |
| --- | --- | --- |
| `unrecognized import path ... 404` / `invalid server response` | `.netrc` 没配、或 token 没 `read_api`，问路被拒 | 检查 `~/.netrc` 的 machine 是否 `gitlab.com`、token scope |
| 解析到 `gitlab.com/go-libs2/shared.git`（subgroup 根）而不是 `.../shared/textutil.git` | 问路是匿名的（token 没生效）——这正是 ssh 方案在 subgroup 下的失败形态 | 确认 `GOAUTH` 没被设成 `off`；确认 `.netrc` 权限和格式 |
| `permission denied (publickey)` | 第 ② 步 git 走了 ssh 但 key 没配 | 本地不该出现；检查是否全局配了 `insteadOf` |
| `repository not found` | `GOPRIVATE` 没覆盖到该模块，走了 goproxy.cn | 把模块前缀加进 `GOPRIVATE` |
| `verifying module: 404` | 同上，去 sumdb 查了 | 同上 |

---

## 十三、落地顺序与验证

### 13.1 落地顺序

```
① Nexus 建 go-proxy / go-group（第五节）               ← 可独立先做，不影响现有流水线
② 申请 token 并本地验证两种位置都能拉（第九节 9.2–9.4）
③ 准备两个私有模块仓库，go-web-demo 引入它们，本地跑通（第十二节）
④ 构建推送 golang-ci 镜像（第十一节）
⑤ apply gitlab-netrc-secret（第九节 9.5）+ nexus-config（第十节）
⑥ apply go-build.yaml（第七节）+ go-cicd-pipeline.yaml（第八节）
⑦ 跑一次流水线，按 13.2 逐层验证
```

③ 放在流水线之前是故意的：**本地先用和 CI 相同的 Go 环境变量跑通**，能把"模块仓库/token 的问题"和"流水线的问题"分开。本地不通就先别碰流水线。

### 13.2 逐层验证

按依赖顺序逐层验证，每一层通过再进下一层，出问题时能快速定位：

1. **镜像**：`kubectl run -n argo test-go --rm -it --restart=Never --image=192.168.10.134:8082/golang-ci:1.26.4-alpine -- sh -c 'go version && git --version'`
2. **Nexus 代理**：`GOPROXY=http://192.168.10.134:8081/repository/go-group go mod download github.com/spf13/cobra@v1.8.0`，然后在 Nexus UI 的 Browse 里看到 `go-proxy` 下有缓存
3. **私有模块**：用一个依赖了私有模块的项目跑流水线；最好同时含根命名空间和 subgroup 下的模块，验证一份 `.netrc` 两种都能拉。失败先看是 `404`/`unauthorized`（token 权限/过期）还是 `repository not found`（`GOPRIVATE` 没生效）
4. **缓存**：同一项目连续跑两次，第二次日志里不应出现 `go: downloading`；PVC 上 `/shared-data/go-mod-cache` 应有内容
5. **go.sum 校验**：故意删掉 go.sum 提交一次，应在 `tidy -diff` 阶段以 100 退出并打印 diff

### 13.3 排障速查

| 现象 | 原因 | 处理 |
| --- | --- | --- |
| `exec: "git": executable file not found` | 用了官方 alpine 镜像 | 换 `golang-ci` |
| `404` / `unauthorized` | token 缺 `read_api`/`read_repository`，或已过期 | 重新生成 PAT 并更新 `gitlab-netrc-secret`（见第九节） |
| `repository not found` 或代理返回 404 | 模块路径没命中 `GOPRIVATE`，走了代理 | 把模块前缀加进 `build-go-private-patterns` |
| `unrecognized import path ... invalid server response` / 解析到 `subgroup.git` | 发现请求没带上 token：`.netrc` 的 machine 与模块 host 不一致，或 token 对该模块无读权限 | 校正 `.netrc` 的 machine；确认 token scope |
| `verifying module: 404 Not Found` | `GOPRIVATE` 没覆盖到该模块，去 sumdb 查了 | 同"repository not found" |
| `SECURITY ERROR ... checksum mismatch` | go.sum 与实际下载内容不一致 | 核对 tag 是否被移动过；确认后本地 `go mod tidy` 重新生成并提交 |
| `go.mod requires go >= 1.x` 报错 | 镜像 Go 版本低于 go.mod 要求（`GOTOOLCHAIN=local` 让它直接失败） | 换更高版本的 `golang-ci` 镜像 |
| 第二次构建仍出现 `go: downloading` | 缓存没挂上 / `build-mod-cache-dir` 不在 PVC | 检查 volumeMounts 的 subPath 与 PVC |

---

## 十四、公司内部 Go 模块仓库的管理（讨论，暂未落地）

> **状态：讨论稿**。本节不对应任何清单改动，`go-build.yaml` / `nexus-config.yaml` / `gitlab-netrc-secret.yaml` 均保持第七～十节的样子。落地时再按 14.6 的顺序改，并同步更新第六、七、十节。

### 14.1 问题：`build-go-private-patterns` 的默认值会发散

当前默认值是 `gitlab.com/SeaYang2/*,gitlab.com/go-libs2/*`——一个个人命名空间加一个群组，这是学习/演示环境的真实布局，但作为公司内的默认值有两个问题：

1. **与 1.2 的目标 3 不对称**。公共模块那一侧已经做到"全公司一个 `GOPROXY` 地址"（Nexus `go-group`，地址由 ConfigMap 提供），私有模块这一侧却是"每个团队一个前缀"，列表随团队数量线性增长。
2. **每新增一个群组都要改模板默认值，或者让每条流水线自己传参覆盖**。前者意味着平台团队频繁改模板，后者意味着各项目的流水线参数五花八门——这正是"发散"的来源。

还有一个现成的小隐患：脚本只从 patterns 的**第一个**模式里取 host 去校验 `.netrc`（6.5 第 2 步）。列表一长，后面模式的 host 如果不同，根本不会被校验到，报错要到 `go mod download` 阶段才出现。

### 14.2 根因：模块路径就是仓库地址

Go 模块有一个硬约束（见 3.1）：**库的 `go.mod` 第一行 `module` 必须严格等于仓库地址**。所以"模块路径前缀"不是配置问题，是**仓库放在哪**的问题；仓库放在哪又取决于 GitLab 的群组结构。发散的源头只有三个：

| 源头 | 表现 |
| --- | --- |
| 模块仓库放在个人命名空间（如 `SeaYang2`） | 人走了仓库归谁？token 权限怎么覆盖？ |
| 每个团队各建一个顶层群组放自己的库 | `GOPRIVATE` 列表随团队数量线性增长 |
| 没有命名规范 | `utils`、`common`、`lib`、`go-lib` 满天飞，功能重叠 |

反过来，只要规定"所有内部 Go 模块仓库必须放在某个固定前缀下"，patterns 就能收成一个 glob。

### 14.3 仓库布局：一个顶层群组，按领域分子群组

```
gitlab.com/<company>/
├── go-libs/                 ← 所有可复用 Go 模块，只有这里有库
│   ├── middleware/          axmw、ratelimit、recovery …
│   ├── database/            mysqlx、redisx、txmanager …
│   ├── observability/       logr、tracing、metrics …
│   ├── config/              viperx、consul-loader …
│   └── sdk/                 对外 SDK（给外部公司用，单独一层便于开放权限）
└── <业务线>/…               ← 应用仓库（main 包），不放库
```

- 模块路径天然带领域前缀，一眼能看出是干什么的：`gitlab.com/acme/go-libs/middleware/axmw`
- 应用仓库不放库，库仓库不放 `main`——两者职责分开，权限模型也分开（库要全公司可读，应用只有本团队可读）
- 对应的 `GOPRIVATE` 只有一项：`gitlab.com/<company>/go-libs/*`

### 14.4 认证：一张群组级 Deploy Token 覆盖全部

这是统一前缀带来的最实际的收益。第九节已经指出：群组级 Deploy Token **覆盖不到个人命名空间**，所以模块散在个人命名空间时只能退回用个人 PAT；而 PAT 绑定个人，人离职、轮换都要改 Secret。

模块全在一个群组下之后：

- CI 用**群组级 Deploy Token**（`read_repository`），不绑定任何个人，轮换只改 Secret，不动镜像、不动流水线
- 但有一个**必须先验证的点**：9.1 已经承认，Deploy Token 能否用于第 ① 步"问路"（`?go-get=1`）官方没有明说（它只有 `read_repository`，没有 `read_api`）。落地前按 9.4 的 curl 方法对 subgroup 下的模块验一次
  - 问路通 → 用 Deploy Token，`.netrc` 的 `login` 填它的 username
  - 问路不通 → 仍用 PAT，但 **PAT 应注册在一个"机器人账号"下**（专用账号、只做 CI 拉模块、有到期提醒），不能是某个员工的个人账号
- 这一步和"统一前缀"强耦合：前缀不统一，Deploy Token 就覆盖不了所有模块，只能用个人 PAT；想用 Deploy Token，就得先把仓库收进一个群组

### 14.5 模板侧：patterns 从"每条流水线传"变成"平台级配置"

与 `build-go-proxy` 完全对称——入参留空则回落到 ConfigMap，迁移 GitLab 实例或改群组名只改 ConfigMap，模板不绑定任何公司/群组：

```yaml
# config/nexus-config.yaml（或单独建一个 go-config）
data:
  NEXUS_GO_URL: "http://192.168.10.134:8081/repository"
  GOPRIVATE_PATTERNS: "gitlab.com/<company>/go-libs/*"    # 新增
```

```sh
# go-build.yaml 脚本里的对应改动（示意）
private_patterns="{{inputs.parameters.build-go-private-patterns}}"
if [ -z "$private_patterns" ] && [ -n "${GOPRIVATE_PATTERNS:-}" ]; then
  private_patterns="$GOPRIVATE_PATTERNS"
fi
```

需要同时注意的语义变化：**当前"传空字符串 = 没有私有模块、跳过 `.netrc` 装载"**（6.5 第 2 步）。引入 ConfigMap 回落之后，"空"的含义变成"用平台默认"，想表达"真的没有私有模块"需要另一个显式值（例如 `none`）。改动时要把这个语义一起定义清楚，并同步修改 6.3 的参数说明、第七节的脚本和 13.3 的排障表。

host 校验也可以顺手补强：收成一个前缀后，取第一个模式就是取全部；如果仍然允许多个模式，应改为对每个模式都校验 `.netrc` 里有对应的 `machine`，而不是只看第一个。

### 14.6 发布规范：tag 即发布，semver

- 打 `vX.Y.Z` tag 就是发布（3.1），没有上传步骤；**禁止**消费方用 `@branch`、`@commit` 固定依赖——不可复现，版本号里也看不出语义
- 库的 `go` 指令不带 patch 版本（3.1）
- 主版本 ≥ 2 时统一用 `/v2` 子目录（模块路径以 `/v2` 结尾），不用 `+incompatible`
- 源码需要管控的库（授权算法、安全组件）才走 Nexus `go (hosted)`（[附录 A.8](#a8-升级后如果要启用-go-hosted)），**不作为默认**；且走 hosted 的模块不能放进 `GOPRIVATE`（会绕过 group），路径分流要提前规划
- 新库进入 `go-libs` 需要 review：每个子群组指定 Owner，防止再出现一个什么都往里塞的 `utils`

### 14.7 本地开发：与 CI 同一套约定

开发者本机只需要一次性配置（见 3.5）：

```sh
go env -w GOPRIVATE=gitlab.com/<company>/go-libs/*
# ~/.netrc 加一行 machine gitlab.com login <用户名> password <PAT>
```

ssh key 继续管 `git clone` / `git push`，两者不冲突。新员工入职文档里就这两行，不需要知道"张三的库在哪个命名空间、李四的库在哪个群组"。

### 14.8 度量：怎么知道有没有收敛

定期扫描各应用仓库的 `go.mod`，统计 `require` 里命中 `gitlab.com/` 但**不**在 `go-libs/*` 前缀下的模块——这就是发散度。数字不为零就说明有库放错了位置，比等到 `GOPRIVATE` 列表越写越长再回头整理便宜得多。

### 14.9 落地顺序（供日后参考）

```
① GitLab 建 <company>/go-libs 及领域子群组，指定各子群组 Owner
② 把现有模块仓库迁入（GitLab 转移项目会保留旧路径重定向，但库的 module 行要改，
   消费方需同步改 require；可以分批迁，迁一个改一个）
③ 按 9.4 验证群组级 Deploy Token 对 subgroup 模块的问路是否可用，决定用 Deploy Token 还是机器人 PAT
④ 改 ConfigMap 加 GOPRIVATE_PATTERNS；go-build.yaml 默认值改空 + 回落逻辑 + "空"的语义重定义
⑤ 同步更新本文第六、七、十、十三节
⑥ 写规范：库必须放 go-libs、必须打 semver tag、禁止 @branch 依赖、新库需 review
```

越早做越便宜：现在只有一个群组一个个人命名空间，迁移成本几乎只是"建群组 + 改 ConfigMap"；等每个团队都建了十几个库再收，就是一次跨所有团队的迁移。

---

## 附录 A：Nexus3 3.80 → 3.93 升级步骤

**本次不执行**。主路线（git tag + 直连 GitLab + Nexus 只做公共代理）在 3.80 上已完整可用。只有要用 `go (hosted)`（把模块 zip 上传到 Nexus，而不是留在 git）才需要升级到 ≥ 3.93。以下步骤留作日后需要时的操作手册。

### A.1 为什么是 3.93

- 3.93.0（2026-06-04）新增 `go (hosted)`；`go (group)` 和 `go (proxy)` 在 3.80 就有。
- 3.93 线目前最新 patch 是 **3.93.4**（2026-11-18），含 Java4Shell（CVE-2026-114938）缓解。**不要停在 3.93.0**。
- 用官方 Docker 镜像部署时 Java 是捆绑的，Java 版本门槛基本无感。

### A.2 升级前必须知道的事

| 门槛 | 影响 | 本环境是否受影响 |
| --- | --- | --- |
| **Nexus 不支持降级** | 升级出问题只能靠备份回滚 | 必须先备份（A.3） |
| ≥ 3.81：Jetty 9 → 12 | 自定义 Jetty / 自带 HTTPS / 自定义请求日志需调整；Dropwizard 指标名变化 | 本环境用默认 HTTP 8081，**不受影响** |
| ≥ 3.83：Firewall for Docker | 开启 Firewall 的 Docker 仓库拉取有性能影响 | 社区版无此功能，**不受影响** |
| ≥ 3.85：搜索索引变更 | **升级后必须手动跑一次** "Repair – Rebuild repository search" | **需要做**（A.6） |
| ≥ 3.87：内置 Java 21 | 旧 Java truststore 不复用；proxy / LDAP 用自签证书的要重配 | 无自签证书，**不受影响** |
| ≥ 3.99：需 Java 25 | 升级时自动重加密已存 secrets | 本目标是 3.93.x，**不涉及** |

### A.3 备份

```bash
cd ~/nexus
# 1. 停机（保证数据一致）
docker compose down
# 2. 打包数据卷（docker named volume）
docker run --rm -v nexus_nexus-data:/data -v "$PWD":/backup alpine \
  tar czf /backup/nexus-data-$(date +%Y%m%d).tar.gz -C /data .
# 3. 确认备份大小非零
ls -lh nexus-data-*.tar.gz
```

回滚 = 停容器、删卷、用备份恢复、改回旧镜像 tag、启动。

### A.4 修改 compose 的镜像 tag

```yaml
services:
  nexus:
    image: sonatype/nexus3:3.93.4      # 从 3.80.0 升到 3.93.4（固定 tag，不用 latest）
    # ……其余保持不变（端口 / 卷 / 内存 / ulimits）
```

### A.5 升级

```bash
cd ~/nexus
docker compose pull            # 预拉镜像，避免启动时等待
docker compose up -d
docker compose logs -f nexus   # 等待 "Started Sonatype Nexus COMMUNITY 3.93.4-..."
```

首次启动会做数据库迁移，比平时慢几分钟。轮询直到 200：

```bash
curl -i http://localhost:8081/ | head -1
```

### A.6 升级后必做：重建搜索索引

≥ 3.85 的要求，不做的话 UI 搜索结果不完整：

Web UI → ⚙ Administration → System → Tasks → **Create task** → 类型选 **Repair – Rebuild repository search** → 立即执行 → 等待完成。

### A.7 验证

```bash
# 1. 版本
curl -s http://localhost:8081/service/rest/v1/status | head -c 300; echo
docker compose logs nexus | grep -i "Started Sonatype"

# 2. 已有仓库都在（raw-hosted / docker-hosted / maven-* / go-proxy / go-group）
curl -s http://localhost:8081/service/rest/v1/repositories | python3 -c 'import sys,json; [print(r["name"], r["format"], r["type"]) for r in json.load(sys.stdin)]'

# 3. 现有制品还能拉（用之前上传过的 raw 制品）
curl -I http://localhost:8081/repository/raw-hosted/go-web-demo/server-1.0 | head -1

# 4. Go 代理仍可用
GOPROXY=http://localhost:8081/repository/go-group go mod download github.com/spf13/cobra@v1.8.0 && echo "go-proxy OK"

# 5. docker-hosted 仍可拉
docker pull 192.168.10.134:8082/alpine:3.22
```

### A.8 升级后：如果要启用 `go (hosted)`

**Nexus 侧**：Create repository → `go (hosted)` → Name `go-hosted`，Blob store 默认。然后编辑 `go-group`，把 `go-hosted` 加到成员列表**最前面**（group 按成员顺序查找）。

**发布侧**：hosted 不会自动去 GitLab 拉代码，需要一条发版流水线做"打包 + PUT"。zip 内顶层目录名必须是 `<模块路径>@<版本>`：

```bash
MODULE=gitlab.com/SeaYang2/go-mod-lib
VERSION=v1.2.0
mkdir -p "${MODULE}@${VERSION}"
cp -r go.mod go.sum *.go "${MODULE}@${VERSION}/"
zip -qr "${VERSION}.zip" "${MODULE}@${VERSION}"

curl -u <有写权限的账号> -X PUT \
  "http://192.168.10.134:8081/repository/go-hosted/${VERSION}.zip" \
  --upload-file "${VERSION}.zip"
```

`.info` / `.mod` 由 Nexus 自动生成，只传 zip。

**消费侧的硬约束**：`GOPRIVATE=gitlab.com/SeaYang2/*` 会让该路径**完全绕过 group**，hosted 里的同名模块也会被跳过。要走 hosted 的模块必须**不放进 `GOPRIVATE`**（只设 `GONOSUMDB`）。同一前缀下"直连"和"hosted"二选一，按前缀分流。另：hosted 不支持 `@branch` / `@commit`，版本传上去不可覆盖。

hosted 的定位是"源码需管控、但库要对全公司可用"的场景（如授权算法、安全组件），不是默认选项。

---

## 附录 B：实测记录

本文结论以下面的核对为依据（本地 Go 1.26.4 darwin/arm64，2026-12-08）。

### B.1 Go 工具链行为

| 核对项 | 方法 | 结果 |
| --- | --- | --- |
| 模块缓存命中后是否访问远端 | `file://` 代理下载后把代理目录移走，再跑 `go mod download` + `go build` | 全部成功，无 git 命令、无网络请求 |
| `go mod download` 在 go.sum 缺失时 | 删 go.sum 后 `go mod download` | **exit 0，go.sum 被自动创建** |
| `go build` 在 go.sum 缺失时 | 同上后 `go build` | exit 1，`missing go.sum entry` |
| go.sum hash 被改 | 篡改一行后 `go build` | exit 1，`SECURITY ERROR ... checksum mismatch` |
| `go mod tidy -diff` 可用性 | `go help mod tidy` | Go 1.23+；不一致时打印 diff 并非零退出，不改文件 |
| `tidy -diff` 在冷缓存下是否访问模块源 | 设 `GOPRIVATE` 后观察 | **会**（要解析全部依赖）；命中 `GOPRIVATE` 的模块走 direct，不经 GOPROXY |
| `.netrc` 权限是否被 go 检查 | 读 `cmd/go/internal/auth/netrc.go` | 不检查（只有 `os.ReadFile`），但建议 0600 |
| 凭证只在 https 下附加 | 读 `cmd/go/internal/web/http.go` | `if url.Scheme == "https" { auth.AddCredentials(...) }` |
| 发现请求由 go 发、不经 git | 读 `cmd/go/internal/vcs/vcs.go`；实验中 `insteadOf` 对发现请求无效 | 确认 |
| 无 `.netrc` 时根命名空间能否纯 ssh 拉取 | `GOAUTH=off GOPROXY=off`、`insteadOf` 生效、空 `GOMODCACHE`，`go get gitlab.com/SeaYang2/go-mod-lib@v0.0.2` | **成功**：两段路径猜中真实仓库，问路被跳过 |
| 无 `.netrc` 时 subgroup 能否纯 ssh 拉取 | 同上，`go get gitlab.com/go-libs2/shared/textutil@v0.0.1` | **失败**：`git ls-remote https://gitlab.com/go-libs2/shared.git`，猜到 subgroup 根（与 B.2 第 2 行一致） |
| 已解压模块目录权限 | 下载后 `ls -ld` | 目录 0555、文件 0444（只读）；清理前须 `chmod -R u+w` |
| GOMODCACHE 默认位置 | `go env GOMODCACHE` | `/Users/<u>/go/pkg/mod` = `$GOPATH/pkg/mod`；官方 `golang` 镜像 `GOPATH=/go` → `/go/pkg/mod`，与挂载点一致 |
| 缓存目录结构 | 下载后 `tree` | `cache/download/<模块>/@v/{.info,.mod,.zip,.ziphash,list}` + `cache/vcs/`，与 6.9.3 一致 |

### B.2 GitLab 发现请求

对同一个仓库分别发**匿名**和**带 token** 的 `?go-get=1` 请求，比较返回的 `go-import`：

| 模块路径 | 匿名请求 | 带 token 请求 |
| --- | --- | --- |
| `gitlab.com/SeaYang2/go-mod-lib`（用户命名空间，Public） | 200，`go-import` 指向正确的仓库根 | 200，同上 |
| `gitlab.com/go-libs2/shared/textutil`（多层 subgroup，Private） | 200，但 `go-import` 指向 **`go-libs2/shared.git`（subgroup 根，错误）** | 200，指向 `go-libs2/shared/textutil.git`（正确） |
| `gitlab.com/SeaYang2/not-exist-xyz`（不存在） | 200，仍返回 `go-import`（GitLab 不泄露存在性，真正失败发生在 git clone 阶段） | — |

第 2 行就是 3.4 节"私有 subgroup 必须带 token 问路"的直接证据：同一个仓库、同一个 URL，只差一个 `Authorization` 头，GitLab 给出的仓库根就从错变对。

### B.3 git 的 netrc 支持

| 核对项 | 方法 | 结果 |
| --- | --- | --- |
| git 内置 credential helper 有没有 netrc | `git help -a \| grep credential-` | 只有 `cache` / `store`，**没有** netrc |
| `store --file` 能否读 netrc 格式 | 用 netrc 格式文件喂 `git credential fill` | 不能（格式不兼容） |
| git 走 https 时是否读 `~/.netrc` | 查 git 源码 `http.c` | **是**：`curl_easy_setopt(result, CURLOPT_NETRC, CURL_NETRC_OPTIONAL)` |
| `insteadOf` 是否真的让 git 走 ssh | `GIT_TRACE=1 git ls-remote https://gitlab.com/...` | 是，实际执行 `ssh git@gitlab.com git-upload-pack` |

### B.4 脚本的分支验证

把第七节脚本中的 `{{inputs.parameters.*}}` 替换为实值后直接执行（私有模块用本地 `file://` 代理模拟，`GOPRIVATE` 在测试里临时换成 `GONOSUMDB` 以便代理可用；生产脚本保持 `GOPRIVATE`）：

| 用例 | 预期 | 实际 |
| --- | --- | --- |
| go.sum 正常，冷缓存 | 0；`.netrc` 600 | ✅ |
| **热缓存且代理目录被移走** | 0（不访问远端） | ✅ |
| `.netrc` 的 machine 与 GOPRIVATE host 不一致 | 100，指出缺哪个 machine | ✅ |
| Secret 里没有 netrc 文件 | 100，提示检查 Secret 与 key 名 | ✅ |
| go.sum 缺失，`verify-sum=true` | 100 + diff | ✅ |
| go.sum hash 篡改，`verify-sum=true` | 100 + `SECURITY ERROR` | ✅ |
| go.sum 缺失，`verify-sum=false` | 0，**go.sum 被静默生成**（这就是 6.7 要拦的缺口） | ✅ |
| 镜像无 git | 100 | ✅ |
| 构建目录无 go.mod | 100 | ✅ |
| `build-go-private-patterns=""` | 0，跳过凭据装载并 warn | ✅ |

### B.5 Nexus

| 核对项 | 方法 | 结果 |
| --- | --- | --- |
| 3.80 的 Go 仓库类型 | `GET /service/rest/swagger.json` 筛 `/v1/repositories/go/*` | 只有 `go/group` 和 `go/proxy`，**没有 `go/hosted` |
| 3.93 新增内容 | Sonatype 3.93.0–3.93.4 Release Notes | `go (hosted)` + `go (group)`；3.93.4（2026-11-18）含 Java4Shell 缓解 |
| 升级门槛 | Nexus Repository Upgrade Paths 官方页 | ≥3.81 Jetty 12；≥3.85 需重建搜索；≥3.87 内置 Java 21；≥3.99 需 Java 25 |
| hosted 上传协议 | Sonatype Go CLI Usage | `PUT /repository/<go-hosted>/<版本>.zip`，zip 顶层目录 `<模块路径>@<版本>` |

---

## 参考资料

- Go Modules Reference：https://go.dev/ref/mod（GOPROXY / GOPRIVATE / GONOSUMDB / GOAUTH / GOVCS 语义）
- `go help private`、`go help goauth`、`go help mod tidy`（本机 Go 1.26.4）
- GitLab Docs — Use a project as a Go package：https://docs.gitlab.com/user/project/use_project_as_go_package/（私有 subgroup 发现失败、`.git` 后缀 workaround）
- Sonatype Nexus Repository Upgrade Paths：https://help.sonatype.com/en/nexus-repository-upgrade-paths.html
- Sonatype Nexus Repository 3.93.0 Release Notes：https://help.sonatype.com/en/sonatype-nexus-repository-3-93-0-release-notes.html
- Sonatype Go CLI Usage：https://help.sonatype.com/en/go-cli-usage.html
- Sonatype Create a Go Repository：https://help.sonatype.com/en/create-a-go-repository.html
- git 源码 `http.c`（`CURLOPT_NETRC`）：https://github.com/git/git/blob/master/http.c
- 本仓库：[go-build设计](./go-build设计.md)、[git-sync设计](../代码/git-sync设计.md)、[自定义镜像构建与推送指南](./自定义镜像构建与推送指南.md)、[nexus3搭建](../../环境搭建/制品仓库/nexus3搭建.md)
