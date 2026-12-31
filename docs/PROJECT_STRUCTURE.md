# AgentVista 项目文件结构

更新于 2026-12-31。应用、Target 和共享 Scheme 均为 `AgentVista`，Bundle ID 为 `com.ychp.AgentVista`。参见[本地开发](../README.md#本地开发)与[技术档案](TECHNICAL_ARCHIVE.md)。

本文档说明仓库中每个目录的职责、重要程度和清理边界。重要程度分为三类：

- **核心**：构建 App 或维持正确运行所必需，不能随意删除。
- **工程必备**：不一定进入安装包，但对测试、发布、维护或协作很重要，建议纳入版本控制。
- **可选 / 可再生**：只服务本机工具或由系统、Xcode、构建流程自动生成，可以按需删除，不应提交。

## 1. 根目录总览

| 路径 | 级别 | 作用 | 是否进入 App |
| --- | --- | --- | --- |
| `Config/` | 核心 | 统一管理 App 的版本号和构建号 | 构建时使用 |
| `Sources/` | 核心 | AgentVista 全部生产源码与资源 | 是 |
| `AgentVista.xcodeproj/` | 核心 | Xcode 工程配置、Target、构建设置和共享 Scheme | 构建时使用 |
| `Tests/` | 工程必备 | XCTest 单元与集成测试 | 否 |
| `script/` | 工程必备 | 本地构建运行、版本说明与文档截图生成脚本 | 否 |
| `.github/` | 工程必备 | GitHub Actions 测试、Universal DMG 打包和 Release 发布 | 否 |
| `docs/` | 工程必备 | 技术档案、结构说明和 README 截图 | 否 |
| `README.md` | 工程必备 | 面向用户的产品、安装、隐私、开发和发布说明 | 否 |
| `AGENT.md` | 工程必备 | 自动化开发 Agent 的项目约束 | 否 |
| `.gitignore` | 工程必备 | 排除构建产物和本机状态 | 否 |
| `.codex/` | 可选 | Codex Desktop 的项目运行按钮配置 | 否 |
| `.git/` | 本地核心 | Git 历史、分支、标签和远端信息；不属于项目源码 | 否 |
| `.worktrees/` | 可选 / 可再生 | 本地 Git worktree 临时目录，以实际工作区状态为准 | 否 |
| `.DS_Store` | 可选 / 可删除 | Finder 自动生成的目录显示元数据 | 否 |

结论：真正决定 App 功能和版本的是 `Config/`、`Sources/` 与 `AgentVista.xcodeproj/`；测试、脚本、工作流和文档不进入安装包，但属于可维护、可发布项目的重要组成部分。

## 2. 生产源码 `Sources/AgentVista/`

`Sources/AgentVista/` 包含四个渠道的导入器、共享的查询和展示层，以及读取压缩历史所需的解码器。

| 目录 | 级别 | 主要职责 | 修改注意事项 |
| --- | --- | --- | --- |
| `App/` | 核心 | App 入口、生命周期、全局状态、刷新协调 | 避免创建第二套全局状态 |
| `Data/Codex/` | 核心 | 发现普通和压缩的 rollout，计算累计快照增量，提取周额度观测，按需读取调用链 | 维护事件白名单、分叉去重和检查点 |
| `Data/Accounts/` | 核心 | 从 ZCode、DeepSeek CLI 和 PI 导入 GLM、DeepSeek 的本机用量，按会话获取任务名并重建调用链，独立查询账户额度与余额 | 用量按模型归属持久化，联网观测只留在内存，密钥按端点隔离 |
| `Data/Antigravity/` | 核心 | 发现 IDE、CLI 和 Orca 会话，按步骤导入用量，查询额度及模型，读取调用链 | CLI 与 Orca 额度不可合并，关闭采集保留已有统计 |
| `Data/Providers/` | 核心 | 渠道接入、导入调度、来源状态和调用链路由 | 导入与查询分别排队，重建期间独占读写连接 |
| `Data/Dashboard/` | 核心 | 查询本地数据并按项目、回复、模型、趋势、额度和活动分析 | 共用查询时间边界与渠道筛选 |
| `Data/Storage/` | 核心 | SQLite 连接、迁移、事务、事件、聚合和文件检查点 | 表结构变化必须提供迁移 |
| `Features/Dashboard/` | 核心 | Token 看板、趋势、日历、活动/项目/模型排行、项目详情窗口、回复调用悬浮面板和费用明细 | 不在 UI 中重复计算业务口径 |
| `Features/MenuBar/` | 核心 | 菜单栏状态项、刘海摘要及共用弹窗 | 与 `DashboardStore` 共享状态，不新增采集路径 |
| `Features/Settings/` | 核心 | 外观、看板与摘要、数据与更新、订阅与额度。`CodexPlanList.swift` 管理 Codex 套餐对比和分组 | 本机用量与联网额度独立配置，新设置需补默认值与持久化 |
| `Features/Shared/` | 核心 | 跨界面复用的输出速率说明按钮 | 保持各入口的公式与缺失值说明一致 |
| `Models/` | 核心 | 查询层与界面层共享的数据模型 | 避免放入数据库或 UI 专属逻辑 |
| `Resources/` | 核心 | App、菜单栏和各服务的图标资源 | [Antigravity](https://antigravity.google/assets/image/antigravity-logo.png)、[智谱开放平台](https://open.bigmodel.cn/static/images/favicon.png)和 [DeepSeek](https://api-docs.deepseek.com/zh-cn/img/favicon.svg) 图标随应用打包，无需联网加载 |
| `Support/` | 核心 | 应用身份迁移、偏好设置、软件更新、模型价格、设计系统、格式化 | 优先复用，避免各界面自行实现 |
| `Vendor/Zstd/` | 核心 | 内置精简 C 解码器、模块映射和许可证 | 见[解码器来源与维护步骤](../Sources/AgentVista/Vendor/Zstd/README.md) |

### 数据流与入口

1. `CodexImporter` 调度工作区同步、历史绑定修复和文件导入。`CodexRolloutImporter` 处理单文件的累计快照和周额度。`AntigravityImporter` 读取会话日志中的单步用量。`LocalModelUsageImporter` 读取 ZCode、DeepSeek CLI 和 PI 会话，按模型区分 GLM 与 DeepSeek。各渠道通过 `UsageStore` 保存事件、聚合和检查点。
2. `LiveDashboardDataClient` 通过 `UsageSources` 串行调度渠道导入。`DashboardReader` 在独立只读连接上准备一份已提交的快照，汇总时按日期修订号替换有变化的日期块。`DashboardReadSnapshot` 在读事务外分析额度、排行和趋势。普通前台刷新通过 `DashboardUpdate` 让当前选中的单渠道复用汇总输入。`AntigravityQuotaSource` 独立获取 AGY CLI 观测，必要时读取 Orca 默认额度记录。`AccountObservationSource` 分别管理 GLM 额度和 DeepSeek 余额。三者的结果只在内存中使用。
3. `DashboardRefreshCoordinator` 合并刷新请求并安排重建顺序。`DashboardPublicationPolicy` 判断异步结果能否使用，必要时按最新设置重读已入库的数据。`DashboardStore` 向菜单栏、看板与设置发布共享状态。渠道选择控制用量查询范围。看板和菜单栏弹窗中的额度与余额共用「看板」设置，读取全部渠道的汇总快照。
4. 用户打开调用链时，`ReplyTraceService` 按线程标识选择来源。节点正文在用户打开「输入 / 输出」后单独读取，不写入统计库。

| 领域 | 文件 |
| --- | --- |
| 渠道与选择范围 | `Sources/AgentVista/Models/UsageProvider.swift` |
| 接入协议与调度 | `Sources/AgentVista/Data/Providers/UsageDataSource.swift`、`LiveDashboardDataClient.swift` |
| 渠道实现 | `Sources/AgentVista/Data/Codex/CodexUsageSource.swift`、`Sources/AgentVista/Data/Antigravity/AntigravityUsageSource.swift`、`Sources/AgentVista/Data/Accounts/LocalModelUsageImporter.swift` |
| Codex 来源发现 | `Sources/AgentVista/Data/Codex/CodexSourceDiscovery.swift` |
| 增量文件读取 | `Sources/AgentVista/Data/Codex/IncrementalJSONLReader.swift` |
| 隐私白名单解码 | `Sources/AgentVista/Data/Codex/CodexEventDecoder.swift` |
| Token 增量口径 | `Sources/AgentVista/Data/Codex/UsageAccumulator.swift` |
| Codex 导入与分叉去重 | `Sources/AgentVista/Data/Codex/CodexImporter.swift`、`CodexRolloutImporter.swift`、`ForkUsageDeduplicator.swift` |
| Codex 工作区同步与按文件修复历史绑定 | `CodexWorkspaceResolver.swift`、`CodexWorkspaceBindingRepair.swift` |
| Antigravity 来源与索引 | `Sources/AgentVista/Data/Antigravity/AntigravitySourceDiscovery.swift`、`AntigravityIndexReader.swift` |
| Antigravity 解码与导入 | `Sources/AgentVista/Data/Antigravity/AntigravityEventDecoder.swift`、`AntigravityImporter.swift` |
| Antigravity 额度与模型 | `Sources/AgentVista/Data/Antigravity/AntigravityCLIQuotaReader.swift`、`OrcaQuotaReader.swift` |
| GLM、DeepSeek 本机计量与标题 | `Data/Accounts/LocalModelUsageReader.swift`、`LocalModelUsageImporter.swift`、`LocalTaskTitles.swift` |
| 独立额度与余额查询 | `Data/Providers/QuotaObservingSource.swift`、`Data/Accounts/AccountObservationSource.swift`、`AccountAPI.swift`、`GLMQuotaReader.swift`、`DeepSeekBalance.swift` |
| 密钥配置与本地存放 | `Features/Settings/AccountCredentialEditor.swift`、`Support/AccountCredentialStore.swift` |
| 套餐对比与 API 计费 | `Features/Settings/CodexPlanList.swift`、`ServicePricingView.swift`、`Support/ServicePricing.swift` |
| 显示开关与滚动提示 | `Support/QuotaDisplayPreferences.swift`、`AgentVistaScrollView.swift` |
| 调用链与按需正文 | `Sources/AgentVista/Data/Providers/ReplyTraceService.swift`、`Sources/AgentVista/Data/Codex/CodexReplyTraceReader.swift`、`ReplyTraceContentReader.swift`、`Sources/AgentVista/Data/Antigravity/AntigravityReplyTraceReader.swift`、`Sources/AgentVista/Data/Accounts/LocalModelReplyTraceReader.swift`、`LocalJSONTrace.swift`、`LocalZCodeTrace.swift`、`LocalTaskTitles.swift` |
| 更名与旧版迁移 | `Sources/AgentVista/Support/AppIdentityMigration.swift` |
| 数据库连接与迁移 | `Sources/AgentVista/Data/Storage/SQLiteDatabase.swift`、`UsageStore.swift`、`UsageStore+Migrations.swift` |
| 看板只读事务与查询 | `Sources/AgentVista/Data/Providers/DashboardReader.swift`、`Sources/AgentVista/Data/Storage/UsageReader+Queries.swift` |
| 事件提交与检查点 | `UsageStore+Events.swift`、`UsageStore+Checkpoints.swift` |
| 工作区与来源状态 | `UsageStore+Workspaces.swift`、`UsageStore+SourceStatus.swift` |
| 持久化记录与行解码 | `UsageRecords.swift`、`SQLiteRow.swift` |
| 看板快照与时间边界 | `Sources/AgentVista/Data/Dashboard/DashboardQueryService.swift`、`DashboardQueryWindow.swift` |
| 全量查询历史明细与计算复用 | `Sources/AgentVista/Data/Dashboard/DashboardUsageHistory.swift`、`UsageEventSlice.swift`、`UsageAggregate.swift` |
| 项目与回复分析 | `WorkspaceUsageQuery.swift`、`WorkspaceIdentityResolver.swift`、`WorkspaceUsageAnalysis.swift`、`ReplyAnalysis.swift` |
| 模型、趋势、活动与额度 | `ModelUsageAnalysis.swift`、`UsageTrendAnalysis.swift`、`ActivityRankingQuery.swift`、`DashboardQuotaAnalysis.swift` |
| 模型价格规则 | `Sources/AgentVista/Support/ModelPricing.swift` |
| 详细看板与窗口尺寸 | `Sources/AgentVista/Features/Dashboard/DashboardView.swift`、`DashboardWindowLayout.swift` |
| 看板概览、加载与分析标签 | `DashboardOverview.swift`、`DashboardLoadingView.swift`、`DashboardAnalyticsPanel.swift` |
| 额度分组与显示规则 | `DashboardQuotaPresentation.swift`、`DashboardQuotaSection.swift` |
| 模型用量界面 | `Sources/AgentVista/Features/Dashboard/ModelUsagePanel.swift` |
| 项目详情界面 | `Sources/AgentVista/Features/Dashboard/ProjectDetailView.swift` |
| 项目详情与外置悬浮窗口 | `Sources/AgentVista/Features/Dashboard/ProjectDetailWindowController.swift` |
| 今日任务列表与详情 | `Sources/AgentVista/Features/Dashboard/TodayTaskPanel.swift` |
| 调用链窗口与节点检查器 | `Sources/AgentVista/Features/Dashboard/ReplyTraceView.swift`、`ReplyTraceDetails.swift`、`ReplyTraceContentDetails.swift` |
| 共享状态与结果发布 | `Sources/AgentVista/App/DashboardStore.swift` |
| 启动、定时刷新与重建调度 | `Sources/AgentVista/App/DashboardRefreshCoordinator.swift` |
| 异步结果失效与补查 | `Sources/AgentVista/App/DashboardPublicationPolicy.swift` |
| 单渠道缓存与启动预热 | `Sources/AgentVista/App/DashboardChannelCache.swift` 管理时效、版本、额度过期与预热任务。`Data/Providers/DashboardReader.swift` 中的 `DashboardReadSnapshot` 负责启动预热和普通前台刷新时的按需计算 |

## 3. 测试 `Tests/AgentVistaTests/`

测试位于 `Tests/AgentVistaTests/`，不打入 DMG。XCTest App Host 使用隔离 Store，不会读取或迁移用户正式数据库。

测试大致对应：

- `CodexEventDecoderTests`：事件白名单、字段兼容和隐私边界。
- `IncrementalJSONLReaderTests`：追加、半行、分块、截断、替换、只读索引兼容和任务名安全回退。
- `UsageAccumulatorTests`：累计值转增量、回退分段和 Token 分类。
- `CodexImporterTests`、`UsageStoreTests`：导入幂等、事务、检查点、重建进度、数据库迁移、项目配置同步、按来源和文件筛选候选、配置变化后的历史根集合绑定修复。
- `DashboardQueryBenchmark` 使用临时 SQLite 合成数据按需测量[全量查询与增量复用](TECHNICAL_ARCHIVE.md#171-全量查询基准)、[重启后首次切换渠道](TECHNICAL_ARCHIVE.md#172-重启后首次切换渠道)、[导入期间的无缓存查询](TECHNICAL_ARCHIVE.md#173-导入期间的无缓存查询)、[汇总与单渠道并发查询](TECHNICAL_ARCHIVE.md#174-汇总与单渠道并发查询)和[单渠道刷新与工作区修复](TECHNICAL_ARCHIVE.md#175-单渠道刷新与工作区修复)。
- `DashboardQueryServiceTests`、`SessionQueryServiceTests`：周期统计、额度、活动/工作区/模型排行、同目录跨工作区归属、归档工作区名称、Git worktree 合并、推测工作区回退、Guardian 指标过滤、任务排序、回复 Token 与 Skill / 工具归属、费用估算和会话查询。
- `AntigravityImporterTests` 覆盖三类来源发现、索引只读访问、单步计数、文件替换和项目归属修复。
- `DashboardStoreTests.swift` 中的 `DashboardChannelCacheTests` 覆盖缓存时间边界与首次读取失效。`DashboardStoreTests` 覆盖四渠道筛选和选中状态持久化、预热取消、自动刷新启停、并发刷新合并、重建等待顺序，以及偏好、额度与导入交错时的补查和过期结果丢弃。
- `LocalModelUsageTests` 覆盖模型归属、混合会话、任务名、去重和重复导入。
- `GLMQuotaReaderTests`、`GLMQuotaSourceTests`、`DeepSeekBalanceTests` 覆盖套餐等级、额度窗口、余额、刷新间隔及账户隔离。
- `AgentVistaScrollViewTests` 覆盖滚动提示的显示和隐藏。
- `QuotaDisplayPreferencesTests` 覆盖 CLI 额度及模型解析、Orca 默认记录、套餐推测与手动选择、窗口显隐。
- `ReplyTraceTests`、`ReplyTraceContentTests` 和 `LocalModelReplyTraceTests` 覆盖调用链重建和按需正文读取。
- `AppIdentityMigrationTests` 验证旧数据库及偏好迁移不会覆盖 AgentVista 已有数据。
- `AppUpdateServiceTests`：软件更新校验。
- `TokenFormatterTests`、`SessionStateReducerTests`：展示格式、摘要位置偏好、刘海屏坐标与无刘海回退，以及会话事实归约。

数据层、统计层或 SQLite 发生变化时，应运行完整 XCTest，而不是只验证 App 能启动。

## 4. 构建与发布目录

### `AgentVista.xcodeproj/` — 核心

需要提交的文件只有：

- `project.pbxproj`：Target、源码引用、Bundle ID、部署版本和构建设置；Debug / Release 均引用 `Config/Version.xcconfig`。
- `xcshareddata/xcschemes/AgentVista.xcscheme`：CI 与团队共享的 Scheme。

`project.xcworkspace/`、`xcuserdata/` 和 `*.xcuserstate` 是 Xcode 自动生成的用户工作区状态，可删除并重新生成，不应提交。

### `Config/` — 核心

- `Version.xcconfig`：`MARKETING_VERSION` 与 `CURRENT_PROJECT_VERSION` 的唯一来源。

新版本只修改这个文件。Xcode 自动将值写入 App Bundle，运行时代码从 Bundle 获取版本，GitHub Actions 也从同一文件生成 Release Tag。

### `script/` — 工程必备

- `build_and_run.sh`：按工作区隔离 DerivedData，在构建输入变化时自动 clean；构建前和启动前都会停止旧实例，并以单实例语义启动 Debug App、验证本次生成的精确二进制；同时支持调试和日志模式。
- `verify_release_app.sh` 检查 Release App 的架构、Bundle ID 和各架构签名。工作流在制作 DMG 前对构建产物与暂存副本分别验证。
- `generate_release_notes.sh`：将版本亮点整理成结构化 GitHub Release 说明。
- `export_screenshots.py`：编译隔离的文档应用，从当前 SwiftUI / AppKit 组件批量导出截图及来源清单。
- `screenshots/DocumentationFixture.swift`：固定日期的匿名数据和数据、更新服务替身。
- `screenshots/DocumentationCapture.swift`：页面、分区、悬浮卡及主题的导出清单；不属于生产 Target。

这些脚本不是运行时依赖，但统一了本地开发和发布行为，建议保留。

### `.github/workflows/` — 发布必备

[unsigned-release.yml](../.github/workflows/unsigned-release.yml) 在默认分支手动触发，负责以下步骤。

- 从 `Config/Version.xcconfig` 读取版本号和构建号并生成 Tag，无需发布者填写。
- 校验 Xcode 实际构建版本与统一配置一致，并默认阻止覆盖已有版本。
- 运行测试。
- 构建并验证 `arm64 + x86_64` Universal App。
- 对 App 使用 ad-hoc 签名，打包生成 `AgentVista-macOS-unsigned.dmg` 和对应的 `.sha256`，尚未使用 Developer ID 签名或公证。
- 生成版本说明并创建或更新 GitHub Release。

本地用 Xcode 运行时可以没有 `.github/`，但通过 GitHub 发布正式附件时必须保留。

## 5. 文档与工具配置

### `docs/` — 工程必备

- `FEATURES.md`：完整记录用户功能、设置、数据口径、刷新机制与产品限制。
- `TECHNICAL_ARCHIVE.md`：架构、统计口径、迁移、兼容和演进决策。
- `PROJECT_STRUCTURE.md`：本文档，说明文件分级和清理边界。
- `design/README.md`：六款皮肤、九组配色、字体、统计层级和交互规范。
- [日历与趋势优化记录](macos/feature-optimization.md)和[逐页布局检查](design/2026-10-23-layout-optimization.md)保留历史设计与验证结果。
- `TOKEN_COLORS.md` 对照九组配色下的 Token 分类色。
- `images/layout/` 存放最小窗口、密集数据、调用链及阅读窗口示例。`images/layout-audit-20261023/` 保留历史审计截图。
- `images/README.md`：截图生成方法、匿名边界、覆盖清单和人工检查要求。
- `images/manifest.json`：源码来源、联合指纹、图片尺寸及 SHA-256。
- `images/agentvista-*.png`：当前组件导出的页面、设置、详情及悬浮卡示例。
- `images/themes/`：全部九组配色和状态栏／刘海对照图。

截图及 `script/screenshots/` 均不参与正式 App 构建。生成后保留于版本控制供用户阅读；移除或更名图片前必须同步修改所有文档引用。旧设计草图不再作为当前功能截图。

### `.codex/` — 可选

`environments/environment.toml` 为 Codex Desktop 提供 `Run` 操作，命令指向 `./script/build_and_run.sh`。删除后不影响 Xcode、命令行构建或发布，只会失去 Codex 内的快捷运行入口。

### `AGENT.md` — 工程协作文件

记录隐私、Token 统计、数据库、构建和发布约束。它不参与编译，但可避免自动化修改破坏核心口径。若依赖支持自动发现 `AGENTS.md` 的工具，可按工具约定改名；不要同时维护两份内容不同的规则文件。

## 6. 可安全清理的生成物

以下内容均不应提交：

| 路径或模式 | 来源 | 清理影响 |
| --- | --- | --- |
| `.DS_Store` | Finder | 无，可随时删除 |
| `DerivedData/` | Xcode | 下次构建会重新生成，首次构建变慢 |
| `.build/` | Swift 构建工具 | 下次构建会重新生成 |
| `dist/` | 打包流程 | 删除本地 DMG 等产物，不影响源码 |
| `dmg-root/` | DMG 暂存目录 | 无，可重新生成 |
| `AgentVista-release-notes.md` | 发布流程 | 无，可重新生成 |
| `.worktrees/` | 本地 worktree 工具 | 仅在确认没有活跃 worktree 时删除 |
| `AgentVista.xcodeproj/project.xcworkspace/` | Xcode | 用户工作区状态会重建 |
| `xcuserdata/`、`*.xcuserstate` | Xcode | 丢失个人窗口与断点等状态，不影响工程 |

不要清理 `.git/`、`Sources/`、`AgentVista.xcodeproj/project.pbxproj` 或共享 Scheme。清理 `docs/images/`、测试和脚本前，也要先确认不再需要对应文档、质量保障或自动化流程。

## 7. 当前整理建议

当前目录边界清晰，无需进行大规模移动或重命名。建议保持：

1. 生产代码继续只放在 `Sources/AgentVista/` 的既有分层中。
2. 测试文件与被测模块同名，统一放入 `Tests/AgentVistaTests/`。
3. 构建、调试和发布辅助逻辑放在 `script/`，不要混入 App 源码。
4. 用户文档保留在 README，维护细节放入 `docs/`。
5. 本机生成物交给 `.gitignore` 管理，不通过提交“保存”构建结果。
6. 发布附件由 GitHub Actions 生成，不在仓库中新增 `releases/`、DMG 或源码压缩包。
