# maven-build 任务模板设计

> 目标清单：`basetasktemplate/build/maven-build.yaml`（本文第七节为完整内容）
> 依赖资源：`config/maven-settings-configmap.yaml`（本文第六节为完整内容）
> 构建镜像：`dockerfile/maven-ci/3.9.9-temurin-{8,17}/Dockerfile`（本文第八节为完整内容，构建/推送步骤见 [自定义镜像构建与推送指南](./自定义镜像构建与推送指南.md)）

---

## 一、定位与上下游

`maven-build` 是 Java 流水线的**编译打包底座**：在上游 git-sync 同步到共享 PVC 的源码工作区里，
用 Maven 执行 `clean package` 打出可执行 jar，归档到按流水线运行实例隔离的目录，并把产物绝对路径
暴露给下游（制品上传 push-raw-nexus3 / 镜像构建 java-build-image）。

```
git-sync ──► maven-build ──┬─► push-raw-nexus3   （制品归档，已有模板）
 （已有）      （本文）      └─► java-build-image （打运行镜像，新模板）
```

与 go-build 的分工完全对称：go-build 产出静态二进制，maven-build 产出可执行 jar；
两者都只做"编译打包"，不掺杂镜像、上传、部署逻辑。

## 二、设计要点

| # | 要点 | 说明 |
|---|---|---|
| 1 | **构建镜像完全外部传入** | 入参 `build-maven-image` 决定构建容器（JDK+Maven 都在镜像里）。多版本 JDK = 换一个镜像 tag，模板本身零改动。默认 `192.168.10.134:8082/maven-ci:3.9.9-temurin-17`，jdk8 项目传 `...temurin-8` |
| 2 | **产物定位不侵入 pom** | 不改写 pom 的 `finalName`。构建前用 `mvn help:evaluate -Dexpression=project.build.finalName -DforceStdout` 向 Maven 本身求值产物名（含父 pom 继承、属性插值后的最终值），存量项目零改造、用户零感知；构建后在 `<module>/target/<finalName>.jar` 精确定位 |
| 3 | **最简打包逻辑** | 一条 `mvn -B -ntp -Dmaven.test.skip=true clean package [-pl <module> -am]`，无治理插件、无 appid 校验、无用户自定义命令透传 |
| 4 | **依赖缓存全局共享** | PVC 以 `subPath: maven-repository` 挂到 `/root/.m2/repository`，所有构建共享一份本地仓库，二次构建只增量下载 |
| 5 | **pom.xml 后缀精确归一化** | `build-context-path` 支持传目录或 `xxx/pom.xml`：仅当**以后缀 pom.xml 结尾**才取 dirname，避免路径中间含 `.xml` 子串被误判 |
| 6 | **多模块 -pl 支持** | `build-module-path` 非 `.` 时自动拼 `-pl ./module -am`（只构建目标模块及其依赖链）；help:evaluate 只带 `-pl` 不带 `-am`，保证求值输出单行 |
| 7 | **退出码语义化** | 100 = 用户参数/配置错误；110 = 构建/依赖失败（按最简原则不再细分网络错误） |

## 三、参数表

### 3.1 入参（9 个）

| 参数 | 默认值 | 说明 |
|---|---|---|
| `pipeline-run-name` | - | 本次运行名称，产物输出目录的隔离前缀（防并发覆盖） |
| `build-workspace-path` | - | 工作区根目录（上游 git-sync 的 `build-workspace-path` 出参） |
| `build-context-path` | `.` | mvn 执行目录（聚合 pom 所在目录），相对工作区路径。单模块项目填 `.`；多模块仓填对应聚合层目录；也兼容直接填 `xxx/pom.xml`（自动取其所在目录） |
| `build-module-path` | `.` | 主程序 module 路径，**相对 build-context-path**。单模块填 `.`（不加 -pl）；多模块填目标 module（如 `user-service`），自动换算 `-pl ./user-service -am` |
| `build-artifact-name` | - | 归档后的 jar 文件名（不含扩展名），通常取上游 git-sync 的 revision 出参，保证制品名唯一可追溯 |
| `build-maven-image` | `192.168.10.134:8082/maven-ci:3.9.9-temurin-17` | 构建容器镜像（内含 JDK+Maven+CI 工具）。jdk8 项目换 `.../maven-ci:3.9.9-temurin-8` |
| `maven-settings-path` | `/root/.m2/settings.xml` | settings.xml 路径（由 ConfigMap 挂载提供，见第六节） |
| `build-target-path` | `/shared-data/target` | PVC 上保存制品的根目录，每次 run 在其下建子目录隔离 |

### 3.2 出参（1 个）

| 输出 | 内容 | 消费方 |
|---|---|---|
| `build-artifact-path` | 归档后 jar 的绝对路径（`<build-target-path>/<run>/<artifact-name>.jar`） | push-raw-nexus3、java-build-image |

## 四、卷与缓存

| 卷 | 来源 | 挂载点 | 作用 |
|---|---|---|---|
| `shared-data` | PVC `nfs-pvc` | `/shared-data/` | 读上游工作区、写产物 |
| `shared-data`（subPath `maven-repository`） | PVC `nfs-pvc` | `/root/.m2/repository` | 全局共享的 Maven 本地仓库缓存 |
| `maven-settings` | ConfigMap `maven-settings-configmap` | `/root/.m2/settings.xml`（subPath 单文件） | 私服镜像源配置 |
| `nexus-registry-credentials` | Secret（dockerconfigjson） | —（imagePullSecrets） | 拉取 maven-ci 私有构建镜像：docker-hosted 开了 Force basic authentication，匿名拉取被拒（`no basic auth credentials`），任务 Pod 必须带凭据 |

> templateRef 不会传播子模板的 volumes，父流水线需在自身 `spec.volumes` 声明 `shared-data` 与
> `maven-settings`（见流水线设计文档）。
>
> 本地仓库缓存只增不减，久用后需配套清理（可加一个定期删除 atime 老目录的 CronJob，暂不实施）。
## 五、执行流程

```
1. 环境自检          java -version / mvn -version 打日志（镜像配错第一时间暴露）
2. 进入工作区        cd build-workspace-path（不存在 → exit 100）
3. 解析构建目录      build-context-path 以 pom.xml 结尾则取 dirname；必须是存在的目录；cd 进去
4. 解析目标模块      build-module-path != "." 时校验存在并规整为 ./ 前缀；
                    否则视为单模块工程，不加 -pl
5. 求值产物名        mvn help:evaluate（只 -pl 不 -am）拿到 finalName；
                    为空 → exit 100（module 非主程序 / 非 maven 工程 / 插件下载失败，看上方日志）
6. 执行构建          mvn -B -ntp -Dmaven.test.skip=true clean package [-pl ./module -am] -s settings.xml
                    失败 → exit 110（代码编译不过 / 依赖拉取失败，均归并此类）
7. 定位产物          <module>/target/<finalName>.jar 精确路径校验（不做全仓 find）；
                    不存在 → exit 100 并列出 target 目录内容辅助排查
8. 归档产物          mv 到 <build-target-path>/<run>/<artifact-name>.jar（运行实例隔离）
9. 写出参            jar 绝对路径 → /tmp/build-artifact-path
```

核心命令展开（多模块示例）：

```bash
mvn -B -ntp -Dmaven.test.skip=true clean package \
    -pl ./user-service -am \
    -s /root/.m2/settings.xml
```

| 片段 | 含义 |
|---|---|
| `-B` | 批处理模式，无交互无进度条，CI 必备 |
| `-ntp` | 不打印依赖下载进度（Maven 3.6.1+），日志降噪 |
| `-Dmaven.test.skip=true` | 跳过测试的编译和执行，最简打包 |
| `clean package` | 先清旧产物再打包，幂等 |
| `-pl ./module -am` | 只构建目标模块及其依赖链，多模块仓提速 |

> 未使用 `-U`：依赖源为公共代理仓，无内部 SNAPSHOT 强刷需求，省掉每次远程检查的开销。
>
> help:evaluate 用的 `maven-help-plugin:3.2.0`（版本已钉死）：**只在首次构建时下载一次**，
> 落进共享 PVC 的本地仓库缓存（`/root/.m2/repository`）后所有构建直接命中；且首次 `mvn package`
> 本来就要下载 compiler/jar 等一二十个默认插件，它只是其中之一，无额外负担。不需要（也不能）
> 预打进 maven-ci 镜像——`/root/.m2/repository` 被 PVC subPath 挂载遮盖，镜像层预置内容运行时不可见。

## 六、前置资源：maven-settings-configmap（完整清单）

文件：`config/maven-settings-configmap.yaml`

```yaml
apiVersion: v1
kind: ConfigMap
metadata:
  name: maven-settings-configmap
  namespace: argo
  labels:
    app.kubernetes.io/name: maven-settings-configmap
    app.kubernetes.io/version: "0.0.1"
    app.kubernetes.io/part-of: pipeline
data:
  # maven-build 任务模板的 settings.xml：
  # - 依赖源走自建 nexus3 maven-public（group 仓，聚合 central 代理 + releases/snapshots 私有构件）。
  #   原因：集群 Pod 无法解析外网域名（maven.aliyun.com: Name or service not known，出网受限），
  #         nexus3 在内网 IP 上，Pod 直连无 DNS/外网依赖；maven-public 匿名可读（拉取无需认证）。
  # - 阿里云源保留为注释备用（构建机等可出网环境用）；
  # - SDK 构件发布（mvn deploy → maven-releases / maven-snapshots）的推送凭据见第九节仓库规划；
  #   模板侧零改动（挂载点与文件名不变）。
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
      <!--
      SDK 构件发布（mvn deploy）时放开（账号建议建在 Secret 而非明文 ConfigMap，
      或使用 nexus 的 deployment 账号）：
      <servers>
        <server>
          <id>nexus-maven-public</id>
          <username>deployment</username>
          <password>******</password>
        </server>
      </servers>
      -->
    </settings>
```

## 七、完整清单：maven-build.yaml

文件：`basetasktemplate/build/maven-build.yaml`

```yaml
apiVersion: argoproj.io/v1alpha1
kind: WorkflowTemplate
metadata:
  name: maven-build
  namespace: argo
  labels:
    app.kubernetes.io/name: maven-build
    app.kubernetes.io/version: "0.0.1"
    app.kubernetes.io/part-of: pipeline
    kubernetes.io/os: linux
  annotations:
    app.kubernetes.io/description: "在上游 git-sync 同步的源码基础上，用 Maven 容器执行 clean package 打出可执行 jar，归档到共享 PVC，并把产物路径暴露给下游（制品上传 / 镜像构建）。构建镜像由入参 build-maven-image 决定（maven-ci:3.9.9-temurin-8 / 17，多版本 JDK 靠换镜像 tag 切换，模板零改动）。"
spec:
  workflowMetadata:
    labels:
      app.kubernetes.io/name: maven-build
      app.kubernetes.io/part-of: pipeline
  serviceAccountName: argo
  # 拉取私有构建镜像（maven-ci）的凭据。
  # 注意：imagePullSecrets 是 WorkflowSpec 级字段（spec 顶层），Template 层没有该字段，
  #       写在 templates[] 里会被 API server 静默剪除（无效）。
  # 背景：docker-hosted 开启 Force basic authentication（规避 Nexus 3.77+ 的 null:// bearer
  #       bug，见 k8s-deploy-via-api.yaml），匿名拉取被拒（no basic auth credentials）。
  # 生效范围：① 独立运行本模板（argo submit --from workflowtemplate/maven-build）时由此处生效；
  #           ② 流水线内被 templateRef 调用时——workflow 级字段不随 templateRef 传播到父 Workflow，
  #              由父流水线 java-maven-package-deploy-pipeline 的 spec.imagePullSecrets 兜底
  #              （父级对所有子任务 Pod 生效）。
  imagePullSecrets:
    - name: nexus-registry-credentials
  entrypoint: entrypoint
  # 声明本模板依赖的卷。
  # 说明：当父 Workflow 通过 templateRef 调用本模板时，Argo 不会自动带入这里的 volumes，
  #       父 Workflow 需在自身的 spec.volumes 中声明同名卷（shared-data / maven-settings）。
  #       这里保留声明是为了：1) 文档化依赖；2) 支持以 workflowTemplateRef 整体引用或独立测试。
  volumes:
    # 共享存储 PVC（基于 NFS，搭建见 docs/存储/基于NFS的PV-PVC共享存储搭建.md）
    - name: shared-data
      persistentVolumeClaim:
        claimName: nfs-pvc
    # Maven 私服配置（settings.xml 内容见 config/maven-settings-configmap.yaml）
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
          - name: pipeline-run-name
            # default: "{{workflow.name}}"
            default: "git-sync-qdpkt"
            description: "本次运行名称，用作产物输出目录的隔离前缀（避免并发构建互相覆盖）"
          - name: build-workspace-path
            default: "/shared-data/workspace/git-sync-qdpkt/git"
            description: "工作区根目录（上游 git-sync 同步源码的路径），脚本会 cd 进去执行构建"
          - name: build-context-path
            default: "."
            description: "mvn 执行目录（聚合 pom 所在目录），相对工作区的路径，默认根目录。单模块项目填 . 即可；多模块仓填对应聚合层目录（如 user-service-parent）；也兼容直接填 xxx/pom.xml（自动取所在目录）"
          - name: build-module-path
            default: "."
            description: "主程序 module 路径，相对 build-context-path。单模块工程填 .（不加 -pl 全量构建）；多模块仓填目标 module（如 user-service），脚本自动换算 -pl ./xxx -am 只构建该模块及依赖链"
          - name: build-artifact-name
            default: "java-web-demo"
            description: "归档后的 jar 文件名（不含扩展名），通常取上游 git-sync 的同名出参（revision），保证制品名唯一可追溯"
          - name: build-maven-image
            default: "192.168.10.134:8082/maven-ci:3.9.9-temurin-17"
            description: "构建容器镜像引用（内含 JDK+Maven+rsync 等 CI 工具）。多版本 JDK 靠换 tag 切换：jdk17 用 maven-ci:3.9.9-temurin-17，jdk8 用 maven-ci:3.9.9-temurin-8（镜像构建见 docs/构建/自定义镜像构建与推送指南.md）"
          - name: maven-settings-path
            default: "/root/.m2/settings.xml"
            description: "settings.xml 路径，由 ConfigMap maven-settings-configmap 以 subPath 挂载提供"
          - name: build-target-path
            default: "/shared-data/target"
            description: "pv 中保存制品的根目录（挂在共享 PVC 上，每次 run 在其下建子目录隔离）"
      outputs:
        parameters:
          - name: build-artifact-path
            valueFrom:
              path: /tmp/build-artifact-path
      script:
        resources:
          requests:
            cpu: "0.5"
            memory: "1Gi"
          limits:
            cpu: "2"
            memory: "4Gi"
        volumeMounts:
          # 共享存储：读上游 git-sync 的源码、写归档产物。
          - mountPath: /shared-data/
            name: shared-data
          # Maven 私服配置：单文件挂载（subPath），不遮盖 /root/.m2 目录本身。
          - mountPath: /root/.m2/settings.xml
            subPath: settings.xml
            name: maven-settings
          # 依赖缓存：PVC 上固定子目录作 Maven 本地仓库，所有构建共享，二次构建大幅提速。
          # （Maven 本地仓库默认就是 ${user.home}/.m2/repository，容器内即 /root/.m2/repository，
          #  这里把它从容器可写层挪到 PVC 上，避免 Pod 销毁后缓存丢失）
          - mountPath: /root/.m2/repository
            subPath: maven-repository
            name: shared-data
        envFrom:
          # 统一日志函数库（LOG_SH：颜色 + 时间戳），脚本开头 eval "$LOG_SH" 后即可用 info/error
          - configMapRef:
              name: log-config
        env:
          # 镜像内已预置 tzdata 并写入 /etc/localtime（Asia/Shanghai）
          - name: TZ
            value: Asia/Shanghai
        # 构建镜像由入参 build-maven-image 决定（JDK+Maven 都在里面，换 tag 即换版本）。
        image: "{{inputs.parameters.build-maven-image}}"
        imagePullPolicy: IfNotPresent
        command: [ bash ]
        source: |
          set -euo pipefail

          # ---------- 日志函数（来自 ConfigMap log-config，含时间戳/颜色）----------
          eval "$LOG_SH"

          # ---------- 错误码（集中定义，语义与 go-build / git-sync 保持一致）----------
          readonly EXIT_USER_ERROR=100       # 用户参数/配置错误（目录不存在、module 填错、产物未找到等）
          readonly EXIT_BUILD_ERROR=110      # 构建失败（代码编译不过 / 依赖拉取失败，按最简原则合并）

          # ---------- 入参 -> shell 变量 ----------
          workspace="{{inputs.parameters.build-workspace-path}}"
          ctx="{{inputs.parameters.build-context-path}}"
          module="{{inputs.parameters.build-module-path}}"
          artifact_name="{{inputs.parameters.build-artifact-name}}"
          settings="{{inputs.parameters.maven-settings-path}}"
          run_name="{{inputs.parameters.pipeline-run-name}}"
          target_root="{{inputs.parameters.build-target-path}}"

          # ---------- 0. 环境自检 ----------
          # 打印实际 JDK/Maven 版本：构建镜像传错（jdk 版本与代码不匹配）第一时间在日志暴露。
          java -version
          mvn -version

          # ---------- 1. 进入工作区 ----------
          if ! cd "$workspace"; then
            error "工作区目录不存在: $workspace"
            exit "$EXIT_USER_ERROR"
          fi

          # ---------- 2. 校验并进入构建目录（聚合 pom 所在目录）----------
          # 输入归一化：仅当以后缀 pom.xml 结尾才取其所在目录（避免路径中间含 .xml 子串被误判）。
          case "$ctx" in
            */pom.xml|pom.xml) ctx=$(dirname "$ctx") ;;
          esac
          ctx="${ctx%/}"
          if [ ! -d "$ctx" ]; then
            error "构建目录不存在: $ctx（请检查 build-context-path，相对工作区 ${workspace}）"
            exit "$EXIT_USER_ERROR"
          fi
          cd "$ctx"
          info "当前构建目录: $(pwd)"

          # ---------- 3. 解析目标模块（多模块 -pl 支持）----------
          # module = "."  -> 单模块工程，全量构建，不加 -pl；
          # module != "." -> 多模块仓的主程序 module，换算 -pl ./xxx -am（只构建它和它的依赖链）。
          # 直接在 ctx 下校验相对路径存在，天然规避「module 不在 ctx 之下」的前缀换算问题。
          module="${module%/}"
          pl_args=""
          module_dir="."
          if [ "$module" != "." ]; then
            if [ ! -d "$module" ]; then
              error "模块目录不存在: $module（请检查 build-module-path，相对构建目录 $(pwd)）"
              exit "$EXIT_USER_ERROR"
            fi
            case "$module" in
              .*|/*) : ;;
              *) module="./$module" ;;
            esac
            pl_args="-pl $module -am"
            module_dir="$module"
          fi

          # ---------- 4. 求值产物名（不修改 pom，对项目零侵入）----------
          # 让 Maven 解析完整 POM 模型（含父 pom 继承、属性插值）后给出 finalName 的最终值：
          # 项目没配 finalName 时隐含值即 ${artifactId}-${version}，Spring Boot repackage/shade
          # 等 fat-jar 插件也跟随它命名——名字是 Maven 自己算出来的，比改 pom 再 find 可靠。
          # 注意：① 只带 -pl 不带 -am，保证只对目标 module 求值；
          #       ② 不用 -q/-ntp：保留 Downloading 进度——首次构建需从私服回源拉插件与父 POM 链，
          #         静默期会像『卡住』，有进度才能区分『慢』与『死』；
          #       ③ 取值用『最后一行裸 token』策略（[INFO]/[ERROR] 行都带前缀或空格，天然被
          #          ^[A-Za-z0-9._-]+$ 过滤），Maven 把 [ERROR] 打到 stdout 也不会误判。
          info "求值构建产物名（help:evaluate）——首次构建需回源拉取依赖（有 Downloading 进度），可能耗时数分钟..."
          eval_out=$(mvn -B -s "$settings" \
              ${pl_args%% -am} \
              org.apache.maven.plugins:maven-help-plugin:3.2.0:evaluate \
              -Dexpression=project.build.finalName -DforceStdout 2>&1 \
              | tr -d '\r' | sed '/^$/d' || true)
          finalName=$(printf '%s\n' "$eval_out" | awk '$0 ~ /^[A-Za-z0-9._-]+$/ {v=$0} END {print v}')
          if [ -z "$finalName" ]; then
            error "无法解析构建产物名(finalName)。Maven 原始输出（末尾几行）:"
            printf '%s\n' "$eval_out" | tail -n 8 | sed 's/^/    /'
            error "常见原因：1) 依赖/插件拉取失败（私服不可达，看上方 Downloading/ERROR 日志）；2) build-module-path 不是主程序 module；3) build-context-path 不是可构建的 maven 工程"
            exit "$EXIT_BUILD_ERROR"
          fi
          info "产物名: ${finalName}.jar"

          # ---------- 5. 执行构建（核心，最简一条命令）----------
          # 同样不用 -q/-ntp：保留 Downloading 进度与 reactor 输出，首次全量拉依赖时可观测
          #（缓存热了后 Downloading 行自然消失，无需再改回）。
          info "开始构建..."
          if ! mvn -B -Dmaven.test.skip=true clean package $pl_args -s "$settings"; then
            error "构建失败：代码编译不过或依赖拉取失败，请查看上方 Maven 日志"
            exit "$EXIT_BUILD_ERROR"
          fi

          # ---------- 6. 定位产物（精确路径，不做全仓 find）----------
          jar_path="${module_dir}/target/${finalName}.jar"
          if [ ! -f "$jar_path" ]; then
            error "产物未找到: $jar_path"
            error "target 目录现有内容（辅助排查）:"
            ls -lh "${module_dir}/target" 2>/dev/null || true
            exit "$EXIT_USER_ERROR"
          fi
          ls -lh "$jar_path"

          # ---------- 7. 归档产物（按运行实例隔离，重命名为 revision 名）----------
          target_dir="${target_root}/${run_name}"
          mkdir -p "$target_dir"
          artifact_path="${target_dir}/${artifact_name}.jar"
          mv -f "$jar_path" "$artifact_path"
          info "已归档: $artifact_path"

          # ---------- 8. 写出参 ----------
          echo -n "$artifact_path" > /tmp/build-artifact-path
          success "maven-build 完成，产物: $artifact_path"
```

> 脚本中 `${pl_args%% -am}` 的作用：求值命令需要 `-pl` 但不需要 `-am`
> （带 -am 会对依赖链上每个 module 各求值一次，输出多行没法解析），这里从 `"-pl ./xxx -am"`
> 里剥掉尾部 ` -am` 得到 `"-pl ./xxx"`。

## 八、构建镜像：maven-ci（Dockerfile 完整内容）

`maven-ci` 是 maven-build 的构建容器：官方 maven 镜像（自带 Temurin JDK + Maven）之上追加
CI 工具层（rsync/tzdata/时区）。**JDK 版本 = tag 的后缀**，与运行时基础镜像 java-runtime-base
的版本命名一一对应（对应关系与衔接机制见
[java-build-image设计](./java-build-image设计.md)与
[java-maven-package-deploy-pipeline设计](../流水线模板/java-maven-package-deploy-pipeline设计.md)）。

构建/推送的详细步骤见 [自定义镜像构建与推送指南](./自定义镜像构建与推送指南.md)。

### 8.1 dockerfile/maven-ci/3.9.9-temurin-8/Dockerfile

```dockerfile
# maven-ci:3.9.9-temurin-8 —— maven-build 任务模板的构建容器（JDK 8 线）
#
# 内容：官方 maven 镜像（Temurin JDK 8 + Maven 3.9.9，ubuntu/jammy 系）+ CI 工具层：
#       - rsync：产物搬运备用
#       - tzdata + /etc/localtime：容器内时间用 Asia/Shanghai
#       - bash：任务脚本 shell（pipefail 等）
#
# 目标架构：linux/arm64（集群节点 aarch64；构建时务必 --platform linux/arm64）。
# 目标 ref：192.168.10.134:8082/maven-ci:3.9.9-temurin-8
# 构建/推送步骤见：docs/构建/自定义镜像构建与推送指南.md
FROM maven:3.9.9-eclipse-temurin-8

RUN apt-get update && apt-get install -y --no-install-recommends \
      rsync bash tzdata ca-certificates \
    && rm -rf /var/lib/apt/lists/* \
    && ln -sf /usr/share/zoneinfo/Asia/Shanghai /etc/localtime \
    && echo "Asia/Shanghai" > /etc/timezone

ENV TZ=Asia/Shanghai
```

### 8.2 dockerfile/maven-ci/3.9.9-temurin-17/Dockerfile

```dockerfile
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
```

## 九、nexus3 maven 仓库规划（含后续 SDK 需求）

nexus3 自带的四个 maven 仓库与本模板的关系：

| 仓库 | 类型 | 用途 | 本设计中的角色 |
|---|---|---|---|
| maven-central | proxy | 代理 Maven Central，缓存公共依赖 | 切 nexus3 后由 maven-public 聚合，应用/SDK **依赖解析**走它 |
| maven-releases | hosted | 存 release 构件（禁止重复部署覆盖） | **后续 SDK jar 发布位**：其它项目 pom 引用 `<dependency>` 从这里解析 |
| maven-snapshots | hosted | 存 SNAPSHOT 构件（允许覆盖） | **后续 SDK SNAPSHOT 发布位**：开发联调快速迭代 |
| maven-public | group | 聚合以上三者（+raw 等其它成员） | settings.xml 的 mirror 指向它——**一个 URL 解析所有来源** |

**关键决策：应用可执行 jar 仍传 raw-hosted，不进 maven 仓库**——

1. **语义不同**：可执行 fat jar 是"运行交付物"（与 go 二进制同类），不是 maven 依赖；它的归档、
   回滚、制品回传（pipeline-server）语义已在 push-raw-nexus3 里跑通，与 go 流水线对称；
2. **坐标约束**：maven-releases 里的构件必须保留标准 pom 坐标（groupId/artifactId/version）才能被
   `<dependency>` 引用。maven-build 归档时把 jar 重命名为 revision（时间戳.分支.short），坐标已
   被破坏，塞进 maven 仓库反而可能被误当依赖引用到不可追溯的文件；
3. **两条车道并行不悖**：
   - 应用流水线（本设计）：maven-build 产出可执行 jar → raw-hosted（归档）+ docker 镜像（部署）；
   - SDK 流水线（后续新增 `maven-deploy` 任务模板）：`mvn deploy` 按版本自动路由——
     `1.0.0` → maven-releases，`1.0.0-SNAPSHOT` → maven-snapshots；**不做 revision 重命名**，
     构件保留原始坐标 + pom + checksum；凭据走 settings.xml `<servers>`（账号放 Secret）。

> SDK 流水线落地时的注意点（到时展开设计）：SNAPSHOT 路由由 nexus 的
> "Deployment policy" + maven `distributionManagement` 共同决定；maven-build 的
> help:evaluate/-pl 机制可原样复用于 SDK 构建，只是收尾从"归档重命名"换成"mvn deploy 原坐标发布"。

## 十、独立验收示例

模板可脱离流水线单独测试（前提：上游 git-sync 已跑过一次，工作区在 PVC 上）：

```bash
argo submit -n argo --from workflowtemplate/maven-build \
  -p pipeline-run-name=maven-build-test \
  -p build-workspace-path=/shared-data/workspace/<某次git-sync运行名>/git \
  -p build-context-path=. \
  -p build-module-path=. \
  -p build-artifact-name=test \
  -p build-maven-image=192.168.10.134:8082/maven-ci:3.9.9-temurin-17
```

验收点：

| 检查 | 预期 |
|---|---|
| Pod 日志 `java -version` | openjdk version "17.x"（镜像决定） |
| 日志出现 `产物名: xxx.jar` | help:evaluate 求值成功 |
| 出参 `build-artifact-path` | `/shared-data/target/<run>/test.jar` 存在且非空 |
| 二次运行速度 | 明显快于首次（/root/.m2/repository 缓存生效） |
