# maven-deploy 任务模板设计

> 目标清单：`basetasktemplate/build/maven-deploy.yaml`（本文第八节为完整内容）
> 依赖资源：`config/maven-settings-configmap.yaml`（第七节，新增 `<servers>`）、`config/nexus-config.yaml`（第七节，新增）
> 构建镜像：复用 `maven-ci:3.9.9-temurin-{8,17}`（与 maven-build 同镜像，零新增）
> 流水线编排：见 [java-maven-sdk-deploy-pipeline 设计](../流水线模板/java-maven-sdk-deploy-pipeline设计.md)

---

## 一、定位与上下游

`maven-deploy` 是 Java SDK 的**发布底座**：在上游 git-sync 同步到共享 PVC 的源码工作区里，
用 Maven 执行 `deploy`，把构件按**原始 Maven 坐标**（groupId / artifactId / version）推送到
nexus3 的 maven 仓库，供其他项目以 `<dependency>` 引用。

```
git-sync ──► maven-deploy ──► nexus3 ──► 其他项目 pom <dependency> 引用
 （已有）      （本文）          maven-releases （release，不可覆盖）
                               maven-snapshots（SNAPSHOT，可覆盖）
```

与 maven-build 的分工：maven-build 面向**应用**（产出可执行 jar → 打镜像部署，坐标被 revision
重命名覆盖）；maven-deploy 面向** SDK**（构件必须保留原始坐标 + pom + checksum，才能被依赖解析）。
两条车道互不替代。

## 二、设计目标

| # | 目标 | 说明 |
|---|---|---|
| 1 | **构件保留原始坐标发布** | 不重命名、不归档到 target；`mvn deploy` 产出的 jar / pom / checksum 原样进 maven 仓 |
| 2 | **版本自动路由仓库** | `-SNAPSHOT` → maven-snapshots；否则 → maven-releases。业务 pom **零侵入**（不要求写 `<distributionManagement>`） |
| 3 | **发布范围由两个路径的关系决定，不设模式参数** | 两个路径指向同一目录 = 整树（所选目录整棵 pom 树）；不同 = 单模块（`-pl` 挑模块，可选 `-am` 连带上游） |
| 4 | **失败必须可见，且不留半份** | 全程不用 `-fn`；`-fae` + `deployAtEnd` 成对使用 |
| 5 | **对存量项目零改造** | 不改 pom、不要求 CI Friendly 版本；参数即意图 |
| 6 | **可独立测试** | 支持 `argo submit --from workflowtemplate/maven-deploy` 单独验收 |

## 三、整体架构

```mermaid
flowchart LR
    subgraph PVC["共享 PVC（nfs-pvc）"]
        WS["workspace/&lt;run&gt;/git<br/>（git-sync 产出）"]
        CACHE["maven-repository/<br/>（全局依赖缓存）"]
    end

    subgraph POD["maven-deploy 任务 Pod"]
        direction TB
        SCRIPT["script: bash"] --> MVN["mvn clean deploy"]
        SETTINGS["/root/.m2/settings.xml<br/>mirror → maven-public<br/>servers → 凭证"]
    end

    subgraph NEXUS["nexus3（192.168.10.134:8081）"]
        PUB["maven-public<br/>（group，拉依赖）"]
        REL["maven-releases<br/>（hosted，Disable Redeploy）"]
        SNAP["maven-snapshots<br/>（hosted，Allow Redeploy）"]
    end

    CM["ConfigMap<br/>maven-settings-configmap"] -- "挂载" --> SETTINGS
    WS -- "读源码" --> MVN
    MVN -- "读写依赖缓存" --> CACHE
    MVN -- "① 拉依赖/插件（匿名）" --> PUB
    MVN -- "② PUT 构件（Basic 认证）" --> REL
    MVN -- "② PUT 构件（Basic 认证）" --> SNAP
    PUB -. "聚合" .-> REL
    PUB -. "聚合" .-> SNAP
```

一次 `mvn deploy` 对 nexus3 发起两类请求，走**不同的仓库与认证**：

| 请求 | 目标仓库 | 认证 | 由谁决定 |
|---|---|---|---|
| 下载依赖 / 插件 / 父 pom | maven-public（group） | 匿名可读 | settings.xml `<mirror>`（mirrorOf=*） |
| 上传构件（PUT） | maven-releases / maven-snapshots | `<server>` 的 Basic 认证 | `-Dalt*DeploymentRepository` 的 `id` 与 settings.xml `<server id>` 配对 |

> **mirror 不会劫持上传**：`<mirror>` 只作用于依赖解析；deploy-plugin 把构件直接 PUT 到 alt 参数
> 给出的 URL。但 `<server id>` 必须与 alt 参数里的 repository id **严格一致**，否则 401。

## 四、参数设计

### 4.1 入参（6 个）

两个路径入参由前端 git 树选目录产出，用户不手填。平台约定（settings 路径、nexus 地址、仓库名）不做成入参，见 4.3。

| 参数 | 默认值 | 说明 |
|---|---|---|
| `build-workspace-path` | — | 工作区根目录（上游 git-sync 的同名出参，直接透传），即代码仓库根目录 |
| `deploy-context-path` | `.` | **mvn 在哪执行**（Reactor 根）。相对工作区根的路径，**前端 git 树选目录产出**（`.`、`./proj-a`…）。兼容选到 `pom.xml`（取所在目录） |
| `deploy-module-path` | `.` | **发哪个目录**。同样相对工作区根、git 树选目录产出（`./proj-a/api`）。**与 context-path 指向同一目录 = 整树**（不加 `-pl`）；否则 = 单模块，模板换算成相对执行目录的 `-pl` 路径。两个默认 `.` 组合 = 仓库根整树。详见 4.4 |
| `deploy-with-dependencies` | `false` | 两个路径**不同**（单模块）时生效：追加 `-am`，连带 Reactor 内上游模块（依赖 + 继承链）。两个路径指向同一目录（整树）时忽略并 warn |
| `build-maven-image` | `192.168.10.134:8082/maven-ci:3.9.9-temurin-17` | 构建镜像（与 maven-build 同名入参、同一镜像，换 tag 切 JDK） |
| `deploy-append-args` | `''` | 追加到 mvn 命令尾部的参数（逃生舱：`-P release`、`-Dmaven.javadoc.skip=true` 等；受黑名单约束） |

### 4.2 出参（3 个）

| 输出 | 内容 | 消费方 |
|---|---|---|
| `deploy-artifact-ids` | 已发布坐标清单 `groupId:artifactId:version`，逗号分隔，顺序 = deploy 日志里 `Uploaded to` 行首次出现的顺序（由 Maven 调度决定，整树与 `-am` 时可能不同，不保证等于 `<modules>` 书写顺序） | 流水线日志 / 后续回传 |
| `deploy-artifact-count` | 已发布坐标个数 | 验收 |
| `deploy-target-repo` | 本次实际写入的仓库名（`maven-releases` / `maven-snapshots`；多模块版本混用时为逗号分隔） | 验收 |

> 一个 pom 树发 N 个模块 = N 组坐标，不存在"整仓打成一个包"。

### 4.3 不做成入参的平台约定

```mermaid
flowchart LR
    subgraph CALLER["流水线 / argo submit"]
        P["6 个入参<br/>workspace · context-path · module-path<br/>with-dep · image · append-args"]
    end

    subgraph CM["ConfigMap（平台级配置）"]
        NXC["nexus-config<br/>NEXUS_MAVEN_URL"]
        MSC["maven-settings-configmap<br/>settings.xml（mirror + servers）"]
        LOG["log-config<br/>LOG_SH"]
    end

    subgraph TPL["maven-deploy 模板"]
        direction TB
        ENV["envFrom"] --> SC["脚本"]
        MNT["volumeMount<br/>/root/.m2/settings.xml"] --> SC
        SC --> CMD["mvn clean deploy<br/>-Dalt…=${repo}::${NEXUS_MAVEN_URL}/${repo}/"]
    end

    P --> TPL
    NXC -- "环境变量" --> ENV
    LOG -- "环境变量" --> ENV
    MSC -- "subPath 单文件" --> MNT

    CMD --> NX["nexus3<br/>maven-releases / maven-snapshots"]

```

三类配置各管一件事，互不重叠：

| 约定 | 来源 | 为什么不做成入参 |
|---|---|---|
| settings.xml 路径 | `/root/.m2/settings.xml` | 全仓库 Maven 任务统一挂载点。maven-build 虽有 `maven-settings-path` 入参，但从没有改过默认值；本模板不再暴露同名入参，少一个与实际无关的配置项，黑名单也少一个 `-s` 覆盖面 |
| nexus3 maven 根地址 | ConfigMap `nexus-config` 的 `NEXUS_MAVEN_URL`，经 `envFrom` 注入为环境变量 | 平台级配置，不是用户选择。与 `pipeline-server-config`（后端地址）同一模式：任务模板读 `$NEXUS_MAVEN_URL`，调用方无需感知 |
| release 仓库名 / `<server id>` | `maven-releases` | 必须与 settings.xml `<server id>` 严格配对，否则 401；做成入参等于多一个"改了入参忘改 ConfigMap"的失误面 |
| snapshot 仓库名 / `<server id>` | `maven-snapshots` | 同上 |

仓库名与 server id 的配对关系由**模板与 ConfigMap 两份清单共同约定**，见第七节、第八节。

> 为什么不把 nexus 地址放进 `maven-settings-configmap`：那个 ConfigMap 只有一个 key `settings.xml`，且以
> `items: [key: settings.xml]` 单文件挂载到 `/root/.m2/`；`envFrom` 会把**所有** key 注入成环境变量，
> 把一整份 XML 注进环境既无意义也有长度风险。独立一个 `nexus-config` 更干净，后续 push-raw / push-image
> 模板里硬编码的 nexus 地址也可以迁到同一处。

### 4.4 从"用户选的两个目录"到 mvn 命令

前端以 git 树展示仓库目录，用户**选两个目录**（不是手填）：

| 入参 | 用户选的是 | 典型取值 |
|---|---|---|
| `deploy-context-path` | mvn 在哪执行（Reactor 根） | `.`、`./proj-a`、`./cases/layout-f/parent` |
| `deploy-module-path` | 发哪个模块 | `.`、`./proj-a/api`、`./cases/layout-f/parent/bom` |

两个值**都是相对工作区根**的路径。**整树的唯一判定：两个路径指向同一个目录**——`.` 没有任何特殊语义，
它只是"被选中的目录恰好是仓库根"。模板按下面规则变成命令：

```mermaid
flowchart TD
    A["ctx_raw = ./proj-a<br/>mod_raw = ./proj-a/api"] --> B["规范化：cd 进去取 pwd -P<br/>（./ 、// 、尾部 / 、x/../y 全部消掉）"]
    B --> C{"两个物理路径<br/>相同?"}
    C -- "相同" --> D["整树：不加 -pl<br/>发布 ctx 的 pom + 全部子模块"]
    C -- "不同" --> E{"mod 在 ctx 之下?<br/>(以 ctx/ 为前缀)"}
    E -- "否" --> F["exit 100<br/>模块不在执行目录之下，无法换算 -pl"]
    E -- "是" --> G["rel = mod 去掉 ctx/ 前缀<br/>-pl ./rel  [-am]"]
    D --> Z["cd ctx && mvn clean deploy ..."]
    G --> Z

```

```bash
ctx_dir=$(cd "$workspace/$ctx" && pwd -P)     # ./proj-a  → /work/proj-a
mod_dir=$(cd "$workspace/$mod" && pwd -P)     # ./proj-a/api → /work/proj-a/api
[ "$ctx_dir" = "$mod_dir" ]  → 整树（不加 -pl）
rel="${mod_dir#"$ctx_dir"/}"  → api          → -pl ./api
```

**为什么必须规范化后再比较，不能比字符串**：

```
./proj-a/moduleA  ==  proj-a/moduleA      ?  字符串不等，目录相同
proj-a//moduleA   ==  proj-a/moduleA      ?  字符串不等，目录相同
proj-a/api/../api ==  proj-a/api          ?  字符串不等，目录相同（实测：判为整树 ✓）
proj-a/api/../core 在 proj-a/api 之下？   字符串前缀匹配会说"是"（以 proj-a/api 开头），
                                           规范化后是 proj-a/core → 不在 → 正确拒绝
```

最后一条是最危险的：字符串前缀判断会把 `../` 逃逸出执行目录的路径放过去，Maven 再报
`Could not find the selected project`，用户看不懂。规范化后直接在配置期拒绝。

**`.` 为什么不能拼成 `-pl .`**（实测，Maven 3.9.9，`layout-f/parent`）：

```
mvn validate          → { parent, core, sdk-a, sdk-b, bom }   整树 5 个
mvn validate -pl .    → { parent }                            只有根模块自己
```

`-pl .` 的语义是"只挑根模块这一个项目"。整树必须**不加 `-pl`**，这也是为什么整树的判定靠"两个目录相同"而不是 `-pl` 的有无。

两个参数的常见组合：

| 场景 | context-path | module-path | 命令 |
|---|---|---|---|
| 独立 SDK 仓整仓发版 | `.` | `.` | `mvn clean deploy` |
| monorepo 挑一个 SDK 发 | `.` | `./order/order-facade` | `-pl ./order/order-facade -am` |
| 仓库根无 pom，发某项目整树 | `./proj-a` | `./proj-a` | `cd proj-a && mvn clean deploy` |
| 仓库根无 pom，发项目里一个模块 | `./proj-a` | `./proj-a/api` | `cd proj-a && mvn clean deploy -pl ./api -am` |
| 只发 BOM / parent pom | `./cases/layout-f/parent` | `./cases/layout-f/parent/bom` | `-pl ./bom` |

## 五、核心流程

### 5.0 先定义清楚："工作区根"是什么，"Reactor 根"是什么

| 概念 | 定义 | 由谁决定 |
|---|---|---|
| **工作区根** | `build-workspace-path` 指向的目录 = git-sync 把整个仓库 rsync 出来的那个目录 = **代码仓库根目录** | git 概念，固定 |
| **Reactor 根** | 执行 `mvn` 的那个目录的 pom，它 `<modules>` 递归展开出的项目集合就是本次构建范围 | Maven 概念，**取决于你在哪执行** |

工作区根**不一定有 pom.xml**——仓库下平铺多个独立多模块项目、每个项目目录才有 pom 的布局很常见。
所以 **Reactor 根 ≠ 工作区根**，模板必须知道"mvn 该在哪执行"。

**本设计的答案：由用户通过 `deploy-context-path` 显式指定，模板不做任何推断。**

```
cd <build-workspace-path>/<deploy-context-path>
mvn clean deploy [-pl ./<module 相对 context 的路径> [-am]] ...
```

两个入参都是相对工作区根的路径，模板负责规范化与 `-pl` 换算（见 4.4）。与 maven-build 的
`build-context-path` / `build-module-path` 语义对齐（一个决定在哪执行，一个决定挑哪个），前缀换成 `deploy-`。

### 5.1 为什么不做"找根"

"找根"= 模板自己推断 Reactor 根在哪。我做了三轮，每一轮都被下一个布局推翻，最终放弃——这不是能力问题，
是**问题本身不该由模板来解**。

#### 第一轮：固定在工作区根 `-pl`

```
cd <工作区根> && mvn deploy -pl <target> -am
```

在 `java-sdk-demo` 的 8 种布局里，只有"根 pom 聚合全部"这一种能过；仓库根没有 pom.xml 时直接
`no POM in this directory`。

#### 第二轮：向上找"最近"或"最大"的真聚合祖先

用 `mvn validate -pl` 让 Maven 自己回答"这个根圈得到目标吗"，取能圈到的祖先。

| 布局 | parent 指向 | 最近根 `-am` | 最大根 `-am` |
|---|---|---|---|
| C（目录 `skip/ → mid/ → leaf`，`skip` 聚合 `mid/leaf`，`mid` 聚合 `leaf`） | leaf → **mid** | `{mid, leaf}` ✅ | `{leaf}` ❌ 丢 mid |
| C2（**目录与 C 完全相同**，只改 `<parent>`） | leaf → **skip** | `{leaf}` ❌ 丢 skip | `{skip, leaf}` ✅ |

**同一棵目录树，parent 指向不同，正确的根相反。** 目录深度看不出 parent 指向谁。

#### 第三轮：parent 链 ⊆ `-am` 集合

从 pom 读 parent 链，要求候选根的 `-am` 集合包含它。这条规则在 8 种布局上全对——但它：

1. 逻辑复杂（读 pom、算集合、比较），脚本第 5 步 ~80 行；
2. **正确性只对"验证过的布局"成立**。G 布局（三层链 + 跳级）已经碰到 Maven 固有边界：没有任何根能同时含目标和 parent，
   只能 warn 让用户补救。下一个没见过的布局呢？谁也说不准；
3. 最致命的失败模式是**静默**：C2 下第二版规则 exit 0、只发 leaf、丢 parent，流水线全绿，下游解析时才炸。

#### 结论

**用户发布自己的 SDK，不可能不知道该在哪个目录执行 mvn。** 让机器去猜一个人尽皆知的事，猜错了还静默发布，
是最坏的取舍。改为强制指定：

| 布局 | `deploy-context-path` | `deploy-module-path` | 实际命令 | 结果 |
|---|---|---|---|---|
| A 仓库根无 pom，多项目平铺 | `proj-a` | `proj-a/api` | `-pl ./api -am` | `{proj-a, core, api}` |
| B 根 pom 聚合全部 | `.` | `proj-a/api` | `-pl ./proj-a/api -am` | `{root, proj-a, core, api}` |
| C 跳级聚合（parent=mid） | `cases/layout-c/skip/mid` | `cases/layout-c/skip/mid/leaf` | `-pl ./leaf -am` | `{mid, leaf}` |
| C2 跳级聚合（parent=skip） | `cases/layout-c2/skip` | `cases/layout-c2/skip/mid/leaf` | `-pl ./mid/leaf -am` | `{skip, leaf}` |
| D 逻辑断链 | `cases/layout-d/noagg/lib` | `cases/layout-d/noagg/lib` | 整树 | `{lib}` |
| E parent 跨树 | `cases/layout-e/a` | `cases/layout-e/a/x` | `-pl ./x -am` | `{x}`（parent 靠私服） |
| F 标准 SDK 仓 | `cases/layout-f/parent` | `cases/layout-f/parent/sdk-a` | `-pl ./sdk-a -am` | `{parent, core, sdk-a}` |
| G 三层链 + 跳级 | `cases/layout-g/parent` | `cases/layout-g/parent/sub/leaf` | `-pl ./sub/leaf -am` | `{leaf}`（Maven 边界） |
| 任意 | X | X（与 context 同一目录） | 整树 | X 目录整棵 pom 树 |

> 两列都是**相对工作区根**的路径（与 4.1、4.4、第八节脚本一致）。`deploy-module-path` 没有任何特殊取值：
> 写 `.` 表示工作区根，只有 context 也是 `.` 时才判为整树，否则因"不在执行目录之下"exit 100。

**每一种都对，零判定逻辑。** 用户填错的典型情况（context 指到没有 pom 的目录、module 不在该 reactor 里）
Maven 会明确报错，模板翻译成人话，见 5.3。

#### 八种布局图示（作为用户填参数的参考）

示例仓库 `java-sdk-demo`（独立仓库，不在 pipeline-manifests 内；每个布局是一个可直接构建的案例，
详细推导见该仓库 `docs/layouts.md`），图例：`├─▶` 聚合（`<modules>`）· `┈┈▶ parent` 继承 · `···> dep` 依赖。

**布局 A：仓库根无 pom.xml，多个独立项目平铺**（最常见的"仓库根 ≠ Reactor 根"场景）

```
java-sdk-demo/                      ← 工作区根，没有 pom.xml
├── proj-a/                         ← Reactor 根 A
│   ├── pom.xml     ├─▶ core, api
│   ├── core/       ┈┈▶ parent = proj-a
│   └── api/        ┈┈▶ parent = proj-a    ···> dep = core
└── proj-b/                         ← Reactor 根 B
    ├── pom.xml     ├─▶ sdk
    └── sdk/        ┈┈▶ parent = proj-b
```

**布局 B：根 pom.xml 聚合全部（标准 monorepo）**

```
cases/layout-b/root/                ← 把这个目录当作工作区根
├── pom.xml         ├─▶ proj-a, proj-b
├── proj-a/         ┈┈▶ parent = root    ├─▶ core, api
│   ├── core/       ┈┈▶ parent = proj-a
│   └── api/        ┈┈▶ parent = proj-a  ···> dep = core
└── proj-b/         ┈┈▶ parent = root    ├─▶ sdk
    └── sdk/        ┈┈▶ parent = proj-b
```

**布局 C：跳级聚合**——`skip` 的 `<modules>` 直接写 `mid/leaf`，跳过 `mid`；`mid` 自己也聚合 `leaf`，且是 `leaf` 的 parent

```
cases/layout-c/skip/
├── pom.xml         ├─▶ mid/leaf        ← 聚合边跳过 mid，直接指向孙目录
└── mid/
    ├── pom.xml     ├─▶ leaf            ← mid 也聚合 leaf
    └── leaf/
        └── pom.xml ┈┈▶ parent = mid    ← leaf 的 parent 是 mid
```

两个合法 Reactor 根，reactor 内容**不同**：

```
cd skip     -pl mid/leaf -am  →  { leaf }           ← mid 不在 skip 的 reactor 里
cd skip/mid -pl leaf     -am  →  { mid, leaf }      ← 完整
```

**布局 C2：跳级聚合 + 隔代继承**——目录结构与 C 完全相同，只把 `leaf` 的 parent 改成 `skip`（祖父）

```
cases/layout-c2/skip/
├── pom.xml         ├─▶ mid/leaf        ← 聚合边跳过 mid（与 C 相同）
└── mid/
    ├── pom.xml     ├─▶ leaf            ← mid 也聚合 leaf（与 C 相同）
    └── leaf/
        └── pom.xml ┈┈▶ parent = skip   ← 【不同】leaf 的 parent 是 skip，不是 mid
                        (relativePath = ../../pom.xml)
```

```
cd skip     -pl mid/leaf -am  →  { skip, leaf }      ← 完整
cd skip/mid -pl leaf     -am  →  { leaf }            ← 丢了 parent skip
```

**C 与 C2 目录结构一模一样，正确的根却相反**——这就是为什么不能用"最近/最大"这类目录启发式，必须按 parent 链判定。

**布局 D：逻辑断链**——有继承边、无聚合边

```
cases/layout-d/noagg/
├── pom.xml         <modules> 为空   ← 有 pom，但不聚合任何模块
└── lib/
    └── pom.xml     ┈┈▶ parent = noagg (relativePath = ../pom.xml)
```

**布局 E：parent 跨树**——`x` 的 parent 在另一棵不被聚合的树里

```
cases/layout-e/
├── a/
│   ├── pom.xml     ├─▶ x
│   └── x/
│       └── pom.xml ┈┈▶ parent = b   (relativePath = ../../b/pom.xml)
└── b/
    └── pom.xml     <modules> 为空   ← b 不聚合 x
```

**布局 F：标准 SDK 仓**——parent 管版本 + core + 两个 sdk + BOM 叶子

```
cases/layout-f/parent/
├── pom.xml         ├─▶ core, sdk-a, sdk-b, bom     <dependencyManagement> 管三个模块的版本
├── core/           ┈┈▶ parent
├── sdk-a/          ┈┈▶ parent    ···> dep = core
├── sdk-b/          ┈┈▶ parent    ···> dep = core
└── bom/            ┈┈▶ parent    packaging=pom，无 <modules>（BOM 叶子）
```

**布局 G：三层 parent 链 + 跳级聚合**——`parent` 跳过 `sub` 直接聚合 `sub/leaf`；`leaf→sub→parent` 三层继承

```
cases/layout-g/parent/
├── pom.xml         ├─▶ sub/leaf        ← 聚合边跳过 sub
└── sub/
    ├── pom.xml     ┈┈▶ parent = parent ← sub 是 leaf 的 parent，但没被 parent 聚合
    └── leaf/
        └── pom.xml ┈┈▶ parent = sub
```

```
cd parent -pl sub/leaf -am  →  { leaf }              ← sub 不在 parent 的 reactor 里
cd sub    -pl leaf          →  Could not find（sub 没聚合 leaf，不是合法根）
```

**没有任何根能同时含 `leaf` 和 `sub`**。`leaf` 能构建（`sub` 经 `relativePath` 从文件系统读到），但 `sub` 不会被发布——
Maven 固有边界，脚本 warn 列出缺失的 `{sub, parent}`。

#### 当前设计的验收：用户选两个目录

用第八节脚本在 `java-sdk-demo` 上完整 deploy（Maven 3.9.9，file:// 模拟 Nexus），取值按前端 git 树产出格式：

| 用例 | `deploy-context-path` | `deploy-module-path` | 范围参数 | exit | 已发布坐标 |
|---|---|---|---|---|---|
| A 整树 | `./proj-a` | `./proj-a` | 不加 `-pl` | 0 | `proj-a, core, api` |
| A 单模块 | `./proj-a` | `./proj-a/api` | `-pl ./api -am` | 0 | `proj-a, core, api` |
| B 整树 | `./cases/layout-b/root` | 同左 | 不加 `-pl` | 0 | 全部 6 个 |
| B 单模块 | `./cases/layout-b/root` | `.../root/proj-a/api` | `-pl ./proj-a/api -am` | 0 | `root, proj-a, core, api` |
| C | `./cases/layout-c/skip/mid` | `.../mid/leaf` | `-pl ./leaf -am` | 0 | `mid, leaf` |
| C2 | `./cases/layout-c2/skip` | `.../skip/mid/leaf` | `-pl ./mid/leaf -am` | 0 | `skip, leaf` |
| D | `./cases/layout-d/noagg/lib` | 同左 | 不加 `-pl` | 0 | `lib` |
| E | `./cases/layout-e/a` | `.../a/x` | `-pl ./x -am` | 0 | `x` |
| F | `./cases/layout-f/parent` | `.../parent/sdk-a` / `.../bom` | `-pl ./sdk-a -am` / `-pl ./bom` | 0 | `parent, core, sdk-a` / `parent, bom` |
| G | `./cases/layout-g/parent` | `.../parent/sub/leaf` | `-pl ./sub/leaf -am` | 0 | `leaf` |
| 无 `./` 前缀 | `proj-a` | `proj-a/api` | `-pl ./api` | 0 | 同 A 单模块 |
| 尾部 `/` | `./proj-a/` | `./proj-a/api/` | `-pl ./api` | 0 | 同 A 单模块 |
| 选到 pom.xml | `./proj-a/pom.xml` | `./proj-a/api/pom.xml` | `-pl ./api` | 0 | 同 A 单模块 |
| `x/../x` 回到自身 | `./proj-a/api` | `./proj-a/api/../api` | 判为整树（规范化生效） | 110 | `api` 自身当根，`core` 不在 reactor → 依赖解析失败（预期） |
| ctx 不存在 | `./nope` | `.` | — | **100** | `mvn 执行目录不存在` |
| ctx=`.` 仓库根无 pom | `.` | `.` | — | **100** | 提示选具体项目目录 |
| module 不存在 | `./proj-a` | `./proj-a/nope` | — | **100** | `模块目录不存在` |
| module 不在 ctx 下 | `./proj-a` | `./proj-b/sdk` | — | **100** | `-pl 无法换算相对路径` |
| `../` 逃逸 | `./proj-a/api` | `./proj-a/api/../core` | — | **100** | 规范化后不在 `api` 下，配置期拒绝 |

#### 附：找根算法的实验记录（历史，说明为什么放弃）

以下是在 `java-sdk-demo` 上对三轮找根算法的实测记录，保留作为"为什么不做找根"的论据。
读的时候注意：这里的"选根""第 ① ② ③ 层""最近根 / 最大根"都是**已删除算法**的概念，不是当前设计。
`Building …` 行 = reactor 内项目。

##### 各布局下找根算法的表现

| 布局 | 目标（相对工作区根） | 算法 1（工作区根 -pl） | 算法 2 落点 | 执行目录 · 范围参数 | `-am` 集合 |
|---|---|---|---|---|---|
| **A** | `proj-a/api` | ❌ `no POM in this directory` | ② | `proj-a/` · `-pl api -am` | `proj-a, core, api` |
| A | `proj-b/sdk` | ❌ | ② | `proj-b/` · `-pl sdk -am` | `proj-b, sdk` |
| **B** | `proj-a/api`（以 `root/` 为工作区根） | ✅ | ① | `root/` · `-pl proj-a/api -am` | `root, proj-a, core, api` |
| B | `cases/layout-b/root/proj-a/api`（以仓库根为工作区根） | ❌ | ② | `root/proj-a/` · `-pl api -am` | `proj-a, core, api` |
| **C** | `cases/layout-c/skip/mid/leaf` | ❌ | ② | `skip/mid/` · `-pl leaf -am` | **`mid, leaf`** |
| C | 同上，若选最大根 `skip` | — | — | `skip/` · `-pl mid/leaf -am` | **`leaf`（丢 mid）** |
| **C2** | `cases/layout-c2/skip/mid/leaf` | ❌ | ② | `skip/` · `-pl mid/leaf -am` | **`skip, leaf`**（parent 链 `{skip}`，与 C 选根相反） |
| **D** | `cases/layout-d/noagg/lib` | ❌ | ③ | `noagg/lib/` · 无 | `lib`（无 `-am`） |
| **E** | `cases/layout-e/a/x` | ❌ | ② | `a/` · `-pl x -am` | `x`（parent 不在 reactor） |
| **F** | `cases/layout-f/parent/sdk-a` | ❌ | ② | `parent/` · `-pl sdk-a -am` | `parent, core, sdk-a` |
| F | `cases/layout-f/parent/bom` | ❌ | ② | `parent/` · `-pl bom -am` | `parent, bom` |
| **G** | `cases/layout-g/parent/sub/leaf` | ❌ | ② | `parent/` · `-pl sub/leaf -am` | `leaf`（parent 链 `{sub,parent}` 缺失，warn） |

结论：

1. **算法 1 只在布局 B 正确**，在 A/C/D/E 五种布局下全部失败——包括最常见的"仓库根无 pom"。不可用。
2. **算法 2 在全部布局下给出了 Maven 允许范围内的最优解**。两个细节值得单独说明：

**细节一：多候选时选哪个根——"最近"和"最大"都是错的，正确判定是"parent 链 ⊆ `-am` 集合"**

布局 C 里 `skip` 和 `skip/mid` 都聚合了 `leaf`，是两个合法的 Reactor 根。第一版规则选"最大根"，实测发现会丢 parent：

| 从哪发起 | `-am` 集合 | 说明 |
|---|---|---|
| `skip`（最大根）`-pl mid/leaf -am` | `leaf` | **丢了 parent `mid`**——跳级边让 `mid` 不在 `skip` 的 reactor 里，`-am` 够不到 |
| `skip/mid`（最近根）`-pl leaf -am` | `mid, leaf` | ✅ 完整 |

于是第二版改成"选最近根"。但 **`leaf` 的 parent 指向谁，目录结构看不出来**——把 leaf 的 parent 改成 `skip`（隔代继承，
目录不变，只改 `<parent>` + `relativePath=../../pom.xml`），结论就反过来：

| leaf 的 parent | 从 `skip/mid`（最近根）`-am` | 从 `skip`（最大根）`-am` |
|---|---|---|
| `= mid`（布局 C） | `{mid, leaf}` ✅ | `{leaf}` ❌ 丢 parent |
| `= skip`（布局 **C2**） | `{leaf}` ❌ **丢 parent** | `{skip, leaf}` ✅ |

**同一棵目录树，parent 指向不同，正确的根正好相反。** 任何基于目录深度的启发式（最近 / 最大 / 第一个命中）
都不可能对两种情况同时正确。

正确的判定只能是：**候选根的 `-am` 集合必须包含目标的全部 parent 链**。

```
parent 链：从目标 pom 的 <parent> 沿 relativePath 向上读（纯文本，无歧义）
对每个通过 validate 的候选根 R：
    set(R) = cd R && mvn validate -pl <rel> -am 的 reactor 项目集合
    若 parent链 ⊆ set(R) → R 合法
合法的根里取 set 最小的（少发无关 pom）
没有合法根 → 取 set 最大的，并 warn 列出缺失的 parent（Maven 固有边界）
```

实测（`java-sdk-demo` 八种布局）：

| 布局 | parent 链 | 候选根的 `-am` 集合 | 判定 |
|---|---|---|---|
| C（parent=mid） | `{mid}` | `skip/mid`→`{mid,leaf}` ✓；`skip`→`{leaf}` ✗ | 选 `skip/mid` |
| **C2**（parent=skip） | `{skip}` | `skip/mid`→`{leaf}` ✗；`skip`→`{skip,leaf}` ✓ | **选 `skip`**（与 C 相反） |
| B（三层链） | `{proj-a, root}` | `proj-a`→`{proj-a,core,api}` ✗ 缺 root；`root`→`{root,proj-a,core,api}` ✓ | 选 `root` |
| **G**（`leaf→sub→parent`，`parent` 跳级聚合 `sub/leaf`） | `{sub, parent}` | 唯一候选 `parent`→`{leaf}` ✗ | 无解 → 最大根 + warn 缺 `{sub, parent}` |

> 布局 B 也被这条规则修正了：旧规则选最近根 `proj-a`，`-am` 集合不含 `root`（api 的祖父）；新规则选 `root`。

**G 是 Maven 的固有边界**：`parent` 跳过了 `sub`，所以 `sub` 不在任何能圈到 `leaf` 的 reactor 里。
`leaf` 的构建能过（`sub` 通过 `relativePath` 从文件系统读到），但 `sub` **不会被发布**。当时的脚本 warn 明示，
补救方式是先把两个路径都选到 `sub` 所在目录、整树发 `sub`。现在这种情况由用户自己决定。

**细节二：Maven 的固有边界——parent 跨树（布局 E）**

`x` 的 parent `B` 在一棵不被 `A` 聚合的树里。任何根都无法在一次 reactor 里同时圈到 `x` 和 `B`：
从 `A` 发起 reactor 只有 `x`；从 `B` 发起圈不到 `x`。这不是算法缺陷，是 pom 结构决定的。
此时发布 `x` 的前提是 **`B` 已存在于私服**，否则 `Non-resolvable parent POM`。

**细节三：原地构建的代价（布局 D）**

布局 D 的 `lib` 未被任何父 pom 聚合，唯一能发它的方式是 `cd lib && mvn deploy`。代价是放弃 `-am`：
`lib` 的 parent / 同仓库依赖全靠 `relativePath` 本地解析或私服已有。实测：`relativePath` 指向本地 pom 时
可解析；置空后必须从私服拿，私服没有即失败。当前设计中这对应两个路径都选到 `./cases/layout-d/noagg/lib`（整树）。

**细节四：跳级聚合的隐蔽现象——构建能过，parent 却不在发布清单里**

对布局 C 整树发 `skip`（两个路径都选到 `skip`）：`cd skip && mvn clean deploy` → exit 0，发出 `{ skip, leaf }`，**没有 `mid`**。
`leaf` 的 parent `mid` 不在 reactor 里，但 Maven 按默认 `relativePath`（`../pom.xml`）在文件系统上读到了 `mid/pom.xml`
（`leaf` 目录恰好就在 `mid/` 下面），于是 parent 被当作**外部坐标**解析——构建通过、`leaf` 发出、`mid` 却没发。
流水线全绿，下游拿不到同版本的 `mid`。这是跳级聚合最危险之处——**也是"让模板猜"最危险的失败模式：静默**。
当前设计中这对应两个路径都选到 `./cases/layout-c/skip`（整树），用户能看到自己选的是 `skip`。

### 5.2 执行流程

```mermaid
flowchart TD
    A([开始]) --> B["环境自检<br/>java -version / mvn -version / settings.xml / NEXUS_MAVEN_URL"]
    B --> D["deploy-append-args 黑名单校验"]
    D --> E["cd build-workspace-path"]
    E --> F["规范化 deploy-context-path<br/>cd 进去取 pwd -P"]
    F --> G{"目录存在且含 pom.xml?"}
    G -- "否" --> X2["exit 100<br/>执行目录不存在 / 不是 maven 工程<br/>提示：仓库根无 pom 时选具体项目目录"]
    G -- "是" --> H["规范化 deploy-module-path"]
    H --> I{"模块目录存在?"}
    I -- "否" --> X3["exit 100<br/>模块目录不存在"]
    I -- "是" --> J{"两个物理路径相同?"}
    J -- "是（整树）" --> M["范围参数 = 空（不加 -pl）<br/>with-dependencies=true 时 warn 忽略"]
    J -- "否（单模块）" --> K{"module 在 context 之下?"}
    K -- "否" --> X5["exit 100<br/>模块不在执行目录之下，-pl 无法换算"]
    K -- "是" --> L["rel = module 去掉 context/ 前缀<br/>范围参数 = -pl ./rel<br/>with-dependencies=true 追加 -am"]
    L --> P
    M --> P["cd context，组装公共参数：<br/>-Dmaven.test.skip=true -Dmaven.install.skip=true<br/>-fae -DdeployAtEnd=true<br/>-DaltSnapshot/ReleaseDeploymentRepository（版本号路由）<br/>-s /root/.m2/settings.xml + deploy-append-args"]
    P --> Q["mvn -B clean deploy <范围参数> <公共参数>"]
    Q --> R{"exit = 0?"}
    R -- "否" --> X4["exit 110<br/>编译/依赖失败 · 401 · release 重复 400<br/>Could not find the selected project → context/module 选错"]
    R -- "是" --> S["解析日志 Uploaded to 行 → GAV 清单<br/>写 3 个出参"]
    S --> T([结束])

    X4 -. "提示" .-> T4["① 看上方 Maven 日志<br/>② Could not find the selected project：模块不在所选执行目录的 reactor 里，context 选到它的祖先目录<br/>③ Non-resolvable parent POM：parent 不在 reactor 内，先整树发 parent 所在目录<br/>④ 401：server id 不一致 · 400：release 已存在"]
```

没有分叉、没有推断：两个目录规范化后比一下、减个前缀，其余全是公共参数。

### 5.3 失败语义（实测矩阵）

在 Maven 3.9.9 / deploy-plugin 3.1.2、含一个编译失败模块的 7 模块 reactor 上实测：

| 命令 | exit | 上传数 | 定性 |
|---|---|---|---|
| `-fn`（容忍坏叶子） | **0** | **9** | 静默半发布：好模块发出、坏模块缺失、流水线全绿 |
| `-fae` 单独 | 1 | 9 | 失败可见，但半发布 |
| **`-fae` + `-DdeployAtEnd=true`（本设计）** | **1** | **0** | 失败可见 + 0 上传 |
| fail-fast + `deployAtEnd` | 1 | 0 | 同上，但坏模块之后的无关模块不再构建 |

两个参数**必须成对**：`deployAtEnd` 负责"失败时不留半份"，`-fae` 负责"无关模块继续构建、退出码正确"。
只加 `deployAtEnd` 不加 `-fae` 也能得到 exit=1（上表第 4 行），但 `-fae` 能让一次运行暴露**所有**坏模块，
而不是修一个、跑一次、再发现下一个。

> release 重复部署的裁决在**服务端**（nexus 的 Deployment policy = Disable Redeploy 返回 400），
> 客户端预检查存在竞态，本设计不做预检，失败即 exit 110 并在提示里引导"升级版本号"。

## 六、关键设计决策

### 6.1 凭证直接写在 settings.xml

Maven 不支持从环境变量读密码，`<servers>` 必须落在一个 settings.xml 文件里。本设计把账号密码
**直接写进 ConfigMap 的 settings.xml**，脚本拿到什么就用什么，零额外操作：不动态生成、不放占位符、
不做 sed 替换。

配置职责一张表：

| 文件 | 内容 | 挂载到 |
|---|---|---|
| `config/maven-settings-configmap.yaml` | `<mirror>`（匿名拉取）+ `<servers>`（上传凭证） | 所有 Maven 任务 Pod 的 `/root/.m2/settings.xml` |

**为什么是 ConfigMap 而不是 Secret**：maven-build（匿名拉取）与 maven-deploy（带凭证上传）两个任务
以**同一挂载点、同一文件名**挂载同一份配置，保持"一份配置、零切换"。ConfigMap 可直接 `kubectl apply`
并在 UI 里审阅，与仓库现有的 `maven-settings-configmap` 形态一致。

**安全边界（如实写明）**：

1. 明文凭证进入 ConfigMap → etcd（base64，非加密），有 `get configmap -o yaml` 权限即可见；
2. 任何能挂载该 ConfigMap 的 Pod 都能读到密码；能在 argo namespace 建 Pod 的人都能挂到自己的 Pod 里；
3. 与仓库现有 `secrets/nexus-credentials.yaml`（文件内明文 admin/admin）用的是**同一账号**；差别在于那个是 Secret 对象、本设计进的是 ConfigMap——ConfigMap 不受 Secret 的 RBAC 管控，暴露面**更大**而不是相等（见上两条）。当前接受这个代价换取"一份配置、零切换"；
4. 生产整改路径：ConfigMap → Secret（挂载方式不变，仍是 subPath 单文件），账号换专用 `deployment`
   账号（仅 releases / snapshots 的 add 权限），密文用 SealedSecrets / External Secrets 管理。

### 6.2 alt 参数格式：`id::url`

deploy-plugin 3.x 文档把 layout 段标注为已移除。**实测 Maven 3.9.9 / deploy-plugin 3.1.2 两种写法都能解析出正确的
id 与 url**，但三段式 `id::default::url` 每个模块都会打一条：

```
[WARNING] Using legacy syntax for alternative repository. Use "maven-releases::http://…" instead.
```

采用插件自己推荐的两段式 `id::url`，日志干净、不依赖已移除的语法。

两个参数的分工：`altSnapshotDeploymentRepository` 只接管 `-SNAPSHOT` 版本，`altReleaseDeploymentRepository`
接管其余版本。实测 release 版本（无 `-SNAPSHOT`）全部进 release 仓、snapshot 仓 0 文件。

### 6.3 退出码

| 码 | 含义 | 典型场景 |
|---|---|---|
| 100 | 用户参数 / 配置错误 | `deploy-append-args` 命中黑名单、工作区不存在、context 目录不存在或无 pom、模块目录不存在、模块不在 context 之下、settings.xml 不存在、`NEXUS_MAVEN_URL` 为空 |
| 110 | 构建或发布失败 | 编译失败、依赖解析失败、401、release 重复部署 400、网络不可达 |

与 maven-build / go-build / git-sync 保持同一套语义。

### 6.4 不做的事

| 不做 | 原因 |
|---|---|
| versions:set 版本覆盖 | 当前无需求；需要时作为独立参数追加，不混进本次 |
| 回传 pipeline-server | 后端 `ArtifactTypeEnum` 只有 RAW / IMAGE，无 MAVEN 类型；强行按 RAW 回传会污染 RAW 列表。待后端加类型后再接 |
| packaging 预检 | `packaging=pom` 无法区分"聚合 pom"与"BOM 叶子"，类型特征推不出发布意图；由用户通过两个路径是否指向同一目录来显式表达（整树 / 单模块） |
| **自动找 Reactor 根** | 详见 5.1：布局五花八门，任何启发式（最大根 / 最近根 / parent 链判定）都只能覆盖"验证过的布局"；猜错时 Maven 可能构建通过但静默丢 parent（流水线全绿）。而**用户本来就知道该在哪执行**——让机器猜一个人尽皆知的事，是最坏的取舍。改为强制用户指定 `deploy-context-path`，模板零算法 |
| release 存在性预检 | 客户端预检有竞态，以服务端裁决为准 |
| sources / javadoc 强制 | 存量项目未必配置了对应插件；需要时经 `deploy-append-args` 或项目自身 profile 开启 |

### 6.5 mirror 必须显式打开 snapshots（踩过的坑）

**现象**：第一次 `-pl ./api -am` 发布成功（api / core / parent 三个都进了 nexus）；第二次**不改代码**、只把
`deploy-with-dependencies` 改成 `false`，失败：

```
[WARNING] The POM for com.example.sdk:proj-a-core:jar:1.0.0-SNAPSHOT is missing, no dependency information available
[ERROR] Could not find artifact com.example.sdk:proj-a-core:jar:1.0.0-SNAPSHOT
```

core 明明已经在 nexus 上，`curl` metadata 也是 200。`mvn -X` 看真相：

```
Resolving artifact com.example.sdk:proj-a-core:jar:1.0.0-SNAPSHOT from
  [nexus-maven-public (http://…/maven-public/, default, releases)]      ← 只有 releases
```

Maven **连请求都没发**，直接判 absent。

**原因**：`<mirror>` 继承被镜像仓库的 `<releases>` / `<snapshots>` enabled 策略。Maven 内置的 `central` 是
`snapshots=false`，而 settings.xml 里原来只写了 `<mirrorOf>*</mirrorOf>` + `<url>`，没覆盖策略，于是 mirror
也变成"只含 releases"的仓库——对 `-SNAPSHOT` 版本不查。

**为什么之前所有验收都没撞上**：
- `-am` 把 core 放进 reactor，走 reactor 内解析，不经过仓库；
- release 版本（无 `-SNAPSHOT`）不受影响；
- 插件全是 release 版本。
只有"**单模块不带 `-am` + 从私服解析 SNAPSHOT 依赖**"这一条路径会暴露——而它恰恰是 `deploy-with-dependencies=false`
的正常用法。

**修复**（`config/maven-settings-configmap.yaml` 0.0.3）：加一个 profile 覆盖 `central` 的策略并激活。

```xml
<profiles>
  <profile>
    <id>nexus-snapshots</id>
    <repositories>
      <repository>
        <id>central</id>
        <url>https://repo.maven.apache.org/maven2</url>   <!-- 会被 * 的 mirror 接管，此 url 不生效 -->
        <releases><enabled>true</enabled></releases>
        <snapshots><enabled>true</enabled></snapshots>
      </repository>
    </repositories>
    <pluginRepositories>…同上…</pluginRepositories>
  </profile>
</profiles>
<activeProfiles><activeProfile>nexus-snapshots</activeProfile></activeProfiles>
```

实测：修复后同一命令，Maven 从 maven-public 拉 `proj-a-core` 的 metadata → 时间戳版本 pom → jar，api 发布成功。
整树 `package` / `deploy` 回归不受影响。这是平台级配置，**maven-build 同样受益**（应用依赖 SNAPSHOT 版 SDK 时
也会撞到同一个问题）。

## 七、前置资源（完整清单）

### 7.1 nexus-config（新增）

文件：`config/nexus-config.yaml`。平台级 nexus 地址，任务模板通过 `envFrom.configMapRef` 注入后直接读环境变量。

```yaml
apiVersion: v1
kind: ConfigMap
metadata:
  name: nexus-config
  namespace: argo
  labels:
    app.kubernetes.io/name: nexus-config
    app.kubernetes.io/version: "0.0.1"
    app.kubernetes.io/part-of: pipeline
data:
  # nexus3 maven 仓库根地址（不含仓库名）。
  # maven-deploy 模板据此拼出 maven-releases / maven-snapshots 的上传地址：
  #   ${NEXUS_MAVEN_URL}/maven-releases/   ${NEXUS_MAVEN_URL}/maven-snapshots/
  # 迁移 nexus 时只改这里（settings.xml 的 mirror 地址需同步修改）。
  NEXUS_MAVEN_URL: "http://192.168.10.134:8081/repository"
```

### 7.2 maven-settings-configmap（修改）

文件：`config/maven-settings-configmap.yaml`。相比现状两处改动：① 新增 `<profiles>` 打开 central 的 snapshots（mirror 继承
被镜像仓库的 enabled 策略，不开的话 maven-public 对 SNAPSHOT 依赖不生效，见 6.5）；② 新增 `<servers>` 段。mirror 不变。

```yaml
apiVersion: v1
kind: ConfigMap
metadata:
  name: maven-settings-configmap
  namespace: argo
  labels:
    app.kubernetes.io/name: maven-settings-configmap
    app.kubernetes.io/version: "0.0.3"
    app.kubernetes.io/part-of: pipeline
data:
  # Maven 任务共用的 settings.xml（maven-build 拉依赖 / maven-deploy 发布构件）：
  # - <mirrors>：依赖源走自建 nexus3 maven-public（group 仓，聚合 central 代理 + releases/snapshots 私有构件）。
  #   原因：集群 Pod 无法解析外网域名（maven.aliyun.com: Name or service not known，出网受限），
  #         nexus3 在内网 IP 上，Pod 直连无 DNS/外网依赖；maven-public 匿名可读（拉取无需认证）。
  #   <mirror> 只作用于依赖解析，不会劫持 mvn deploy 的上传目标。
  # - <profiles>：必须显式打开 central 的 <snapshots>。mirror 继承被镜像仓库的 enabled 策略，
  #   而 Maven 内置 central 是 snapshots=false → mirror 变成"只含 releases"的仓库，
  #   解析 *-SNAPSHOT 依赖时 Maven 连请求都不发，直接 "Could not find artifact …-SNAPSHOT"
  #   （reactor 内 -am 走不到仓库，所以只有"单模块不带 -am、从私服拉 SNAPSHOT 依赖"时才暴露）。
  # - <servers>：mvn deploy 上传构件到 maven-releases / maven-snapshots 的 Basic 认证。
  #   <id> 必须与 maven-deploy 模板 -Dalt*DeploymentRepository=id::url 里的 id 严格一致，否则 401；
  #   模板里写死为 maven-releases / maven-snapshots（平台约定，不做成入参），这里必须同名；上传地址的 host 来自 ConfigMap nexus-config。
  #   ⚠️ 明文凭据进 git 仅适合学习/内网仓库；生产请改 Secret + 专用 deployment 账号 + SealedSecrets 等。
  # - 阿里云源保留为注释备用（构建机等可出网环境用）。
  settings.xml: |
    <?xml version="1.0" encoding="UTF-8"?>
    <settings xmlns="http://maven.apache.org/SETTINGS/1.2.0"
              xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"
              xsi:schemaLocation="http://maven.apache.org/SETTINGS/1.2.0 https://maven.apache.org/xsd/settings-1.2.0.xsd">
      <mirrors>
        <!-- 当前：自建 nexus3（内网直连，集群内可用；匿名拉取） -->
        <mirror>
          <id>nexus-maven-public</id>
          <mirrorOf>*</mirrorOf>
          <name>nexus3 maven-public</name>
          <url>http://192.168.10.134:8081/repository/maven-public/</url>
        </mirror>

        <!-- 备用：阿里云公共代理仓（构建机等可出网环境）
        <mirror>
          <id>aliyun-public</id>
          <mirrorOf>*</mirrorOf>
          <name>Aliyun Public Repository</name>
          <url>https://maven.aliyun.com/repository/public</url>
        </mirror>
        -->
      </mirrors>
      <!-- 打开 central 的 snapshots，使 * 的 mirror（maven-public）对 SNAPSHOT 依赖也生效，见上方说明 -->
      <profiles>
        <profile>
          <id>nexus-snapshots</id>
          <repositories>
            <repository>
              <id>central</id>
              <url>https://repo.maven.apache.org/maven2</url>
              <releases><enabled>true</enabled></releases>
              <snapshots><enabled>true</enabled></snapshots>
            </repository>
          </repositories>
          <pluginRepositories>
            <pluginRepository>
              <id>central</id>
              <url>https://repo.maven.apache.org/maven2</url>
              <releases><enabled>true</enabled></releases>
              <snapshots><enabled>true</enabled></snapshots>
            </pluginRepository>
          </pluginRepositories>
        </profile>
      </profiles>
      <activeProfiles>
        <activeProfile>nexus-snapshots</activeProfile>
      </activeProfiles>
      <servers>
        <!-- 与 maven-deploy 模板的 alt*DeploymentRepository id 一一对应 -->
        <server>
          <id>maven-releases</id>
          <username>admin</username>
          <password>admin</password>
        </server>
        <server>
          <id>maven-snapshots</id>
          <username>admin</username>
          <password>admin</password>
        </server>
      </servers>
    </settings>
```

## 八、完整清单：maven-deploy.yaml

文件：`basetasktemplate/build/maven-deploy.yaml`

```yaml
apiVersion: argoproj.io/v1alpha1
kind: WorkflowTemplate
metadata:
  name: maven-deploy
  namespace: argo
  labels:
    app.kubernetes.io/name: maven-deploy
    app.kubernetes.io/version: "0.0.1"
    app.kubernetes.io/part-of: pipeline
    kubernetes.io/os: linux
  annotations:
    app.kubernetes.io/description: "Java SDK 发布底座：在上游 git-sync 同步的源码上执行 mvn deploy，把构件按原始 Maven 坐标发布到 nexus3 的 maven 仓库（-SNAPSHOT → maven-snapshots，否则 → maven-releases），供其他项目 <dependency> 引用。deploy-context-path 指定 mvn 执行目录，deploy-module-path 指定发布目标：两者指向同一目录即整树发布，否则 -pl 单模块（可选 -am 连带上游）。构建镜像与 maven-build 同源（maven-ci:3.9.9-temurin-{8,17}），换 tag 切 JDK。"
spec:
  workflowMetadata:
    labels:
      app.kubernetes.io/name: maven-deploy
      app.kubernetes.io/part-of: pipeline
  serviceAccountName: argo
  # 拉取私有构建镜像（maven-ci）的凭据（与 maven-build 一致）。
  # 注意：imagePullSecrets 是 WorkflowSpec 级字段，写在 templates[] 里会被 API server 静默剪除。
  # 被 templateRef 调用时不随子模板传播到父 Workflow，由父流水线的 spec.imagePullSecrets 兜底。
  imagePullSecrets:
    - name: nexus-registry-credentials
  entrypoint: entrypoint
  # 声明本模板依赖的卷。父 Workflow 通过 templateRef 调用时需在自身 spec.volumes 声明同名卷。
  volumes:
    # 共享存储 PVC（基于 NFS，搭建见 docs/存储/基于NFS的PV-PVC共享存储搭建.md）
    - name: shared-data
      persistentVolumeClaim:
        claimName: nfs-pvc
    # Maven 私服配置（settings.xml 见 config/maven-settings-configmap.yaml，含上传凭证 <servers>）
    - name: maven-settings
      configMap:
        name: maven-settings-configmap
        items:
          - key: settings.xml
            path: settings.xml
  templates:
    - name: entrypoint
      activeDeadlineSeconds: 1800
      nodeSelector:
        kubernetes.io/os: linux
      inputs:
        parameters:
          - name: build-workspace-path
            description: "工作区根目录（上游 git-sync 的同名出参，直接透传）；deploy-context-path / deploy-module-path 都相对此目录解析"
          - name: deploy-context-path
            default: "."
            description: "mvn 的执行目录（Reactor 根），相对工作区根，由前端 git 树选目录产出（如 .、./proj-a）。仓库根无 pom.xml 时选具体项目目录。模板不做找根；兼容直接选 pom.xml（取所在目录）。默认 . 即仓库根"
          - name: deploy-module-path
            default: "."
            description: "发哪个目录，同样相对工作区根、由 git 树选目录产出（如 ./proj-a/api）。两个路径指向同一目录 = 整树发布（不加 -pl）；不同 = 单模块，模板自动换算成相对执行目录的 -pl 路径。判定基于规范化后的物理路径，与写法无关"
          - name: deploy-with-dependencies
            default: "false"
            description: "两个路径不同（单模块）时生效：true 时追加 -am，连带 Reactor 内上游模块（依赖 + 继承链）。两个路径指向同一目录（整树）时忽略"
          - name: build-maven-image
            default: "192.168.10.134:8082/maven-ci:3.9.9-temurin-17"
            description: "构建容器镜像（内含 JDK+Maven），与 maven-build 同名入参。jdk8 项目换 192.168.10.134:8082/maven-ci:3.9.9-temurin-8"
          - name: deploy-append-args
            default: ""
            description: "追加到 mvn 命令尾部的参数（逃生舱），如 -P release、-Dmaven.javadoc.skip=true；会被黑名单校验，禁止覆盖 -s/-f/-pl 等"
      outputs:
        parameters:
          - name: deploy-artifact-ids
            valueFrom:
              path: /tmp/deploy-artifact-ids
          - name: deploy-artifact-count
            valueFrom:
              path: /tmp/deploy-artifact-count
          - name: deploy-target-repo
            valueFrom:
              path: /tmp/deploy-target-repo
      script:
        resources:
          requests:
            cpu: "0.5"
            memory: "1Gi"
          limits:
            cpu: "2"
            memory: "4Gi"
        volumeMounts:
          # 共享存储：读上游 git-sync 的源码。
          - mountPath: /shared-data/
            name: shared-data
          # Maven 私服配置：单文件挂载（subPath），不遮盖 /root/.m2 目录本身。
          - mountPath: /root/.m2/settings.xml
            subPath: settings.xml
            name: maven-settings
          # 依赖缓存：与 maven-build 共用 PVC 上的本地仓库，二次构建大幅提速。
          - mountPath: /root/.m2/repository
            subPath: maven-repository
            name: shared-data
        envFrom:
          # 统一日志函数库（LOG_SH：颜色 + 时间戳），脚本开头 eval "$LOG_SH" 后即可用 info/warn/error
          - configMapRef:
              name: log-config
          # nexus3 maven 根地址 NEXUS_MAVEN_URL（平台级配置，与 pipeline-server-config 同一模式）
          - configMapRef:
              name: nexus-config
        env:
          # 镜像内已预置 tzdata 并写入 /etc/localtime（Asia/Shanghai）
          - name: TZ
            value: Asia/Shanghai
        image: "{{inputs.parameters.build-maven-image}}"
        imagePullPolicy: IfNotPresent
        command: [ bash ]
        source: |
          set -euo pipefail

          # ---------- 日志函数（来自 ConfigMap log-config，含时间戳/颜色）----------
          eval "$LOG_SH"

          # ---------- 错误码（集中定义，语义与 maven-build / go-build / git-sync 一致）----------
          readonly EXIT_USER_ERROR=100       # 用户参数/配置错误
          readonly EXIT_BUILD_ERROR=110      # 构建或发布失败

          # ---------- 入参 -> shell 变量 ----------
          workspace="{{inputs.parameters.build-workspace-path}}"
          ctx="{{inputs.parameters.deploy-context-path}}"
          module="{{inputs.parameters.deploy-module-path}}"
          with_dep="{{inputs.parameters.deploy-with-dependencies}}"
          append_args="{{inputs.parameters.deploy-append-args}}"

          # ---------- 平台约定（不做成入参，见设计文档 4.3）----------
          readonly settings="/root/.m2/settings.xml"     # ConfigMap subPath 挂载点
          readonly releases_repo="maven-releases"        # 必须与 settings.xml <server id> 同名
          readonly snapshots_repo="maven-snapshots"      # 同上

          # 清理上次可能残留的出参文件（正常每次运行都是新容器，这里只是防御）
          rm -f /tmp/deploy-artifact-ids /tmp/deploy-artifact-count /tmp/deploy-target-repo /tmp/deploy.log

          # ---------- 解析器：deploy 日志 "Uploaded to" 行 → GAV 清单（第 7 步使用）----------
          # 实测依据：deployAtEnd=true 下失败时 Uploaded 行为 0；版本取 <artifactId>/<version>/<file> 的目录段
          cat > /tmp/parse-uploaded.awk <<'AWK'
          /^\[INFO\] Uploaded to / {
              line=$0; sub(/^\[INFO\] Uploaded to /, "", line)
              p=index(line, ": "); repo=substr(line,1,p-1); url=substr(line,p+2)
              sub(/ \(.*$/, "", url)
              sub(/^file:\/\/\//, "", url); sub(/^https?:\/\/[^\/]+\//, "", url)
              n=split(url, s, "/")
              if (n < 4) next
              fname=s[n]; version=s[n-1]; aid=s[n-2]
              if (fname ~ /^maven-metadata/) next
              start=1
              for (i=1;i<=n-3;i++) if (s[i]=="repository") start=i+2
              gid=""
              for (i=start;i<=n-3;i++) gid=(gid==""?s[i]:gid"."s[i])
              gav=gid":"aid":"version
              if (!(gav in seen)) { seen[gav]=1; order[++cnt]=gav"@"repo }
          }
          END { out=""; for(i=1;i<=cnt;i++) out=(out==""?order[i]:out","order[i]); print out }
          AWK

          # ---------- 0. 环境自检 ----------
          java -version
          mvn -version
          if [ ! -f "$settings" ]; then
            error "settings.xml 不存在: $settings（请检查 ConfigMap maven-settings-configmap 与卷挂载）"
            exit "$EXIT_USER_ERROR"
          fi
          if [ -z "${NEXUS_MAVEN_URL:-}" ]; then
            error "NEXUS_MAVEN_URL 为空，请检查 ConfigMap nexus-config 与 envFrom 注入"
            exit "$EXIT_USER_ERROR"
          fi

          # ---------- 1. 参数校验 ----------
          # 逃生舱黑名单：这些参数会覆盖模板逻辑（settings / pom 文件 / reactor 范围 / 本地仓库 / 发布目标 / 失败语义）。
          # -P（profile）不在黑名单里：它是逃生舱的合法用途（4.1 示例 -P release），不影响模板逻辑。
          # 注意：grep -E 是 POSIX ERE，没有 (?…) 前瞻——"-P?!?" 会被当成"-P 可选 + - 可选"（匹配空串），
          #       导致任何 append-args 都被拦。不要写这类"看起来像前瞻"的表达式。
          # $append_args 故意不加引号：先按空白分词，每个 token 单独成行再匹配 ^，
          #       这样黑名单项无论出现在第几个位置都能命中（加引号则只会检查首个 token）。
          if printf '%s\n' $append_args | grep -qE '^(-s|-f|-pl|-pl:|-am|-amd|-rf|-Dmaven\.repo\.local=|-Dalt(Snapshot|Release)?DeploymentRepository|-DdeployAtEnd|-Dmaven\.deploy\.skip|-Dmaven\.test\.skip|-DskipTests|-fae|-fn|--fail-at-end|--fail-never|--projects)'; then
            error "deploy-append-args 含不允许覆盖的参数（-s/-f/-pl/-am/-rf/-Dmaven.repo.local/-Dalt*DeploymentRepository/-DdeployAtEnd/-Dmaven.deploy.skip 等）: $append_args"
            exit "$EXIT_USER_ERROR"
          fi

          # ---------- 2. 进入工作区 ----------
          if ! cd "$workspace"; then
            error "工作区目录不存在: $workspace（请确认上游 git-sync 是否成功）"
            exit "$EXIT_USER_ERROR"
          fi
          info "工作区根目录: $(pwd)"

          # ---------- 3. 把用户选的两个目录变成 mvn 的执行目录 + 范围参数 ----------
          # 两个入参都是【相对工作区根】的路径（前端 git 树上选目录产出：.、./proj-a、./proj-a/api …）。
          #   deploy-context-path = mvn 在哪执行（Reactor 根）
          #   deploy-module-path  = 发哪个目录；与 context 指向同一目录 = 整树（不加 -pl），否则 = 单模块 -pl ./<相对路径>
          # 全部用【规范化后的物理路径】比较与换算，不比字符串：
          #   ./a、a、a/、a//、a/./b、a/b/../b 规范化后是同一个目录；
          #   -pl 的相对路径 = module 物理路径去掉 context 物理路径前缀（bash 参数展开，不用 sed——sed 的 . 会吞字符）。
          norm_dir() {  # $1: 相对工作区的目录或 pom.xml 路径 → 输出物理绝对路径；失败返回 1
            local p="$1"
            case "$p" in */pom.xml|pom.xml) p=$(dirname "$p") ;; esac
            [ -z "$p" ] && p="."
            ( cd "$workspace/$p" 2>/dev/null && pwd -P )
          }
          ctx_dir=$(norm_dir "$ctx") || {
            error "mvn 执行目录不存在: ${ctx}（相对工作区 ${workspace}，请检查 deploy-context-path）"
            exit "$EXIT_USER_ERROR"
          }
          if [ ! -f "$ctx_dir/pom.xml" ]; then
            error "mvn 执行目录不是 maven 工程（缺 pom.xml）: ${ctx}/pom.xml"
            error "常见原因：仓库根没有 pom.xml 时，deploy-context-path 应选具体项目目录（如 ./proj-a），而不是 ."
            exit "$EXIT_USER_ERROR"
          fi
          mod_dir=$(norm_dir "$module") || {
            error "模块目录不存在: ${module}（相对工作区 ${workspace}，请检查 deploy-module-path）"
            exit "$EXIT_USER_ERROR"
          }

          run_dir="$ctx_dir"
          pl_args=""
          if [ "$ctx_dir" = "$mod_dir" ]; then
            # 整树：context 的 pom + 全部 <modules> 子模块。不加 -pl（-pl . 只发根模块自己，不是整树）
            if [ "$with_dep" = "true" ]; then
              warn "两个路径指向同一目录（整树发布），无需 -am，deploy-with-dependencies=true 已忽略"
            fi
          else
            # 单模块：module 必须在 context 之下，-pl 取相对路径
            case "$mod_dir" in
              "$ctx_dir"/*) ;;
              *)
                error "模块 ${module} 不在执行目录 ${ctx} 之下，-pl 无法换算相对路径"
                error "请让 deploy-context-path 选到能聚合该模块的目录（模块的祖先目录）"
                exit "$EXIT_USER_ERROR"
                ;;
            esac
            rel="${mod_dir#"$ctx_dir"/}"
            pl_args="-pl ./$rel"
            if [ "$with_dep" = "true" ]; then pl_args="$pl_args -am"; fi
          fi
          cd "$ctx_dir"
          info "执行目录（Reactor 根）: ${run_dir}"
          info "范围参数: ${pl_args:-<无，整棵 pom 树>}"

          # ---------- 4. 组装发布目标仓库（版本号路由由 Maven 按 -SNAPSHOT 后缀自动完成）----------
          # 地址来自 ConfigMap nexus-config（环境变量），不解析 settings.xml：mirror 是"拉依赖"的地址，
          # deploy 是"上传"的地址，二者只是碰巧同 host，不该互相推导。
          nexus_url="${NEXUS_MAVEN_URL%/}"
          alt_args="-DaltSnapshotDeploymentRepository=${snapshots_repo}::${nexus_url}/${snapshots_repo}/ \
          -DaltReleaseDeploymentRepository=${releases_repo}::${nexus_url}/${releases_repo}/"
          info "nexus 根地址: ${nexus_url}（ConfigMap nexus-config）"
          info "snapshot → ${snapshots_repo}   release → ${releases_repo}（按版本号 -SNAPSHOT 后缀自动路由）"

          # ---------- 6. 执行发布 ----------
          # -fae + -DdeployAtEnd 必须成对：deployAtEnd 保证失败时 0 上传（不留半份），-fae 保证退出码正确
          # 且一次暴露所有坏模块。不用 -fn（退出码恒 0 → 静默半发布）。
          info "发布命令: mvn -B clean deploy ${pl_args} ${alt_args} -fae -DdeployAtEnd=true -s ${settings} ${append_args}"
          # 输出同时落 /tmp/deploy.log：第 7 步从 "Uploaded to" 行解析已发布坐标（事实源），不依赖 Reactor Summary
          if ! mvn -B -Dmaven.test.skip=true -Dmaven.install.skip=true clean deploy \
                $pl_args $alt_args -fae -DdeployAtEnd=true -s "$settings" $append_args 2>&1 | tee /tmp/deploy.log; then
            error "发布失败，请查看上方 Maven 日志。常见原因："
            error "  1) 编译失败 / 依赖解析失败（模块间依赖请开 deploy-with-dependencies=true）"
            error "  1a) 同仓库 SNAPSHOT 依赖明明已发布却 Could not find artifact：settings.xml 的 mirror 没开 snapshots（central 默认 snapshots=false，mirror 继承该策略），需在 settings.xml 加 profile 打开 central <snapshots>，见设计文档 6.5"
            error "  1b) Non-resolvable parent POM：目标的 parent 不在本次 reactor 内（跳级聚合/跨树），先把 deploy-module-path 设为 . 发布 parent 所在目录"
            error "  2) 401：settings.xml <server id> 与 alt 参数里的仓库名不一致，或账号无上传权限"
            error "  3) 400：release 版本已存在（nexus 禁止重复部署），请升级版本号后重试"
            exit "$EXIT_BUILD_ERROR"
          fi

          # ---------- 7. 解析已发布坐标清单 ----------
          # 事实源 = deploy 日志里的 "Uploaded to <repoId>: <url> (size at speed)" 行：
          #   - deployAtEnd=true 下失败时该类行为 0 条（实测），清单天然等于"实际已发布集合"；
          #   - 版本取 URL 中 <artifactId>/<version>/<file> 的 <version> 目录段（逻辑版本），
          #     不用带时间戳的文件名（SNAPSHOT 文件名形如 x-1.0.0-20261125.134614-1.jar）；
          #   - maven-metadata.xml 不是构件，排除；同一 GAV 的 jar/pom/sources 去重为一条。
          ids=$(awk -f /tmp/parse-uploaded.awk /tmp/deploy.log)
          count=0
          if [ -n "$ids" ]; then
            count=$(printf '%s\n' "$ids" | tr ',' '\n' | wc -l | tr -d ' ')
          fi
          if [ "$count" -eq 0 ]; then
            error "发布命令成功退出但未解析到任何已上传构件，请检查 /tmp/deploy.log 与 alt 参数"
            exit "$EXIT_BUILD_ERROR"
          fi

          # ---------- 8. 写出参 ----------
          # ids = 纯 GAV（groupId:artifactId:version），仓库另见 deploy-target-repo，不混进 ids；
          # 同一次运行里 SNAPSHOT 与 release 版本可能并存（多模块各自版本不同），target-repo 给出去重后的仓库列表
          repos=$(printf '%s\n' "$ids" | tr ',' '\n' | sed -n 's/.*@//p' | sort -u | tr '\n' ',' | sed 's/,$//')
          ids=$(printf '%s\n' "$ids" | tr ',' '\n' | sed 's/@[^@]*$//' | paste -sd, -)
          echo -n "$ids" > /tmp/deploy-artifact-ids
          echo -n "$count" > /tmp/deploy-artifact-count
          echo -n "$repos" > /tmp/deploy-target-repo
          success "maven-deploy 完成，已发布 ${count} 组坐标 → ${repos}: ${ids}"
```

## 九、独立验收示例

模板可脱离流水线单独测试（前提：上游 git-sync 已跑过一次，工作区在 PVC 上）：

```bash
argo submit -n argo --from workflowtemplate/maven-deploy \
  -p build-workspace-path=/shared-data/workspace/<某次git-sync运行名>/git \
  -p deploy-context-path=proj-a \
  -p deploy-module-path=proj-a/api \
  -p deploy-with-dependencies=true
```

> 两个路径**都相对工作区根**：`deploy-module-path` 写 `proj-a/api`，不是相对 context 的 `api`（写成 `api`
> 会在工作区根下找 `api` 目录，exit 100 `模块目录不存在`）。

验收点：

| 检查 | 预期 |
|---|---|
| Pod 日志 `java -version` | openjdk version "17.x"（镜像决定） |
| nexus3 → Browse → maven-snapshots | 对应坐标的 jar / pom / `maven-metadata.xml` 可见 |
| 出参 `deploy-artifact-ids` | `groupId:artifactId:version` 清单，顺序同日志 `Uploaded to` 首次出现顺序 |
| 把 pom 版本改成 release 再跑一次 | 构件出现在 maven-releases；重复跑 → exit 110（400） |
| 故意让某模块编译失败 | exit 110、Reactor 里 **0 个新文件**（deployAtEnd 生效） |
| `deploy-append-args=-Dmaven.javadoc.skip=true` | 正常放行（合法逃生舱参数） |
| `deploy-append-args=-s /x.xml` | exit 100，黑名单拦截（不允许覆盖 settings） |
| `deploy-append-args="-Dmaven.javadoc.skip=true -DdeployAtEnd=false"` | exit 100，黑名单按 token 逐个检查，第二项也被拦 |

## 十、设计验证记录

以下结论均在 **Maven 3.9.9 / deploy-plugin 3.1.2 / Temurin 17**（与构建镜像 `maven-ci:3.9.9-temurin-*` 同版本）
的容器内实测。第 1–7 项工程为 7 模块 reactor（含一个编译失败模块）；第 8 项起为本文第八节脚本在 3 模块工程
（`proj-a → core + api`，api 依赖 core）上的原样执行。目标仓库均用 `file://` 目录模拟 nexus：

| # | 场景 | 结果 |
|---|---|---|
| 1 | alt 三段式 `id::default::url` 与两段式 `id::url` | 均被 3.1.2 接受，id / url 解析正确；但三段式每个模块打一条 `Using legacy syntax` WARNING → **采用两段式** |
| 2 | `-fn`（含坏模块） | exit **0**、上传 9 个文件 → 静默半发布，**弃用** |
| 3 | `-fae` + `deployAtEnd`（含坏模块） | exit **1**、上传 **0** → 采用 |
| 4 | `-fae` 单独 | exit 1、上传 9 → 失败可见但半发布，不采用 |
| 5 | 工作区根 `-pl order/order-facade -am` | reactor = parent → common → order → facade，按依赖边精确圈定，不带 service / bom / broken |
| 6 | `-pl` 不带 `-am`，上游未发私服 | `Could not find artifact …-common` → exit 110 |
| 7 | release 版本（无 `-SNAPSHOT`） | 全部进 `altReleaseDeploymentRepository`，snapshot 仓 0 文件 |
| 8 | 本文档第八节脚本原样执行（A 布局 `proj-a`，3 模块） | 单模块 `-pl ./api -am` → exit 0，3 组坐标 `proj-a, core, api`；整树 + `with_dep=true` → exit 0 并 warn；工作区不存在 / 模块路径写错 → exit 100 |
| 8b | 黑名单回归（修正 `-P?!?` 之后） | `-Dmaven.javadoc.skip=true`、`-P release` → 放行；`-s /x.xml`、`-DdeployAtEnd=false`（任意位置）→ exit 100 |
| 11 | **单模块不带 `-am`，SNAPSHOT 依赖从私服解析**（真实 nexus，`java-sdk-demo/proj-a`） | 修复前（settings 0.0.2）：`proj-a-core` 在 nexus 上但 `Could not find artifact`，`-X` 显示 mirror 为 `releases`-only，0 次请求；修复后（0.0.3，打开 central snapshots）：metadata → 时间戳 pom → jar 正常下载，api 发布成功；整树 package 回归不受影响 |
| 9 | **找根算法**（已放弃，见 5.1） | 三轮算法（工作区根 / 最近或最大祖先 / parent 链判定）逐个被新布局推翻；C2 下"最近根"exit 0 但丢 parent，流水线全绿——静默失败是放弃的决定性原因 |
| 10 | **最终设计**：用户在 git 树上选两个目录 | 8 种布局 × 11 种取值（含无 `./`、尾部 `/`、选 pom.xml、`x/../x`）完整 deploy，正常路径全部 exit 0 且坐标正确；5 条错误路径全部 exit 100 + 人话提示；路径比较全部基于 `pwd -P` 规范化，字符串前缀判断会放过的 `../` 逃逸被正确拒绝 |

> 用 `file://` 模拟时 URL 没有 `/repository/<repo>/` 这一层，出参 groupId 会带上目录前缀
> （如 `work.nexus.maven-releases.lab.demo:…`）；真实 nexus URL 含该层，解析结果为 `lab.demo:…`。
> 第 8 项的"模块未聚合"路径由第 5、6 项的 Maven 行为保证（validate 探测与 deploy 同源）。
