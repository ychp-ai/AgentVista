# AgentVista 技术档案

更新于 2026-12-31。

本文档记录当前代码的架构、统计口径、存储迁移、兼容策略及维护流程。早期设计规格已经归并至此；历史演进仅用于解释决策，当前行为以各章节描述为准。用户功能见 [FEATURES.md](FEATURES.md)，界面与截图维护见 [外观说明](design/README.md) 和 [截图说明](images/README.md)。

## 1. 产品定位

AgentVista 是一款本地优先的原生 macOS 菜单栏应用。它统计 Codex、Antigravity、GLM 和 DeepSeek 的本机 Token 用量与工具活动，估算 API 等值费用，并按服务展示套餐、额度或余额。

核心目标：

- 自动发现本机 Codex 活跃与归档会话、Antigravity IDE / CLI 和 Orca 托管会话，并按实际模型归类 ZCode、DeepSeek CLI 和 PI 中的 GLM 与 DeepSeek 调用。
- 展示今日、近 7 日、近 30 日和累计 Token。
- 将 Token 拆分为未缓存输入、缓存输入、可见输出和推理输出。
- 用量支持合并查看或按渠道筛选。额度按渠道、额度池及窗口展示。Codex 读取默认池的 7 天额度，Antigravity 支持 5 小时和 7 天额度，GLM 支持 5 小时模型额度与 MCP 月度额度。DeepSeek 按币种展示可用余额。
- 展示每日趋势、月度日历、Skills / Tools 调用排行、项目用量、回复级调用明细和模型用量。
- 设置第一次订阅时间后，趋势可按同一日和时刻逐月锚定并汇总每个订阅周期；周期悬浮明细按模型价格目录展示 API 等值预计花费，并标记采用参考价的模型。
- 根据内置公开 API 标准价格目录提供按模型的 API 等值费用估算。
- 支持手动增量刷新、定时刷新和按启用来源重建。切换渠道只重新查询已导入数据。
- 所有统计数据保留在本机，不上传使用记录。

当前非目标：

- 订阅账单还原、账单对账、账户预算管理或 API Key 实际消费分析。
- 云同步、账号体系、团队看板或跨设备汇总。
- 从服务端补齐本机不存在的会话历史。
- Mac App Store 分发。

## 2. 技术基线

| 项目 | 当前约束 |
| --- | --- |
| 平台 | macOS 14.0 及以上 |
| 工程 | 原生 Xcode macOS App，`AgentVista.xcodeproj` |
| 语言 | Swift 6 |
| UI | SwiftUI、AppKit、Swift Charts |
| 状态 | Observation、Swift Concurrency |
| 存储 | 系统 SQLite3 |
| 压缩历史 | 内置 Zstandard 1.5.7 精简 C 解码器，BSD 许可证，无外部命令依赖 |
| Bundle ID | `com.ychp.AgentVista` |
| 版本来源 | `Config/Version.xcconfig` |
| 发布架构 | Universal Binary：`arm64` + `x86_64` |
| 发布渠道 | GitHub Releases，DMG 内的 App 使用 ad-hoc 签名，未使用 Developer ID 签名或公证 |

工程使用共享 Scheme `AgentVista`。本地运行脚本根据工作区路径将 DerivedData 隔离到 `/private/tmp/AgentVista-DerivedData-<工作区指纹>`，避免文稿目录的文件提供程序扩展属性影响本地构建和签名，也避免不同 worktree 复用旧产物。源码、资源、工程配置或脚本输入发生变化时，脚本会先 clean 当前工作区的构建目录，再构建并验证实际运行的是本次生成的精确二进制。

## 3. 总体架构

AgentVista 是一个本地优先的 macOS 应用。生产代码编译进同一个 App Target，按职责分层。**导入器把不同渠道的用量转换成可去重的事件，查询层把事件汇总成指标，菜单栏和看板共享同一份界面状态。**

[应用入口](../Sources/AgentVista/App/AgentVistaApp.swift)声明看板和设置窗口。[AppDelegate](../Sources/AgentVista/App/AppDelegate.swift) 创建共享的 [DashboardStore](../Sources/AgentVista/App/DashboardStore.swift)，并把它传给菜单栏、看板和设置窗口。`DashboardStore.live()` 准备数据库、组装生产客户端并启动首次加载。测试宿主使用隔离的 Store。

### 从原始记录到界面

四个渠道的本机用量写入同一个统计库。Codex 从 rollout 计算增量并保存周额度，Antigravity 从 transcript 提取单步用量，GLM 和 DeepSeek 从各客户端的数据库或会话文件读取请求用量。联网查询的账户信息在生成快照时合入，不写入用量库。

```mermaid
flowchart TB
    M["线程元数据"] --> Q["DashboardQueryService.prepare<br/>确定时间范围，读取并整理数据"]
    CI["CodexImporter<br/>发现、选文件和协调回放"] --> F["CodexRolloutImporter<br/>累计值转增量、去重和周额度"]
    CI --> W["工作区同步与历史绑定修复"]
    F --> DB[("UsageStore 写入<br/>SQLite · WAL")]
    W --> DB
    AI["AntigravityImporter<br/>提取单步用量<br/>识别工具和技能"] --> DB
    LM["LocalModelUsageImporter<br/>ZCode、DeepSeek CLI 与 PI 按模型归类"] --> DB
    DB --> D["DashboardReader<br/>只读快照"]
    D --> Q
    G["AntigravityQuotaSource<br/>CLI 观测或 Orca 回退"] --> Q
    AC["AccountObservationSource<br/>GLM 套餐与额度、DeepSeek 余额"] --> Q
    Q -->|释放只读连接| I["DashboardReadSnapshot<br/>已准备的查询和来源状态"]
    I --> P["PreparedDashboardQuery<br/>在内存中计算额度归因、用量、排行和趋势"]
    P -->|DashboardSnapshot| R["DashboardSourceStatus<br/>结合来源健康状态"]
    R -->|汇总结果| U["DashboardUpdate"]
    I -. 普通刷新按需复用 .-> U
    U --> S["DashboardStore<br/>MainActor"]
    R -->|单渠道结果| S
    S -->|所选渠道| UI["用量、任务与排行<br/>状态栏与刘海摘要"]
    S -->|全部渠道| B["看板与弹窗的额度和余额<br/>套餐设置"]
```

### 谁负责调度

| 入口 | 协作方式 | 需要保持的约束 |
| --- | --- | --- |
| 启动、刷新、重建 | [DashboardRefreshCoordinator](../Sources/AgentVista/App/DashboardRefreshCoordinator.swift) 合并重复请求，管理定时循环。`DashboardStore` 通过 [DashboardDataClient](../Sources/AgentVista/Data/Providers/DashboardDataClient.swift) 执行操作并发布结果 | 重建等待已有的前台刷新结束。重建一旦排队，后续刷新和重复重建都等待它完成 |
| 导入与历史补齐 | `DashboardStore` 发起历史补齐。[LiveDashboardDataClient](../Sources/AgentVista/Data/Providers/LiveDashboardDataClient.swift) 串行调度已启用的来源，导入完成后查询并返回汇总结果 | 若补齐期间仅偏好或额度查询发布了结果，按最新设置再读一次。若前台刷新版本已变化，丢弃旧结果 |
| 选择渠道 | `DashboardStore.selectChannel` 处理全选与空选择，全选和单渠道都向 [DashboardChannelCache](../Sources/AgentVista/App/DashboardChannelCache.swift) 查询缓存和预热状态。需要重查时，客户端按渠道读取已入库的数据 | 选择范围与采集开关独立。切换不会启动导入或 CLI 请求。空选择直接显示空状态 |
| 接收结果 | [DashboardSourceStatus](../Sources/AgentVista/Data/Providers/DashboardSourceStatus.swift) 汇总来源状态。[DashboardPublicationPolicy](../Sources/AgentVista/App/DashboardPublicationPolicy.swift) 判断异步结果应发布、补查或丢弃。`DashboardStore` 在主线程更新可观察状态 | `snapshot` 跟随当前选择，`aggregateSnapshot` 保留汇总。过期请求的错误不能覆盖较新的数据 |
| 查看回复 | 详情界面直接调用独立的 [ReplyTraceService](../Sources/AgentVista/Data/Providers/ReplyTraceService.swift)，按线程选择读取器 | 打开调用链先取元数据，用户查看节点输入或输出时才读取正文。正文仅留在当前详情的内存中 |

### 数据存放与并发边界

- **原始日志和索引只读**。索引帮助发现会话，并提供展示名称、归档状态和父子关系等信息。索引不可用时仍可从文件发现记录。统计导入遵守[字段白名单](#6-事件白名单与隐私边界)。
- **写入串行，按批提交**。[UsageStore](../Sources/AgentVista/Data/Storage/UsageStore.swift) 负责写连接。每个导入批次在同一事务内写入事件、聚合、会话状态和检查点。只有首次插入的用量事件才增加小时汇总。失败时整个批次回滚，下一次从已提交的检查点继续。
- **增量导入期间可查询**。[DashboardReader](../Sources/AgentVista/Data/Providers/DashboardReader.swift) 独占另一个只读连接。SQLite 使用 WAL，每次独立的看板查询以一次读事务核对用量版本，读取需要更新的明细、活动、工作区、会话、额度及库内来源状态。首次读取确定可见的已提交批次，后续提交留到下一次查询。读事务在额度归因、排行、趋势计算和渠道预热之前结束。外部线程元数据和 CLI 观测在事务外准备，Antigravity 元数据取自最近完成的扫描。
- **汇总与单渠道可以交错执行**。客户端各允许一条汇总查询和一条渠道查询进入准备与分析流程。同类请求在读取明细前排队，避免积压多份历史数据。一次只有一个请求准备输入。准备结束就交还读取权，另一类查询可在上一条计算排行时开始读取。排队中的第二条汇总要等第一条分析结束，渠道查询可以先读。详见[并发查询基准](#174-汇总与单渠道并发查询)。
- **重建期间暂停查询**。手动重建和 Codex 日志截断回放先取得写入权，再依次等待汇总、渠道查询结束。清理前必须取得两个查询名额，重建结果分析完成后才一并释放。等待第二个名额时取消会归还第一个名额。
- **普通导入与读取独立排队**。普通导入只在生成结果时申请汇总查询，单渠道读取可以与它的最终分析重叠。只读任务不申请写入权。等待中的操作可取消，Antigravity CLI 请求在队列外运行。
- **看板快照只在内存中保留**。单渠道缓存和线程展示名称也只在内存中使用。用户偏好存入 UserDefaults。应用重启后从已提交的统计数据重新计算看板。

### 重启后首次切换渠道

启动后的历史扫描可与单渠道查询并行。为减少首次切换时的读库和计算开销，`LiveDashboardDataClient.loadInitial()` 为汇总和四个单渠道共同准备一份只读输入，让首次选择能够复用已完成或正在计算的结果。

```mermaid
sequenceDiagram
    participant S as DashboardStore
    participant K as DashboardChannelCache
    participant C as LiveDashboardDataClient
    participant D as DashboardReader
    participant A as DashboardReadSnapshot
    participant W as 单渠道后台任务
    S->>K: 登记首次读取时间
    S->>C: loadInitial()
    C->>D: 按全部渠道准备查询
    D->>D: 在同一事务内读取数据
    D-->>C: 返回只读输入，释放读取权
    C->>A: 计算启动快照
    A->>W: 按渠道预热
    A->>A: 计算汇总，结合来源状态
    A-->>C: 汇总结果和各渠道的预热任务句柄
    C-->>S: 返回首次加载结果
    S->>K: 交接预热任务和汇总版本
    S->>S: 发布汇总
    S->>C: 启动后续刷新
    Note over C,D: 增量导入和查询可并行
    opt 用户选择单渠道
        S->>K: 查询该渠道的缓存与预热状态
        alt 已有可用的同渠道快照
            K-->>S: 立即展示，按需后台更新
        else 对应的预热仍在计算
            W-->>K: 返回该渠道的计算结果
            K-->>S: 通知完成，仍选中时重新检查缓存
        else 无可用结果
            S->>C: loadCached(channel:)
            C->>D: 读取已提交的渠道数据
        end
    end
```

[PreparedDashboardQuery](../Sources/AgentVista/Data/Dashboard/DashboardQueryService.swift) 保存时间窗口、线程元数据及各类查询结果。每个预热任务按渠道筛选用量、活动、会话、生命周期和子代理创建事件，独立计算归属和排行。任务不持有数据库连接，汇总也无需等待预热完成。代价是启动时增加 CPU 和内存开销。具体测量范围见[全量查询基准](#171-全量查询基准)和[首次切换基准](#172-重启后首次切换渠道)。

`DashboardChannelCache` 在主线程管理汇总、单渠道结果和启动预热任务。预热快照绑定首次汇总的发布版本。`DashboardCacheContext` 从查询取值时刻起算，校验本地日、统计日、订阅日期及周期、额度重置时间和套餐推测有效期。跨越这些边界后，切换时直接重查已提交数据，不展示失效的结果。其余快照在版本一致且不足 60 秒时直接复用，版本落后、缓存变旧或时钟回拨时先展示同渠道数据，再后台重查。前台刷新失败提示独立于快照保留，直到新的前台刷新或重建更新状态。读取失败或格式不兼容时，回退展示也必须通过相同的时效检查。

`DashboardStore` 保留汇总、当前选择和普通渠道查询的调度权。切换时只取消旧选择的查询，其他渠道的预热可继续填充缓存。订阅时间、渠道采集开关变化或重建时，同时取消旧查询、取消预热并清空汇总及单渠道缓存。若首次读取在失效后才返回，丢弃该汇总并取消随结果返回的预热任务。普通刷新保留进行中的渠道查询，将更新合并为一次后续重查。

### 渠道与采集

以 Orca 托管的会话为例，[`UsageSourceKind`](../Sources/AgentVista/Models/UsageProvider.swift) 记录具体来源 `.antigravityOrca`，`UsageProvider` 将其归入 `.antigravity` 渠道，`UsageChannel` 保存用户选择查看的渠道集合。停用 Antigravity 采集会跳过该渠道的刷新、重建和元数据读取，已入库的统计仍可查询。

[`UsageDataSource`](../Sources/AgentVista/Data/Providers/UsageDataSource.swift) 约定增量刷新、历史补齐、重建和内存元数据读取。`UsageSources` 优先刷新声明 `publishesEarly` 的渠道，启动时可单独发布这些渠道的结果。普通刷新依次处理 [Antigravity](../Sources/AgentVista/Data/Antigravity/AntigravityUsageSource.swift)、[Codex](../Sources/AgentVista/Data/Codex/CodexUsageSource.swift)、[GLM 和 DeepSeek](../Sources/AgentVista/Data/Accounts/LocalModelUsageImporter.swift)。重建依次处理 Codex、GLM、DeepSeek、Antigravity。两种操作都跳过未启用采集或不在本次请求范围内的渠道。具体步骤见[刷新顺序](#113-刷新顺序)。

新增渠道时，在 `UsageProvider` 和 `UsageSourceKind` 中明确持久化标识与线程命名空间，在 `LiveDashboardDataClient` 注册 `UsageDataSource` 实现。各渠道独立处理计量和去重。若支持调用链，需接入 `ReplyTraceReading`。来源健康展示、额度与套餐规则需按渠道定义。启动时会为 `UsageProvider.allCases` 中的每个渠道创建一个预热任务，新增渠道后应同时验证首次加载的内存占用、切换延迟和常规查询结果的一致性。

### 回复调用链

项目和今日任务通过 `ProjectReplyUsage.traceThreadID` 和回复 ID 定位原始记录。`ReplyTraceService` 按线程前缀选择读取器，Codex 记录来自 rollout，Antigravity 记录来自本地 transcript，GLM、DeepSeek 记录来自本地客户端的数据库或会话文件。读取发生在独立 actor 上，关闭窗口会取消读取，进行中的回复可手动刷新。调用链不改变增量导入、统计结果或检查点。

Antigravity 调用链按 `agy:` 线程前缀路由，元数据阶段只读取 `transcript.jsonl` 中的类型、时间、模型、用量与工具名称，不解码工具参数或正文；索引可用时按父子关系与回复时间范围显示子代理。用户打开节点输入 / 输出后才读取 `transcript_full.jsonl`（缺失时回退到 `transcript.jsonl`），内容只留在详情内存。单工具调用之后的相邻输出标为估算关联，多工具调用不推断输出。各节点不具备精确起止时间时显示时间点，不臆造耗时。

#### GLM 与 DeepSeek 调用链

`LocalModelReplyTraceReader` 按渠道、客户端、会话摘要和轮次摘要定位回复，按请求 ID 去重。每次请求生成一个用量节点，推理、回复文本和工具为其子节点。项目回复列表保留这两个渠道的请求粒度，同轮多次调用同一模型也分别计数。混合模型会话只显示当前渠道的请求与所属工具。

`LocalZCodeTrace` 在同一会话内用 `turn_id` 关联轮次状态、时间和首 Token 延迟，用 `assistant_message_id` 关联消息片段，用 `tool_call_id` 关联工具状态、耗时和退出码。单次请求的首 Token 延迟单独显示。缺少关联表时仍可查看已有用量节点。

`LocalJSONTrace` 使用 DeepSeek CLI 的轮次、步骤和工具调用 ID，兼容两种结果结构。PI 通过 `parentId` 找到对应用户消息，按工具调用 ID 关联结果。步骤时间重建的模型耗时标记为估算，缺少起止时间时保留单点。只有打开「输入 / 输出」时才按节点读取对应的用户输入、文本片段或工具参数及结果。详情不入库，不加载附件。每侧限 32 段、65,536 字符，单段限 16,384 字符。

#### Codex 调用链元数据

`ReplyTraceEvent` 只白名单解码节点类型、ID、线程/回复关系、模型、推理强度、回复阶段、首 Token 延迟、工具名称、状态、退出码、起止时间和用量字段。`item_completed` 的 `started_at_ms` / `completed_at_ms` 用于原始记录区间；`response_item` 的调用与返回按 `call_id` 配对，标记为记录时间估算，返回本身不能证明执行成功。同一回复已有工具节点元数据时优先使用这些节点，避免把 `functions.exec` 等包装调用再次计数；不同回复可分别使用新旧格式。`token_usage_record.usage` 按线程及 `response_id` 去重，只作单点展示，不混入现有累计 Token 统计，不使用 `turn_token_usage` / `thread_token_usage` 累计值。推理阶段不是模型 API 请求，缺少请求起止字段时不估算单次模型耗时。

`task_complete.time_to_first_token_ms` 仅作为对应回复的首 Token 延迟，接受有效非负整数，缺失或异常时不推算；不解释为每次模型请求延迟。`turn_context.effort` 使用枚举白名单并按 turn 关联，主回复页头使用主回复配置，节点使用各自回复配置，未知值不透传。`AgentMessage.phase` 白名单识别 `commentary` / `partial_answer` / `final_answer`，分别显示进度说明 / 阶段性回答 / 最终回答；未知或缺失时保留回复节点与通用名称。

链路缓存命中率使用已加载、去重的 `usage` 节点，以缓存输入之和除以输入之和；不平均百分比，不使用页头按日/周期的 Token 总量或累计快照作为分母，输入为 0 时显示“未记录”。节点详情使用单次用量的相同公式；结果仅代表已加载记录。慢工具排行取有完整区间且非进行中、非单点的工具节点，按单次耗时降序列出前 5 项；并发耗时不求和，失败节点保留，估算耗时继续标记 `≈`。点击排行清除筛选并展开节点层级、滚动到节点和打开详情。

第二批元数据继续仅按需保存在内存。`ThreadIndexRecord` 临时保留经过长度、控制字符与路径检查的 `agent_nickname` / `agent_role`，兼容 `source.subagent.thread_spawn`，并在边关系映射时保留。无索引时从 `session_meta` 的同类白名单读取身份；不用任务标题或对话正文生成代理昵称。子代理分组的模型和推理强度只从该代理已加载节点汇总；多模型列出名称，强度不唯一时不生成单一值。`SubAgentActivity` 的动作及创建时已解析的模型配置、`CollabAgentToolCall` 的协作动作、请求配置、目标线程及 `agents_states.status` 分开展示；状态对象不解码 `message`。已知蛇形与驼峰字段兼容，未知枚举不透传。

`event_msg.token_count.info.model_context_window` 只接收正整数，按回复保留最新有效容量，不解码累计用量用于占用率。`compacted` 只接收 `window_id` / `window_number` 等定位元数据，不读取压缩内容或替换历史；窗口序号是本次主回复最新记录，不是压缩次数。每个回复优先采用去重的 `ContextCompaction` 节点；该回复完全没有此类节点时，才按唯一窗口 ID 回退到 `compacted` 单点记录，避免双重计数。窗口序号只附在原始标记及主回复摘要上，不猜测标记与某个耗时节点的对应关系。压缩数量代表已加载可重建节点；压缩耗时是已完成且有原始起止区间的并集，排除单点、失败和进行中节点。

命令执行白名单增加 `source`、`process_id` / `processId`、`plugin_id` / `pluginId`；同一执行会话只在同线程内按显式进程标识关联，不解析命令或参数。MCP 白名单增加 `pluginId` 和 `readOnlyHint`，布尔 false、缺失和异常值保持区分，界面称为“声明只读”，不作为权限或实际副作用保证。`ReplyTraceDetails` 承载节点检查器与上下文浮层；慢工具、压缩记录、目标子代理和执行会话跳转共用清除筛选、展开层级与定位节点的行为。

命令节点名称优先采用同线程、同回复、同 ID 的 `response_item` 中明确记录的命令工具名（`exec_command`、`write_stdin`、`shell`、`shell_command`、`local_shell`，保留命名空间）；不使用相邻调用或 `functions.exec` 等包装器名称。不具备匹配记录时，`unified_exec_startup` / `unified_exec_interaction` 分别显示 `exec_command` / `write_stdin`，`user_shell` 显示“用户 Shell”；`agent`、未知或缺失来源显示“命令执行（工具名未记录）”。名称补充只修改展示字段，保留原节点的 ID、时间、状态和去重口径，不读取命令正文、参数或输出。

根回复与子代理构成重建层级，不声称是原生 OpenTelemetry trace/span。子代理优先采用节点中的明确线程关联，旧版回退到只读索引中在该回复时间范围内创建的直接子线程；子线程事件限制在主回复的时间范围内，并对关联循环去重。缺失的子代理文件或未知格式提供局部降级提示。首版最多访问 24 个关联线程、每个线程最多 5,000 个节点；文件以 64 KiB 分块读取，每行上限 8 MiB、每文件扫描上限 256 MiB，超限和未写完的行显式提示不完整。原始行仅在解码期间短暂存在，不保存或日志输出正文、参数、命令及工具返回。

`ReplyTraceContent` 复用现有主题，左侧树与时间线使用同一滚动列表，右侧“概览”展示选中节点的安全元数据，模型、推理和回复节点另有按需加载的“输入 / 输出”。时间线表示记录跨度，包含可能重叠的并发节点，不应相加作为回复总耗时；页头总 Token 沿用当前看板查询口径，节点用量展示可覆盖整个回复，二者在按日/周期筛选及子代理记录不完整时不保证相等。

#### Codex 节点输入输出（本地按需正文）

`ReplyTraceNode` 只新增定位字段 `sourceItemID` / `responseID`，正文不进入元数据归约器、统计导入器或 SQLite。用户打开详情标签后，由 `ReplyTraceService.loadContent` 在 actor 上调用独立的 `ReplyTraceContentReader`。先用元数据解码确认文件线程和回复范围，再白名单读取文本字段；同一节点的开始与完成记录去重。切换节点、标签或关闭窗口取消读取并释放当前内容，重新读取不使用持久缓存。

推理与回复输出按显式节点 ID 匹配；模型用量没有完整请求快照，也没有逐条输出关联，故只展示相邻去重 `token_usage_record` 之间的输出片段并显著标注“按记录顺序关联、归属不确定”。输入是在当前回复内、节点开始或本段首次输出之前已记录的上下文，明确不是完整模型输入；不跨线程、回复补齐历史。遇到 `compacted` 清空候选上下文与输出，提示只保留压缩后片段，不解码替换历史。记录缺少标识时不猜测对应节点。

白名单涵盖用户与模型消息的文字、`Reasoning.raw_content` / `summary_text`、原始响应的推理正文及摘要、工具调用文本参数和工具返回文本。加密推理只检查存在性，不解码密文；多模态附件和未知字段跳过，不读取外部文件或 URL。使用纯文本展示，不执行内容；复制仅含当前加载的文本，明确不会复制超限部分。正文可能包含记录已有的代码或路径，但不会主动访问这些路径。

每段最多 16,384 字符，每侧最多 32 段、65,536 字符，达到总限额保留较近片段并提示截断；文件、行限制复用 `ReplyTraceLineReader`，半行、异常行和超限有不完整提示。正文仅在当前详情内存中保留，不写数据库、日志、截图或网络；文档截图与测试仅使用手写匿名内容。

## 4. 工程目录与职责

```text
Sources/AgentVista/
├── App/                 应用入口、生命周期、共享状态、刷新协调
├── Data/
│   ├── Codex/           来源发现、JSONL 解码、增量导入、状态归约
│   ├── Antigravity/     来源发现、增量导入、按需调用链
│   ├── Accounts/        GLM 与 DeepSeek 本机用量、任务名、调用链和独立账户查询
│   ├── Providers/       渠道协议、调度、状态与调用链路由
│   ├── Dashboard/       看板查询、分析和会话查询
│   └── Storage/         SQLite 封装、迁移、持久化和检查点
├── Features/
│   ├── Dashboard/       看板、趋势日历、活动/工作区/模型排行和费用明细
│   ├── MenuBar/         菜单栏、刘海摘要和弹窗
│   ├── Settings/        设置窗口
│   └── Shared/          输出速率说明等共享控件
├── Models/              UI 与查询层共享模型
├── Resources/           App、菜单栏和各服务图标
├── Support/             应用身份迁移、偏好、更新、定价和视觉系统
└── Vendor/Zstd/         压缩历史的精简解码器及许可证
```

主要组件：

| 组件 | 职责 |
| --- | --- |
| `AgentVistaApp` | 组合菜单栏、看板与设置 Scene，注入共享服务 |
| `DashboardStore` | Main Actor 上发布加载、正常、空、过期、失败和不兼容状态 |
| `DashboardRefreshCoordinator` | 合并并发启动与刷新，协调刷新和重建的先后顺序，管理自动刷新循环与菜单栏轮询间隔 |
| `DashboardPublicationPolicy` | 管理发布、前台任务和设置的版本，检查异步结果时效，按需补查汇总 |
| `DashboardChannelCache` | 判断单渠道快照能否复用，管理首次加载、预热结果接收和取消 |
| `CodexSourceDiscovery` | 合并文件系统与线程索引，生成 rollout 清单和来源健康状态 |
| `IncrementalJSONLReader` | 按字节偏移分块读取完整 JSONL 行，不加载整文件 |
| `CodexEventDecoder` | 只解码统计白名单事件和字段，忽略消息正文 |
| `UsageAccumulator` | 将累计计数转换为非重叠 Token 增量 |
| `SessionStateReducer` | 归约活动、归档和子代理关系等正交事实 |
| `CodexImporter` / `CodexRolloutImporter` | 前者串行协调发现、回放与进度，后者处理单文件读取、解码和原子提交 |
| `CodexWorkspaceResolver` / `CodexWorkspaceBindingRepair` | 同步根目录及配置，按文件与事件证据修复工作区绑定 |
| `AntigravitySourceDiscovery` / `AntigravityImporter` | 发现 IDE / CLI / Orca 记录并按来源增量导入 |
| `AntigravityIndexReader` / `AntigravityEventDecoder` | 只读会话索引，提取步骤元数据、用量和调用标识 |
| `AntigravityCLIQuotaReader` / `OrcaQuotaReader` | 查询 CLI 额度与模型，必要时读取 Orca 默认额度记录 |
| `LocalModelUsageImporter` / `LocalModelUsageReader` | 从 ZCode、DeepSeek CLI 和 PI 读取用量，按模型归属和逻辑会话去重入库 |
| `LocalTaskTitles` / `LocalModelReplyTraceReader` | 关联任务名称，按需重建 GLM 和 DeepSeek 各轮的请求与工具节点 |
| `AccountObservationSource` / `AccountAPI` | 独立查询 GLM 套餐与额度、DeepSeek 余额，按服务管理观测时效 |
| `UsageDataSource` / `UsageSources` | 统一渠道操作、采集开关、执行顺序与线程元数据合并 |
| `LiveDashboardDataClient` / `DashboardSourceStatus` | 分别调度导入和查询，汇总来源状态并返回查询结果 |
| `AntigravityQuotaSource` | 管理额度和模型请求的间隔、内存观测、Orca 回退与套餐推测 |
| `ReplyTraceService` / `ReplyTraceReading` | 按线程路由调用链和节点正文请求 |
| `AppIdentityMigration` | 迁移旧版统计库和受支持的偏好 |
| `UsageStore` | 负责 SQLite 迁移、事件提交、聚合、检查点、工作区和来源状态写入 |
| `DashboardReader` / `UsageReader` | 在同一只读事务内取得查询输入和库内来源状态 |
| `DashboardReadSnapshot` | 持有可跨任务传递的只读输入，在数据库 actor 外计算快照、合并来源状态、发起启动预热并按需计算所选渠道 |
| `DashboardQueryService` | 按所选渠道读取用量，协调分析并组装 `DashboardSnapshot` |
| `DashboardUsageHistory` / `UsageEventSlice` | 核对日修订号，共享未变日期的用量与统计小计 |
| `DashboardQuotaQuery` | 固定额度输入，供汇总和单渠道在读事务外共享计算 |
| `SessionQueryService` | 提供不含对话内容的会话筛选与新鲜度查询 |
| `ProjectDetailView` | 展示项目概览、关联目录、任务明细、回复明细，以及任务级和回复级完整 Skill / 工具调用列表 |
| `ProjectDetailWindowController` | 管理锁定原看板的项目详情窗口，以及窗口外侧的非激活悬浮面板 |
| `TodayTaskPanel` | 汇总今日可见任务，并复用详情窗口和回复明细下钻 Token、目录及调用活动 |
| `ModelPricingCatalog` | 为明确支持的模型提供 API 标准价格和等值费用计算规则 |
| `AppUpdateService` | 检查 GitHub Release、下载 DMG 并校验 SHA-256 |

## 5. 本机数据源

### Codex

默认 Codex 根目录为用户目录下的 `.codex`，主要读取：

- `sessions/YYYY/MM/DD/rollout-*.jsonl`：活跃会话。
- `archived_sessions/rollout-*.jsonl`：归档会话。
- 两种目录中的 `.jsonl.zst`：Codex 压缩后的历史会话，使用相同统计口径。
- 最新可识别的 `state_*.sqlite`：线程索引和关系补充。

索引的 `rollout_path` 在压缩后可能仍以 `.jsonl` 结尾；发现时同时匹配现存的 `.jsonl.zst` 路径，包括符号链接别名。`RolloutByteStream` 共用于统计、首条关系元数据和按需调用链读取，支持连续 Zstandard 帧、未知解压大小和校验和；每次提供有界解压块，解码窗口上限 128 MiB，不写解压文件、不联网。截断或校验失败返回读取错误，统计批次不提交。调用链的行长、总量和取消限制按解压后的字节执行。解码器来源、哈希与更新方式见 `Sources/AgentVista/Vendor/Zstd/README.md`。

普通 JSONL 的每次统计读取以发现时的文件大小为上限，读取期间追加的内容留到下一次刷新；边界内尚未写完的行也只在完整后提交。压缩文件仍以解压后的字节偏移读取，不能用压缩文件的物理大小限制解码偏移。

7 天额度与 Token 用量使用同一条本地读取路径，来自 rollout 的 `event_msg.token_count` 记录。应用不启动 Codex app-server，也不发起独立账户额度请求。

来源识别：

- CLI 通常为 `source = "cli"`、`originator = "codex-tui"`。
- Desktop 通常为 `source = "vscode"`、`originator = "Codex Desktop"`。
- 子代理来源可能是结构化对象；按明确的 originator 归入 CLI 或 Desktop。
- 无法确认时保存为 `unknown`，不猜测。

索引读取使用 SQLite 只读模式和短 busy timeout，只提取线程 ID、rollout 路径、来源、模型、时间、归档状态、工作目录及子代理关系等安全字段。工作区名称从 Codex 全局状态的 `local-projects` 读取；同时读取原子写入留下的历史状态快照以恢复已归档工作区，并将名称与根集合派生哈希写入安全目录表。工作区任务列表优先读取 `threads.name` / `threads.title` 作为页面展示名称；任务名称会规范为空白折叠后的单行文本、最多 120 个字符，只在内存中参与看板组装，不进入 AgentVista 数据库或日志。以 `The following is the Codex` 开头的系统上下文模板不会作为名称透传：子任务可由 `agent_nickname`、`agent_role` 或 `source.subagent.thread_spawn` 中的安全代理元数据生成 `Codex 子任务 · <名称>`，Guardian 根据来源元数据优先识别为 `命令权限检查`，不受索引 `name` / `title` 补填（例如 `Guardian review`）或昵称影响，避免升级后历史内部检查进入任务与回复明细；普通任务的同名标题仍正常保留。其余继续使用匿名任务标识。父子关系优先读取 `thread_spawn_edges.parent_thread_id`；索引未保留历史边时，只白名单解码子线程首条 `session_meta` 中的线程 ID、父线程 ID 和创建时间。看板按根线程聚合主任务与所有层级的子代理，并用子线程创建时间匹配父线程的 `spawn_agent` 调用所在回复；缺少该活动事件时，回退到创建时最近启动的父回复。匹配会递归到根主回复，Token、模型以及 Skill / Tool 调用一起汇总；生命周期只使用原线程与原回复的事件，不把子代理完成、中断或回滚状态映射给父回复。多模型按稳定名称顺序展示。关系缺失或成环时保留原线程，Guardian 仍按内部任务口径隔离。不得读取第一条用户消息生成名称。索引异常会降级文件发现，而不是阻断全部导入。

### Antigravity

`AntigravitySourceDiscovery` 在以下数据根目录下查找 `brain/<uuid>/.system_generated/logs/transcript.jsonl`。前台扫描选择本地今日修改的日志和最近修改的一份日志，历史扫描覆盖全部会话。

| 来源 | 数据根目录 |
| --- | --- |
| IDE | `~/.gemini/antigravity/` |
| CLI | `~/.gemini/antigravity-cli/` |
| Orca 托管会话 | `~/Library/Application Support/orca/agy-sessions/<app_data_dir>/` |

每个根目录下的 `conversation_summaries.db` 以只读方式补充标题、工作区、父子关系和状态。Orca 数据按 `app_data_dir` 过滤。索引缓存同时检查数据库和 WAL 的修改时间与大小。有 WAL 却缺少共享内存文件时跳过索引，避免 SQLite 在来源目录创建文件。缺少索引仍可导入日志。

额度另走 CLI 查询路径。`AntigravityCLIQuotaReader` 依次检查 `~/.gemini/bin/agy`、`~/.local/bin/agy`、`/opt/homebrew/bin/agy`、`/usr/local/bin/agy` 和应用进程的 `PATH`。Orca 的备用额度来源为 `~/Library/Application Support/orca/orca-usage-readings.json`。两者都不参与 Token 导入。

### GLM Coding Plan 与 DeepSeek

`QuotaProvider` 区分 Codex、Antigravity 和 GLM 的百分比额度。`DeepSeekBalance` 作为独立金额随快照传递，支持单渠道查询和预热投影。

`AccountAPI` 使用独立的临时会话。GLM 向用户所选的 `open.bigmodel.cn` 或 `api.z.ai` 查询额度，DeepSeek 仅请求 `https://api.deepseek.com/user/balance`。每次仅发送当前服务的 Bearer 密钥，不跟随重定向，不使用 Cookie 或 URL 缓存。`AccountCredentialStore` 在 `~/Library/Application Support/AgentVista/` 分别以 `0600` 权限保存 `glm-credential.json` 和 `deepseek-credential.json`，加载和保存均校验服务身份。密钥不写入偏好、数据库或日志。

`DeepSeekBalance` 读取 `is_available` 与 `balance_infos[].total_balance`，按 CNY、USD 分别显示，不换汇、不合并、不推算百分比或重置时间。上次成功观测 5 分钟后从展示中移除。

`GLMQuotaReader.parse` 解析 `data.limits[]` 或顶层 `limits`，按[智谱 ZCode 额度接口说明](https://github.com/zai-org/zcode/blob/main/docs/coding-plan-quota-remaining-api.md)识别周期。`TOKENS_LIMIT` 且 `unit=3, number=5` 为 5 小时模型额度，`TIME_LIMIT` 且 `unit=5, number=1` 为每月 MCP 调用额度。两者分别按已用百分比 `percentage` 计算剩余值。未知周期忽略。仅对缺少单位和数量的旧版模型额度兼容 `window` 及重置时间推断。

5 小时窗口明确返回已用 0% 且未返回重置时间时，显示剩余 100% 和「未提供重置时间」。这条观测只保留 5 分钟，由 `DashboardDisplayClock` 在到期时触发更新。该有效期不参与倒计时。若接口提供的重置时间格式不合法或已过期，仍丢弃该条目。

`GLMPlanLevel` 从额度响应中与 `limits` 同级的 `level` 读取 Lite、Pro 或 Max。每个有效的 GLM 窗口都携带相同套餐等级，窗口过期、账号切换或关闭查询时一并移除。看板、菜单栏弹窗、状态栏提示、订阅设置和连接测试复用这一结果。缺少或无法识别的等级不影响额度解析，不按百分比或 MCP 次数反推，不改变历史用量的模型计费。

`QuotaWindow.monthly` 使用独立的 `glmMonthly` 开关。快照 id 为 `glm-<region>-<window>`，`group` 为 `GLM Coding Plan`，`observationSource` 为 `GLM API 最近观测`。

## 6. 事件白名单与隐私边界

Codex 导入器使用以下记录生成标准化事件。

- `session_meta`：线程 ID、来源、格式版本、工作目录等会话上下文。
- `turn_context`：当前 turn、模型和 `workspace_roots` 根目录组合。
- `event_msg.token_count`：累计 Token、套餐和额度窗口。
- `task_started`、`task_complete`、`turn_aborted(reason: interrupted)`、`thread_rolled_back`：生命周期事实。
- 经白名单识别的 Skills / Tools 活动类型、名称、时间、线程和当前回复标识。

Antigravity 导入器识别 `USER_INPUT`、`PLANNER_RESPONSE` 和 `GENERIC`。它读取类型、步骤序号、时间、状态、模型、用量与允许的工具字段，使用 `USER_INPUT` 的步骤序号标识回复。

以下内容不进入后台统计。工具路径例外见下文，节点正文的按需读取见[回复调用链](#回复调用链)。

- Prompt、用户消息、模型回复、摘要和推理正文。
- 工具输入输出、文件内容和项目代码。
- `auth.json`、凭证和认证信息。
- 第一条用户消息，以及展示名称之外的线程内容或预览。

工作目录、项目根路径和 Codex 会话自带的 Git 元数据会临时参与本地身份识别；后台导入不访问这些工作目录，也不启动 Git 子进程。禁止持久化或上传原始 Git remote 和完整路径，仅保存派生哈希、安全展示名和根目录数量。

Antigravity 采集模块仅对文件/目录类工具读取 `Path`、`DirectoryPath`、`SearchPath` 字段，在内存识别 Skill 和已知本地工作区布局；不读取其他工具参数或工具返回，不保存完整路径。该采集器已接入应用刷新、看板和设置；关闭采集保留已导入统计。

应用自有数据库位于：

```text
~/Library/Application Support/AgentVista/AgentVista.sqlite
```

Codex 周额度只读取 rollout。Antigravity 的联网查询通过本机 `agy` 获取额度和可用模型。GLM 和 DeepSeek 在开启相应联网查询或测试连接时，使用用户为该服务配置的密钥查询账户。应用不读取其他工具的认证文件。检查或下载更新会访问 GitHub Releases。上述操作不上传本地统计、会话内容或项目数据。

## 7. Token 统计口径

### GLM 与 DeepSeek 本机用量

后台导入时，`LocalModelUsageReader` 只解码计数、身份与调用链元数据。`LocalModelUsageImporter` 按模型把记录写入 `glm` 或 `deepseek` 渠道。仅统计本机可见的调用，不推算其他设备或账户总用量。额度与余额 API 不提供这里的用量明细。

| 本机来源 | 读取的事件 | 去重与口径 |
| --- | --- | --- |
| ZCode 的 `~/.zcode/cli/db/db.sqlite` | `model_usage` 中状态为 `completed` 的 GLM 请求 | 以请求行 ID 去重。输入包含缓存读取，输出包含推理。`turn_usage` 的汇总数字不参与计量 |
| DeepSeek CLI 的 `~/.dsh/sessions/` | Zstandard 压缩事件流中 `assistant/message` 的 `data.usage`，按 `data.message.source.model` 归类 | 用会话与消息 ID 去重，`time` 为毫秒。DeepSeek 样本总量为输入、输出、缓存读取与缓存写入之和。跳过流式片段和重复回放。该目录也包含其他厂商的模型 |
| PI 的 `~/.pi/agent/sessions/` | 助手消息 `usage` 中的输入、输出、缓存读写与总量 | 仅接收 GLM 和 DeepSeek 模型。优先采用 `responseId`，缺失时使用消息 ID。跳过失败、中止和零用量消息 |

`LocalTaskTitles` 为 `UsageThreadMetadata.displayTitlesByThreadID` 提供名称。ZCode 用 `session.id` 精确关联 `session.title`，DeepSeek CLI 读取最新的 `session/title.data.title`，PI 读取 `session_info.name`。缺少 PI 名称时只读查询 Orca 的 `agent-session-domain.db`，限 `agent_session_records` 中 `provider = pi` 且 `providerHandleChain[].handle.nativeId` 与已扫描文件路径一致的记录。优先采用 `conversationName`，其次采用 `providerConversationTitle`。同一路径对应多个不同名称时不选用该索引记录。索引缺失或不可用时保留本机用量。标题折叠空白并限 120 字符，内存缓存独立检查索引及 WAL 变更。只有名称变化时刷新展示，不改写调用计数或检查点。

同一客户端的同一会话可有多个文件版本。首次扫描按会话和调用 ID 合并，后续复用文件签名未变化的结果。ZCode 额外跟踪 SQLite WAL，DeepSeek CLI 支持普通 JSONL 与 `.zst`、`.zstd` 压缩文件。只处理完整行，不推算缺失的耗时。缓存写入归为未命中输入，明确的总量用于判断输入是否已包含缓存。无法核对的计数不入库。

导入器按渠道和逻辑会话生成检查点，内容指纹涵盖模型、调用 ID、轮次、时间、工具活动、项目和各类计数。重启或重复刷新时跳过指纹相同的会话。变化的会话和对应小时汇总在同一事务中替换。重建时只处理已启用的渠道，读取失败保留该渠道上次已提交的记录。PI 仅是本机文件来源，不单独统计。ZCode、PI 和 DeepSeek CLI 的记录各自按来源去重，不按接近的调用时间猜测跨客户端重复。

GLM 估算使用内置美元价表。DeepSeek 汇总按高峰时段美元参考价估算并标注近似值。两者均不使用额度或余额反推 Token。

### Codex 累计快照

rollout 中的 `total_token_usage` 是线程内累计快照，不能逐行相加。每个线程保存上一份计数，先计算正增量：

```text
delta_input     = current.input     - previous.input
delta_cached    = current.cached    - previous.cached
delta_output    = current.output    - previous.output
delta_reasoning = current.reasoning - previous.reasoning
```

第一份有效快照相对零值计算。若任一累计分量回退，则开启新的计数分段，并把当前快照相对零值计算，避免负增量。

界面使用四类互不重叠口径：

```text
未缓存输入 = max(delta_input - delta_cached, 0)
缓存输入   = max(delta_cached, 0)
可见输出   = max(delta_output - delta_reasoning, 0)
推理输出   = max(delta_reasoning, 0)
总量       = 未缓存输入 + 缓存输入 + 可见输出 + 推理输出
```

`last_token_usage.total_tokens` 只可用于诊断，不作为聚合依据。所有 Token 在存储层使用 `Int64`，转换到 UI 的 `Int` 时执行溢出保护。

模型归属优先级：最近的 `turn_context.model`、线程索引模型、`Unknown Model`。跨模型切换产生的增量归属到当前 Token 快照对应模型。

Codex 增量按 `turn_context.turn_id` 归属到当时的回复。生命周期事件提供开始、完成、中断或回滚时间。

### Antigravity 单步用量

`PLANNER_RESPONSE` 的计数已经是单步值。`input_tokens` 和 `cache_read_tokens` 分别计入未缓存输入与缓存输入。将 `thinking_tokens` 限制在 0 到 `output_tokens` 之间，作为推理输出，剩余输出计入可见输出。四项相加得到总量。模型沿用最近一步明确记录的值，缺失时为 `unknown`。

`USER_INPUT` 以 `step-<step_index>` 开启新一轮回复。同一轮可以有多次模型步骤。导入器以线程、步骤序号、观测时间和模型生成用量指纹，工具事件还区分同一步内的调用序号、活动类型和名称。工具 `read_file` 的路径符合 `skills/<名称>/SKILL.md` 时，同时记录对应的 Skill 调用。

### 回复归属与耗时

Skills / Tools 活动按 `(thread_id, turn_id)` 归入线程内回复。查询层把子线程的 Token、模型和调用活动映射到实际创建它的父回复，但状态与耗时只使用父回复自身的生命周期事件，避免已完成子代理覆盖仍在运行的父任务。模型调用以 `(thread_id, turn_id, model)` 去重，同一调用产生的多条 Token 增量只计一次，合并进主回复的子代理 turn 则各自计数。没有明确 turn 的历史 Token 保留在任务总量中，没有明确 turn 的活动不进入回复调用明细，二者都不会被猜测归属。

回复的 `subagentCount` 复用相同父回复映射，按当前统计范围内贡献用量的可见子线程 ID 去重，包含嵌套子代理；同一子线程多次上报用量或包含多个 turn 仍只计一次。没有用量、无法明确归入该回复及内部“命令权限检查”线程不计入数量。子代理独立回复下钻使用自身原始用量，不将自己计为 Subagent。该字段仅在查询时计算，不增加持久化字段或触发历史重建。

顶部周期用量同时汇总回复生命周期耗时，复用任务耗时的区间截取逻辑：今日、7 日、30 日与订阅周期使用各自 Token 查询的起始边界，累计不限起始时间，结束均截到当前时间。仅会话中明确活跃的未完成回复延伸到当前时间；子代理不重复计时，多个独立回复的并行耗时相加。顶部今日、7 日、30 日和累计耗时直接取对应项目用量的汇总结果，订阅周期也调用同一项目汇总逻辑。仅统计该范围内有 Token 事件的可见任务回复，排除“命令权限检查”等内部任务耗时（仍保留其 Token），并沿用项目归属及回复去重规则；缺少有效生命周期记录时显示 0m。

### 输出速率

`OutputTokenRate` 的分子为可见输出与推理输出之和，两者是已标准化的互斥分量，推理只计一次；未缓存输入和缓存输入不参与速率。分母沿用回复生命周期累计耗时（秒），包含等待和工具执行，不解释为模型纯生成速度。

状态栏取最近一次有用量记录且耗时有效的已完成回复，按全回复汇总，不限制近一分钟；无有效记录显示“—”，已有结果保留到下一次有效回复完成。子代理输出沿用父回复归属，分母只取父回复耗时。任务与回复详情按所选范围的输出和耗时计算，任务使用输出总和除以耗时总和，不平均各回复速率；缺少完整耗时或存在未归属回复的 Token 时显示“—”。有有效耗时但输出为零时显示 0。

该指标从现有分类 Token 和生命周期记录计算，无需修改数据库或重建历史。今日总 Token、任务与回复总量、费用估算仍使用完整 Token 分类。

## 8. 套餐与额度语义

### Codex 套餐与周额度

Codex 套餐解析保留原始值和是否推断标记。设置页和当前套餐共用以下名称。

| 原始值 | 展示值 |
| --- | --- |
| `free` | Free |
| `go` | Go |
| `plus` | Plus |
| `prolite` | Pro 100 |
| `pro` | Pro 200 |
| `promax` | Pro 500 |
| `team`、`business` | Business Standard |
| `self_serve_business_prolite` | Business Premium |
| `self_serve_business_usage_based` | Business 按量计费 |
| `enterprise`、`ent26`、`hc_consumption`、`law`、`finserv` | Enterprise |
| `enterprise_cbp_automation` | Enterprise 自动化 |
| `enterprise_cbp_usage_based` | Enterprise 按量计费 |
| `edu`、`education` | Edu |
| `edu_plus`、`edu_pro` | Edu Plus、Edu Pro |
| `sci`、`sci_plus` | Academic Researchers、Academic Researchers Plus |

解析时忽略首尾空白和大小写，保留原始标识。旧数据按[Codex 官方套餐标识](https://github.com/openai/codex/blob/main/codex-rs/protocol/src/auth.rs)重新解析，无需迁移。未知或缺失值在存储中沿用推断 Free，界面不把它视为已确认的 Free 账户。

当前套餐取查询时点之前（含该时点）最近一次明确识别的 Codex 用量或 7 天额度记录。先查询 `usage_events`，再查询 `quota_snapshots` 中时间更晚的周额度记录。同一时间优先用量记录。套餐不受看板渠道筛选影响，只有额度更新时也能切换档位。没有明确记录时显示「未检测到套餐」，对比列表不高亮任何档位。参考价格随应用更新，识别套餐不发起网络请求。

额度按 `limit_id = codex` 和 `window_minutes = 10080` 匹配，不依赖 primary / secondary 顺序。Spark 等模型专属额度池和其他窗口不进入 Codex 账户额度。

数据源提供已用百分比，标准化为：

```text
remaining = clamp(1 - used_percent / 100, 0, 1)
```

重置时间已过但没有新观测时，不推断额度恢复为 100%；对应额度从可信展示中移除并记录问题。

### Antigravity 额度与套餐推测

启用 Antigravity 的「联网查询」后，应用通过本机 `agy` 查询额度与可用模型。这项设置独立于本机会话采集。子进程在独立进程组中运行，输出上限为 512 KiB。应用不通过 shell 执行命令，不直接读取认证文件。

| 命令 | 最短请求间隔 | 超时 | 用途 |
| --- | --- | --- | --- |
| `agy usage --json` | 60 秒 | 15 秒 | 按额度池分别读取 `5H` 和 `7d` 的剩余比例、重置时间 |
| `agy --output-format json models` | 10 分钟 | 5 秒 | 辅助判断只有 Gemini 周额度窗口的套餐 |

**额度来源**取决于 CLI 查询的结果。

- 查询成功时使用本次返回的有效窗口。即使结果为空，也不补入旧值或 Orca 记录。
- 查询失败时，可只读 `orca-usage-readings.json` 中默认 Antigravity 账户的已知额度池观测，界面标注来源和时间。该账户可能与 CLI 当前账户不同，两个来源不合并。
- 过期、无效或缺失的窗口不推断为满额。CLI 输出和 Orca 原始 JSON 不写入数据库或日志。Antigravity 额度不参与 Codex 额度曲线或 Token 归因。

**套餐推测**只使用有效的 CLI 观测。`agy usage --json` 不返回订阅名称。存在 Gemini 5H 窗口时提示「可能为 Pro / Ultra」。只有 Gemini 周窗口时显示「周额度套餐」，若模型列表包含 Neon 或 Carbon，则提示可能为 Pro / Ultra 或企业套餐。模型权限存在重叠，不能据此确认具体套餐。

界面标注推测来源，用户手动选择优先。推测依据最多保留 10 分钟，额度窗口重置时提前失效。应用不持久化模型列表，也不使用 Orca 缓存推测套餐。手动选择只影响显示，不修改 Antigravity 配置或统计。

设置展示美国参考价。个人套餐参考 [Google AI 官方价格](https://gemini.google/us/subscriptions/)，团队与企业套餐参考 [Antigravity 官方价格](https://antigravity.google/pricing/)。团队价格区分年付与月付，企业按量计费，试用价格因活动而异。

### 账户查询刷新

`AccountObservationSource` 遵循 `QuotaObservingSource`，与 Antigravity CLI 额度共用刷新触发点。`LiveDashboardDataClient.updateQuotaObservations(in:)` 并发刷新，单个账户的自动查询间隔至少 60 秒。更换密钥或区域会清空上次观测并立即查询。GLM 失败时只保留未过期的观测。关闭查询或移除密钥后清空对应账户的观测。

`refresh()` 的返回值表示有效快照相对上次刷新后的状态是否变化，因此两次刷新之间过期的观测也会触发一次重发布。GLM 额度不持久化，不参与 Codex 额度曲线或 Token 归因。

### 渠道筛选与查询缓存

快照提供按来源的周期用量和累计 API 等值费用，普通汇总保留全部来源；Codex 额度曲线和每 1% 的 Token 归因仅使用 Codex 事件。看板和菜单栏弹窗的额度区对 `DashboardStore.aggregateSnapshot` 应用看板显示设置，渠道查询中、用量为空或取消全部渠道时仍保留该区域。状态栏与刘海摘要使用所选渠道的快照和状态栏显示设置。

渠道视图以 Codex、Antigravity、GLM、DeepSeek 四个独立按钮控制，默认全选，选择保存在 `usage.channels.<provider>`。周期、趋势、模型、活动和项目跟随渠道。看板与菜单栏弹窗的额度和余额独立于用量筛选。

[启动预热与缓存](#重启后首次切换渠道)沿用常规查询的账户套餐口径。Codex 预热复用汇总中的周额度、消耗和每日归因。Antigravity 仅展示自身的额度池及套餐提示，排除 Codex 额度曲线、每日归因、消耗和异常提示。

常规单渠道查询由 SQLite 筛选来源，复用最近一次汇总的内存线程元数据。查询不含 Codex 的渠道时，只为套餐定向读取最近一次明确观测。后台刷新期间保留正在等待的渠道查询，多次更新合并为一次后续查询。

### Codex 额度变动与 Token 归因

每日额度变动记录复用 `quota_snapshots` 的持久化观测，不增加表或修改导入检查点。查询按时间合并重复观测，仅在剩余比例与前一条有效观测不同时新增记录；首次观测、额度持平期间的 Token 增长以及单独的重置时间或套餐变化都不生成变动记录。后台仍保存并读取每次观测，以便发现下一次额度变化；同时间冲突、无效或已过期的观测中断匹配。历史过期窗口仍可展示其当时有效的记录。重置时间以当前窗口的固定首条观测为基准，允许最多 60 秒的时间戳波动（本地观测显示秒级抖动），不逐条滑动基准，且不得跨越基准重置时刻；该容差同时用于重复观测合并、变动分类与 Token 匹配。额度变化同时伴随超出容差的重置时间变化时仅标注“重置时间变化”，不据此断言真实周期或套餐变更。

每日每 1% Token 估算采用同一统计日、同一重置窗口及同一套餐内的本机 Token 正增量总和，除以匹配区间消耗的额度百分点之和（加权比值，不对各区间比值求算术平均）。Token 区间为前一基准观测之后、当前额度下降观测时刻及之前；额度持平时保留基准以覆盖取整平台期。跨天、重置、套餐变化或额度回升重新建立基准，不估算跨边界消耗；零 Token 或零消耗区间不参与估算。没有有效样本显示“样本不足”。日历与每日趋势明细共享展示，额度变动记录时间按客户端当前时区显示，并包含月日以区分本地跨日记录；每日统计仍按 UTC 日期归属。明细使用固定尺寸的原生弹窗，仅保留弹窗整体的一层滚动，额度记录和模型明细展开后随整体滚动，不设置嵌套滚动区；额度变动记录标题整行（含文字和空白）可点击展开或收起，避免展开、收起或数据刷新触发原生弹窗尺寸动画及其重入崩溃。结果受本机数据覆盖、多设备用量、观测延迟及百分比取整影响，不代表固定兑换比例。

区间额度消耗以一份完整的 7 天额度为 100%。查询将同一重置窗口、同一套餐下相邻有效观测的剩余额度降幅记在后一条观测的时刻，独立于本机 Token 事件。持平或回升计入 0，重置、套餐变化或无效观测后重新建立基准。区间内有可比观测时显示累计百分比，跨周期允许超过 100%，缺少可比观测时显示「—」。今日任务和周期概览沿用本地日历边界，趋势与日历的日、周沿用 UTC 边界，订阅周期沿用用户设置的起点。计算复用已存额度观测，无需迁移或重抓。

### 菜单栏 Codex 额度趋势曲线

弹窗默认显示与看板一致的本地「今日额度消耗」。展开趋势并切换至「7 日」时，用同一份消耗记录按曲线的最近 168 小时汇总，包含恰好落在起点的观测降幅。

弹窗从共享快照提供“今日 / 7 日”额度趋势切换，默认显示客户端当前时区从今日零点到现在的有效周额度观测；7 日视图展示最近 168 小时内的有效周额度变化，保留历史周期、消耗与回升。两个视图的横轴均从所选范围内首个保留节点开始，避免观测前留白。图表叠加本机 Token 曲线：保留每段首条额度观测作为基准，此后仅在剩余额度变化时新增节点，额度持平期间继续累计 Token 并在下一次额度变化节点展示；重置或明确的套餐变化后从零重新累计。同一时刻优先采用明确的套餐记录；重置时间不变时，缺失套餐而推断出的 Free 不改变周期。左轴为剩余额度百分比，右轴为该周期累计 Token，悬停时显示两个原始值，并在同一周期内对比图中上一节点，展示额度减少的百分点与 Token 增量；额度回升单独标记，跨周期和所选范围首点不计算差值。曲线只表达本机记录和观测时点，不代表账户跨设备完整用量。同时间相同观测去重，额度和 Token 曲线均按保留的观测节点连续绘制，跨越观测间隔或周期边界时也不分段、不另画虚线；曲线使用单调平滑插值，避免折线拐角和百分比过冲。冲突、无效观测或已过期重置点仍不会生成节点，节点之间的连线仅用于展示趋势，不推断额度变化发生的具体时刻。历史观测以其观测时刻判断有效性，不因当前已过期而丢弃，不补造边界、重置后 100% 或最新观测之后的数据。悬停详情位于固定高度卡片内。

## 9. 会话与活动状态

Codex 会话分别保存以下状态。

- 活动状态：`running`、`completed`、`interrupted`、`rolledBack`、`unknown`。
- 归档状态：`active`、`archived`。
- 子代理关系状态：只保存 Codex 明确提供的值，例如 `open`。

主展示状态由查询层按“已归档、运行中、已中断、已回滚、已完成、未知”派生。归档不覆盖最后活动事实；子代理关系 `open` 不等于任务正在运行。

历史记录可能乱序导入。Reducer 只接受时间更新的事件；同一时间使用稳定事件键决定顺序。最后明确事件为 `task_started` 且没有结束事件时仍保存 running，连续 5 分钟没有新记录只标记为 stale，不擅自推断完成或失败。

Antigravity 的 `USER_INPUT` 开启新回复，前一轮仍未结束时标记为中断。无工具调用且状态为 `DONE` 或缺失的 `PLANNER_RESPONSE` 结束当前回复。单次工具错误不会使整轮回复失败。索引确认会话空闲且更新时间不早于最后一条记录时，导入器可将未结束的回复标记为中断。

各渠道共用 Skills / Tools 活动事件表。GLM 和 DeepSeek 的本机导入器将已识别的工具调用写为 `.tool` 事件。查询层按今日、7 日、30 日和累计范围生成调用次数排行。Skill 名称若符合 `namespace:detail`，查询层会先读取所选范围内的全部 Skill 计数，再以第一个冒号前的命名空间分组、汇总总调用次数，最后对分组结果应用 Top 20；细分名称与未带命名空间的同名调用分别作为明细和“直接使用”展示。Tools 仍按完整名称直接应用 Top 20。带有明确 `turn_id` 的活动还会在查询层按线程和回复聚合；同名活动展示一次并附带调用次数，列表不限制种类数量。

## 10. 工作区识别与关联目录

Antigravity 优先采用会话索引的 `workspace_uris`，只接受本地文件 URL，排除 Orca 的 `chat-scratch`。索引没有工作区时，从允许的工具路径中识别 `Documents`、`Developer`、`Projects`、`workspace`、`workspaces` 和 `orca/workspaces` 下的项目。Orca worktree 可显示仓库名，缺乏同一仓库的证据时仍按不同目录统计。索引后来补齐工作区时，采集器会重新导入该会话以修正历史归属。

Codex 原始用量的工作区信息来自每次 `turn_context` 的 `workspace_roots`。根目录集合先排除当前 Codex 数据根下 `visualizations/YYYY/MM/DD/UUID` 形式的辅助输出目录，再标准化、去重和排序；会话元数据自带仓库 remote 且能明确对应单根目录时使用仓库指纹，其余根使用路径哈希，再生成稳定工作区 ID。同一仓库的主目录、关联 worktree 和已删除但在会话元数据中保留 remote 的 worktree 可据此合并；缺少仓库信息或确定的 Codex 项目关联时，不同根目录组合仍保持独立。后台导入不会为识别仓库而访问记录中的工作目录，因此不会因 Git 探测触发 macOS 的目录授权弹窗。完整根路径只在解码和匹配时短暂使用，不进入数据库。

查询展示优先读取当前 `.codex-global-state.json` 的 `thread-project-assignments`，按任务关联的本地项目 ID 哈希匹配当前配置；任务自身的明确关联优先于父任务，未单独关联的子代理沿明确父子关系继承最近的项目关联，并防止关系循环。关联只在内存中用于四周期排行、趋势、任务、回复、子代理和耗时的统一归属，不改写 Token 事件或检查点；移动任务后缓存加载和刷新即可同步历史用量。只接受当前状态中存在的本地项目，排除其他主机、非本地项目和 `projectless-thread-ids` 中的旧关联；不从备份或临时快照补回已移除的任务关联。缺少有效任务关联时保留原有根目录和工作目录回退规则。

展示名优先使用 Codex 全局状态 `local-projects` 中与根集合匹配的工作区名称，例如双根目录组合显示为 `open-api`，而不是 `guide-performance + retail-sales`。读取器按 `local-projects` 的固定项目 ID 合并当前状态、备份和原子写入遗留快照；当前状态优先，历史版本按项目更新时间选择，同时保留各版本根集合用于匹配。匹配到的名称写入 `workspace_catalog`，所以工作区归档或临时状态文件被清理后，后续重建仍能恢复名称。只有无法找到元数据时才回退到根目录末级名称组合。若旧记录没有 `workspace_roots` 但会话有工作目录，则在原始事件中保存工作目录推测身份并设置 `isInferred`，缺少明确任务关联时，查询展示按目录派生 ID 优先关联项目配置，其次匹配已确认工作区的目录 ID 或仓库指纹；唯一匹配时统一汇总，无法唯一确定时以工作目录名称展示，不单列“推测”类型。仅在两类信息都缺失时归入“未识别工作区”。复制历史产生相同用量指纹但携带不同工作区证据时，存储层按“确定工作区 > 工作目录推测 > 未识别”更新归属，同时不重复累计 Token。

工作区是一级统计边界：每个累计 Token 正增量仍保存当时 turn 的工作区。查询时，已确定属于同一个 Codex 项目的历史根集合映射到固定项目 ID，展示最新项目名称、关联目录数量和目录集合；没有新增用量也会在手动或自动刷新后更新。配置只持久化项目 ID 哈希、目录 ID 哈希、末级目录名称和更新时间；旧根集合绑定在重启与全量重建后保留。历史 Git 指纹与当前解析结果不一致时，刷新会对尚未绑定的来源文件只解码会话 ID、turn ID、根集合和事件类型，并核对原 Token 事件的字节位置后补充关联；不改写用量、Token 总量或导入检查点。含可视化辅助目录的历史记录按原事件字节位置、线程与 turn 核验后，通过持久化别名关联到排除辅助目录后的工作区；Token 事件与检查点保持不变，普通 UUID 业务目录和真实多根组合不受影响。同一来源与配置未变化时不重复扫描。缺少明确任务关联且根集合对应多个 Codex 项目时不自动选择归属，也不按名称或目录重叠推断关联。同一个 `retail-sales` 目录被单目录工作区和多目录工作区同时使用时，会分别形成两份工作区明细，不因目录相同而合并。拥有完全相同根目录集合的两个自定义工作区可通过任务的明确项目关联区分；缺少该关联且 rollout 没有项目 ID 时，仍无法仅凭 turn 进一步区分。

查询层会修复同一个单目录工作区在历史上被拆成“路径身份”和“Git 仓库身份”的情况：仅当两个确定工作区名称相同、根目录数均为 1，并共享同一个项目路径派生 ID 或仓库指纹时，四周期排行、趋势、目录、任务和回复才映射到同一代表工作区。代表身份优先选择带仓库证据的记录。不同项目路径、不同仓库、多根工作区或未识别工作区即使同名也不会因此合并；推测记录通过前述目录归属规则单独解析，避免仅凭展示名误归属。

已经人工确认的历史临时工作区使用 `workspace_aliases` 保存“来源工作区派生 ID → 目标工作区派生 ID”的显式别名。查询层在自动身份图之后解析别名链，检测到循环时忽略该链，并以最终目标工作区的名称、根目录信息和 ID 展示合并结果。别名不保存完整路径、任务名称或对话内容，也不属于全量重建的清理范围。

Guardian 的“命令权限检查”属于内部任务：其 Token 保留在工作区的真实用量中，但线程及 turn 不计入可见任务数、回复数或最后活动时间。主排行、详情顶部卡片、任务明细和回复明细共用这一口径。

目录展示优先使用最新项目配置，缺少配置时回退到所选时间范围内会话记录的工作目录，并采用安全派生标识。项目详情、今日任务详情及目录数量使用同一目录集合；配置已移除的历史工作目录不再追加到当前关联目录中。目录列表只包含 ID 与展示名，不附带 Token、占比、任务数、回复数或活动时间。导入记录中的 `project` 来自会话起始 `cwd`，只表示会话工作目录，不能证明实际操作了哪个目录；因此不作为目录消耗对外展示，不按目录均分或重复计算项目用量。

- 优先使用 Codex 会话已有的 Git remote 生成仓库指纹，不读取项目目录中的 `.git`。
- 同一 Git 仓库的不同 worktree 在会话带有相同 remote 时可合并统计。
- 缺少仓库信息的目录使用路径派生标识。
- 数据库只保存目录 ID、展示名、可选仓库指纹，以及工作区 ID、Codex 工作区名称和根目录数量；不保存原始 remote 或完整工作区路径。

看板按四个时间范围展示项目 Token、占比、项目数量、关联目录数量和总量。已关联 Codex 项目的排行行显示最新配置根目录数量及目录名称，缺少配置时显示历史根数量及本期记录的工作目录；点击项目行会打开独立详情窗口。今日任务页直接从今日项目排行展开可见任务，进行中状态优先，相同状态按最后更新时间倒序；点击任务直接打开合并用量与详情的独立窗口，包含四类 Token、API 等值费用、模型与 Skills / Tools 调用、回复数、项目相关目录和回复明细。今日任务详情通过本地鼠标事件监听在点击主窗口时关闭，并消费该次点击以避免触发底层控件；关闭时移除监听，鼠标移出不会关闭。项目详情打开期间原看板仍忽略鼠标事件，拖动详情窗口时原看板同步移动。

项目详情分为三个标签：

- **概览**：在“关联目录”中展示当前配置目录的名称，缺少配置时回退到会话工作目录；不展示目录用量或用量占位符。另展示项目 Token、全局占比、根目录数量、任务与回复数量、四类 Token 构成和近 7 日趋势；任务列表只在任务明细中展示。
- **任务明细**：支持搜索任务，子代理聚合到根主任务，默认按最后一条消息时间倒序，也可切换为 Token 用量排序；点击任务行会记录所选任务并切换到回复明细。
- **任务下的子代理**：在任务明细中按明确父子关系归入根主任务下方，缩进展示；嵌套子代理同属根主任务，不混入其他任务。在所选时间范围内，按原始子线程单独展示用量、回复、模型与 Skills / Tools，复用任务行及悬浮卡，支持搜索、排序和点击筛选独立回复。搜索子代理时保留所属主任务上下文。渲染时将主任务和子代理展开为带稳定复合标识的独立懒加载行，仅通过缩进保持层级，避免把整组子代理作为单个可变高度懒加载项引发反复布局。子代理状态和耗时取自身生命周期；该列表仅为下钻投影，不参与项目 Token、任务数或耗时的再次累加。没有用量记录的子线程不出现在此列表。
- **回复明细**：同一轮子代理聚合到主回复，按时间倒序展示四类 Token 总量、时间、状态、耗时、模型及其调用次数，以及本次回复的 Skill / 工具调用总数和去重后的 Subagent 数量；回复悬浮卡同步展示 Subagent 数量；可按任务明细传入的任务筛选，标题旁的筛选标签用于恢复全部回复。概览直接读取当前统计范围的 `visibleReplyCount`。仅回复明细页通过 `ProjectReplySelection` 生成、排序列表。项目、时间范围变化或任务消失后清除原筛选。

鼠标进入任务明细或回复行时，`ProjectDetailView` 将对应任务或回复传给 `ProjectDetailWindowController`。今日任务详情也通过同一控制器和共享回复列表传递回复行。控制器复用同一个透明、非激活、忽略鼠标事件的子 `NSPanel`，在详情窗口外侧展示任务聚合或单次回复的模型、完整 Skill / 工具名称、调用次数和四类 Token；面板优先位于右侧，空间不足时依次尝试左侧、下方和上方，并作为子窗口跟随详情窗口移动。调用种类全部渲染，内容超过可用高度时在面板内部滚动，单个长名称自动换行而不截断。

任务名称来自只读索引并仅在内存中使用；优先级为手动名称、非系统标题、代理昵称、代理角色、安全任务类型，最后才显示匿名任务标识。内部“命令权限检查”任务从项目任务列表中过滤。第一条用户消息和回复正文始终不进入名称或统计采集链路。

## 11. 增量导入与幂等性

### 11.1 文件身份与检查点

**Codex**

- rollout 检查点身份由规范路径与索引线程 ID 派生；device ID 与 inode 用于检测替换。
- 压缩或移动到 `archived_sessions` 后以新的文件检查点重读，依靠稳定事件指纹去重，不重复计数。
- 每个文件保存已提交换行符后的解压字节偏移量，`file_size` 始终记录磁盘物理大小；压缩文件允许偏移量大于物理大小。
- 压缩文件按物理大小、修改时间和成功读取状态跳过重复扫描；不拿解压偏移与压缩大小比较来判断截断。重新读取时流式跳过已提交的解压字节。压缩内容替换时仍通过完整历史扫描重建派生统计。
- 文件尾部未完成的半行留到下次刷新，不越过它保存检查点。
- [CodexCheckpointAnchor](../Sources/AgentVista/Data/Codex/CodexCheckpointAnchor.swift) 在现有检查点中记录修改时间、最近累计计数行的位置与白名单字段摘要。没有计数时可用会话、轮次或生命周期等统计记录。摘要不包含原文。普通文件等长但修改时间变化时触发回放。增长时核对锚点和已提交行尾，旧检查点首次追加时回扫已提交区域比对末条累计值与时间。单点校验无法识别所有更早的改写，等长且修改时间、文件身份均未变时也可能跳过。
- 自动回放先用旧检查点确认待核对分叉文件是否可用，再在一个同步写事务中清理并重算 Codex 历史、去重和更新小时汇总。检查替换文件的完整性与计数是否仍可用，并在提交前复查文件属性。空文件、未完成的替换、坏行或中途取消会回滚，保留已提交数据和偏移。此路径不清除其他渠道或手动项目关联。用户主动“清空并重抓”仍先清理再逐批导入。
- Token 与活动分别维护检查点，避免新增活动解析要求重放 Token 数据。

**Antigravity**

线程标识为 `agy:<uuid>`，文件标识为 `agy-file:<uuid>`。同一 UUID 出现在多个来源时选择修改时间最新的日志，时间相同时按路径排序选取第一份。不同副本内容若有分叉，当前不会合并。不可访问的根目录会报告问题，不阻止其他根目录。

普通增量按最多约 4 MiB 分批提交、单行上限 8 MiB，尾部半行保留；单文件整体替换为保持事务完整性仍需读取该文件的全部完整行。文件修改时间和最后一条可识别记录的白名单字段摘要用于发现同大小改写以及部分改写后增长的情况；该摘要不能证明更早的记录都未改写，若更早内容改变而校验记录保持不变，需手动重建该来源。文件替换时，旧数据清理与新事件、汇总和检查点提交在同一事务内完成。

#### 工作区同步与历史绑定修复

[CodexImporter](../Sources/AgentVista/Data/Codex/CodexImporter.swift) 控制发现、选文件、回放、进度及分叉去重。一次刷新先由 [CodexWorkspaceResolver](../Sources/AgentVista/Data/Codex/CodexWorkspaceResolver.swift) 同步项目配置和目录，再由 [CodexWorkspaceBindingRepair](../Sources/AgentVista/Data/Codex/CodexWorkspaceBindingRepair.swift) 检查历史关联。随后 [CodexRolloutImporter](../Sources/AgentVista/Data/Codex/CodexRolloutImporter.swift) 逐文件归约事件、构造批次并提交检查点。三者沿用同一写入顺序。

- 按每批最多 400 个文件 ID 读取检查点，截断检测、归档判断和逐文件导入共享本次结果。重置后立即丢弃旧检查点。两个导入器按线程 ID 读取会话。首次从文件头识别出新线程时按需查询，后续文件可见同一线程上一批已提交的状态。
- 修复只查询此次发现的 Codex 文件。每批最多 400 个文件 ID，利用来源与文件 ID 索引筛出未绑定、非推测、有轮次的记录。空文件集跳过候选查询。
- 首次扫描、已绑定工作区集合、配置映射或别名变化时复核所有已发现文件。其他轮次仅检查新增文件及文件大小、修改时间或该文件用量修订号有变化的记录。Antigravity 的用量变化不会触发 Codex 修复候选查询。
- 文件签名还包含候选工作区、偏移、线程和轮次。命中时可以省去再次解码文件。配置或别名变化、重建时清除相应签名，读取失败的文件下轮重试。修复核对行尾偏移、线程、轮次和根目录集合，仅补充有依据的目录、别名与绑定，不改用量和文件检查点。

### 11.2 Codex 事件去重

标准化事件使用稳定 SHA-256 指纹。Token 指纹以线程、计数分段和累计计数等稳定事实为基础，防止同线程的文件复制、归档移动和重复扫描造成重复统计。

旧版分叉历史可能丢失父线程的 `session_meta`，把继承的累计计数记到子线程 ID 下并重写时间戳。`ForkUsageDeduplicator` 只沿首行明确的 `forked_from_id` 关系核对祖先记录：四项累计计数与计数分段必须一致，双方历史 `turn_context` 有 turn ID 时必须相同，原记录时间必须不晚于分叉时间。分叉还可能独立改写 `task_started` / `task_complete` 中的任务 ID，因此不用生命周期事件覆盖历史 turn 身份。普通 `parent_thread_id` / subagent 关系不作为复制证据；不同线程仅数值相同、分叉之后的父记录和计数回退后的新分段不会因此合并。父记录缺失时保留副本，不用 `last_token_usage` 猜测或削减首条累计值。

取消导入时停止处理后续文件，不把取消当作文件格式问题，不把失败的头部读取记成空结果。普通增量导入保留已提交批次。分叉关系两端含有用量的批次同时在现有 `source_status` 表写入 `fork:<文件 ID>` 待核对标记。去重删除、小时汇总重算与清除标记共用同一事务。缺少待核对的来源时保留标记，移入归档后可用同一线程继续核对。手动重建和自动回放会重置分叉缓存。

读取汇总或 Codex 时，在同一读事务内检查标记。若尚未完成，先释放读取名额再等待写入结束。启动读取可接续历史核对，成功后再生成快照并预热。仍缺少依据时提示待核对。只读补查不会主动导入，单独查看 Antigravity 不受该标记限制。

刷新结束时，只有原事件已经成功入库且不会被本次清理删除，才在同一事务中移除已证明的副本并重算小时聚合；保留原记录的日期、模型和项目归属，保留子线程检查点中的累计基线。此步骤也修复已存在的统计库，不依赖导入顺序、重启或手动重建，不修改 Codex 原文件。核对使用系统字节搜索逐块查找换行并逐行处理，避免在 Swift 中逐字节遍历或把整个日志保留在内存；统计路径只解码一次事件类型并复用线程安全的时间解析器，日志首行按小块读取，减少解压多余内容。文件未变化时复用白名单快照。成功核对非空副本集合后，在进程内保留该轮的文件清单和用量日期修订号。下轮两者均一致且没有待核对标记时，跳过逐条生成指纹和数据库查重。取消、事务失败或新写入均不能据此跳过核对。普通日志读取上限为发现时的文件大小，随后追加的记录留待下一轮；压缩日志使用解压后的逻辑字节偏移。无需新增存储表或修改 schema 版本。

事件插入使用幂等语义；只有首次成功插入的事件才更新聚合。业务事件、会话状态、线程上下文和文件偏移在同一 SQLite 事务中提交，失败时整体回滚。

### 11.3 刷新顺序

1. 打开应用数据库并执行迁移，从已提交的事件和会话等数据生成汇总快照，同时[预热单渠道快照](#重启后首次切换渠道)。
2. 按各服务的联网开关，在后台查询 Antigravity 额度与模型、GLM 套餐与额度和 DeepSeek 余额。如果启用了 Antigravity 本机采集，先导入其前台数据，再处理历史数据。用量、活动、会话、任务名称或父子关系、采集开关和来源健康均无变化时，只保存扫描结果与健康时间，跳过提前发布的汇总查询。
3. 无论是否开启自动刷新，启动时都会执行一次前台刷新。按采集开关检查 Antigravity，读取 Codex 前台用量和 7 天额度，导入已启用的 GLM 与 DeepSeek 本机用量后发布快照。
4. 前台刷新后启动历史补齐。Antigravity 提前完成的历史扫描可供紧接着的前台刷新和历史补齐各复用一次。两次复用前分别核对来源目录、日志、索引和 SQLite 侧文件的属性。文件变化、扫描失败、超过 60 秒或重建时恢复正常扫描。多个窗口并发调用 `start()` 时共享同一次启动。
5. 启动流程完成后，任一自动刷新开关开启时每 60 秒检查一次。`DashboardRefreshScope` 分别指定本机 `usageProviders` 和联网 `quotaServices`。用量遵循渠道勾选与采集开关，额度遵循各服务的联网开关。菜单栏弹窗的 5 秒轮询仅在用量自动刷新开启时运行，范围限定为本机用量。CLI 额度和模型查询仍受各自间隔限制。

`DashboardRefreshCoordinator` 在主线程合并手动、定时和菜单栏发起的并发刷新。进行中的刷新必须同时覆盖新请求的用量与额度范围才能复用，否则会在其结束后补查。两类自动刷新均关闭时停止轮询，已经开始的共享刷新会继续执行。若刷新期间收到重建请求，调度器立即登记重建任务，等本次刷新结束后再执行。此后到达的刷新和重建请求都等待这次重建完成，避免返回重建前的快照或重复导入。

数据客户端串行调度导入，增量导入期间仍可查询已提交的数据。进程启动后的首次分叉去重仍需流式核对相关历史记录，缓存与先导入的 Antigravity 统计可提前展示。成功扫描后即使没有新增额度观测，也更新最近成功刷新时间并重新查询、发布快照。前台增量刷新返回 `stale` 且本轮出现发现、索引或读取错误时，再确认一次并跳过中间状态。仅有解码、格式、存储问题或已有的异常标记时直接发布本轮结果。后续刷新按原有策略继续检查。

手动刷新、自动刷新和全量重建共享同一统计口径。全量重建通过异步进度回调上报清理、发现、逐文件导入和最终查询阶段。文件发现完成后以所选 rollout 总数为分母，每处理一个文件更新一次确定进度，`DashboardStore` 向设置页发布进度。

### 11.4 异步结果的发布与失效

`DashboardPublicationPolicy` 在主线程记录三个版本。发布版本用于判断汇总和单渠道缓存是否匹配。前台版本在常规刷新开始、采集开关变化或重建时推进，用于淘汰早期导入和历史补齐的旧结果。设置版本在订阅日期或采集开关变化、重建开始时立即推进，旧读取即使忽略取消也不能覆盖当前状态。

| 操作 | 等待期间状态发生变化时的处理 |
| --- | --- |
| 首次读取与订阅日期重查 | 新汇总已发布或设置失效时，忽略较早的成功和失败结果。丢弃首次读取时取消随结果返回的预热任务 |
| 前台刷新 | 设置变更后，使用新设置重读已导入的数据。忽略旧设置下的刷新错误。最新设置的补查失败时，保留上次可用数据并提示刷新失败 |
| 提前导入与历史补齐 | 有更新的前台任务时放弃发布。只有汇总或订阅日期改变时，补查一次并重新核对版本 |
| 额度更新 | 对比有效额度与套餐推测，观测无变化时不重查。发生变化后才取得发布版本并读取一次汇总。若读取期间又发生冲突，按最新设置重新校验 |
| 重建 | 清空快照并使旧读取失效。期间只记录新的渠道选择，订阅日期多次编辑合并到回放结束后补查。如果补查期间又有编辑，继续按最新设置读取 |

补查只调用 `loadCached()`，不会重复导入或重新请求 CLI。单渠道普通查询保留已有的合并策略，避免频繁发布汇总时反复中断用户正在等待的查询。全部渠道的新汇总可直接替代尚未完成的全选查询。

[DashboardDisplayClock](../Sources/AgentVista/App/DashboardDisplayClock.swift) 按所选渠道与汇总的最近额度重置、套餐推测到期、本地或 UTC 日界安排一次唤醒。界面读取快照和状态栏生成展示内容时均按当前时间过滤。系统唤醒、时区或时钟变化时也会重新核对。统计周期变化时补读本地数据，覆盖首次读取途中跨日的情况。自动刷新开关只控制采集，不影响隐藏过期值。

## 12. SQLite 数据模型与迁移

当前数据库迁移版本为 21。写连接在迁移前为应用统计库启用 WAL，迁移完成后再打开只读连接。SQLite 管理同目录的 `-wal` 和 `-shm` 文件。运行期间备份使用 SQLite backup，单独复制主文件可能遗漏已提交的数据。

主要表如下。

| 表 | 用途 |
| --- | --- |
| `schema_migrations` | 已应用迁移版本 |
| `source_files` | 文件身份、路径、大小、Token/活动偏移、上下文和错误 |
| `thread_checkpoints` | 线程模型、套餐、当前工作区、累计计数和计数分段 |
| `usage_events` | 去重后的四类 Token 增量、回复归属、模型、套餐、工作区和目录标识 |
| `usage_day_revisions` | 用量发生变化的 UTC 日起点及修订号，删除最后一条事件后仍保留 |
| `usage_source_revisions` | 按渠道及来源文件 ID 记录用量修订号。只保存标识和计数 |
| `workspace_catalog` | 已识别工作区的派生 ID、Codex 工作区名称和根目录数量；重建时保留 |
| `workspace_aliases` | 已确认历史工作区的来源与目标派生 ID；重建时保留 |
| `workspace_configurations` | Codex 项目 ID 哈希、当前名称、安全目录集合和更新时间；重建时保留 |
| `workspace_configuration_bindings` | 历史根集合 ID 与 Codex 项目 ID 哈希的关联；重建时保留 |
| `hourly_usage` | 按小时、来源、模型和套餐聚合的 Token |
| `quota_snapshots` | Codex 周额度观测、窗口、剩余比例、重置时间、套餐及可用的来源文件标识 |
| `session_state_events` | 白名单生命周期事实 |
| `sessions` | 活动、归档、子代理关系等会话物化状态 |
| `activity_events` | Skills / Tools 活动事件，包括可选的线程内回复归属 |
| `source_status` | CLI、Desktop、索引、文件健康状态和 Codex 分叉待核对标记 |

迁移演进：

- v2：重建基础事件、聚合、额度、会话和检查点结构。
- v3：增加独立活动检查点及 Skills / Tools 事件。
- v4：修正额度池语义，无法无损修复的旧派生数据通过重抓恢复。
- v5：增加项目身份，并从原始 rollout 重建历史项目归属。
- v6：调整累计 Token 指纹，折叠复制或重写的父历史。
- v7：增加 Git 仓库身份，用于合并同仓库 worktree。
- v8：从 `session_meta` 中恢复嵌入的 Git 仓库身份，并重建历史派生数据。
- v9：增加官方账户额度缓存表；启动时校验基础结构、项目/仓库字段与缓存字段。
- v10：为文件、线程检查点和 Token 增量增加当前 turn / 回复归属；从原始 rollout 重建历史数据。
- v11：为文件、线程检查点和 Token 增量增加工作区 ID、展示名和根目录数量；从原始 rollout 重建历史工作区归属。
- v12：增加工作区推测标志；缺少 `workspace_roots` 的旧 turn 使用安全工作目录身份重建，并与确定工作区分开统计。
- v13：增加持久化工作区目录，从当前及历史 Codex 项目元数据恢复归档工作区名称。
- v14：根目录优先使用 Git 仓库身份合并 worktree，并按新的稳定工作区身份全量重建。
- v15：增加持久化工作区别名，使经确认的临时工作区可以并入目标且不受全量重建影响。
- v16：删除不再使用的官方账户额度缓存表，只保留 rollout 中的本地额度观测。
- v17：增加当前项目配置与历史根集合绑定；增量同步关联目录变更，不清空已有用量或检查点。
- v18：为导入数据和状态增加来源维度，现有记录归为 Codex，并从用量事件按来源重建小时汇总；保留历史用量、检查点、额度和项目配置。新额度观测保存来源文件标识，v17 额度记录缺少该标识，保留为空。
- v19：为来源文件检查点增加修改时间、校验行偏移及白名单元数据摘要，不清空已有事件或检查点。
- v20 在用量表上增加插入、修改、删除触发器，与明细在同一事务内更新对应日期的修订号。修改同时标记新旧日期，事务回滚时修订号也回滚。迁移保留原数据，未发生变化的历史日期无需回填。已有 v19 标记的数据库跳过更早的重建步骤，即使旧迁移记录不完整也不会重放清理。1970 年以前的时间戳统一归入一个失效区间。
- v21 用 SQLite 触发器记录每个渠道内各文件的用量变化。新增与删除标记对应文件，修改标记原文件和目标文件，事务回滚不增加计数。删除时保留修订记录，避免同一文件重放后恢复到旧版本号。迁移不回填历史事件，旧文件从第一次变化开始记录。

结构 v21 不支持直接降级到仅支持 v20 或更早版本的应用。发布说明应明确升级后的数据库兼容边界。

Codex 导入器的重建和截断恢复只清理 Codex 数据。单文件失效在事务内删除该文件的事件、检查点与会话，并重算受影响的小时汇总；若线程由多个文件共享，或历史额度缺少文件归属，则保留数据并要求按来源重建。Codex 额度变化对应的 Token 估算和额度趋势只使用 Codex 用量；普通用量汇总保留所有来源。Antigravity 采集器已接入前台刷新和后台历史补齐，来源问题不会阻止其他来源展示。

迁移涉及历史口径变化时，按受影响的来源重建 AgentVista 派生数据。保留 Codex、Antigravity 和 Orca 原始记录。

## 13. 查询与时间边界

看板查询分成准备数据和计算快照两个阶段。`DashboardReader.prepare` 在读事务内调用 `DashboardQueryService.prepare`，将统计输入、来源事实和会话类型一起交给 `DashboardReadSnapshot`。外部来源状态与采集开关在进入读事务前取值。随后客户端释放读取权，在数据库 actor 外调用 `PreparedDashboardQuery.snapshot()`。这一步沿用发起请求的任务优先级和取消状态。即使计算期间发生新提交，当前结果仍使用原先取得的输入。返回前再次检查取消状态。

[PreparedDashboardQuery](../Sources/AgentVista/Data/Dashboard/DashboardQueryService.swift) 的 `channelSnapshot(for:reuseRankings:)` 从同一批输入按来源筛选用量、活动和会话，再独立计算归属、排行、工时和趋势。汇总不会等待单渠道计算完成。`DashboardQueryService.snapshot` 封装独立查询的准备与分析两个阶段。

- **启动**时，两个预热任务共享首次汇总的输入。正常切换时可以命中界面缓存，未命中则独立按来源查询。
- **普通前台刷新**成功后，`DashboardUpdate` 随汇总结果交付一次按需计算。仅选中单渠道时才使用，仍需取得渠道查询名额。当前查询未结束时只保留最新一次待处理更新。切换选择或重建会取消旧请求。界面缓存只保存结果，不长期持有筛选后的明细。
- **失效**时沿用独立查询。复用要求间隔在 0 至 60 秒内（不含 60 秒），本地日期、统计日期、订阅锚点与周期一致，采集开关和额度仍有效。新导入、更新额度或重新加载汇总元数据会使排队中的旧请求失效。部分更新、重建及偏好变更后的补查也走独立查询。

`DashboardReader` 为同一只读连接保留一个 `DashboardQueryService`。首次汇总按 `observed_at_ms, fingerprint` 顺序流式读入 UTC 日分块。[DashboardUsageHistory](../Sources/AgentVista/Data/Dashboard/DashboardUsageHistory.swift) 比较 `usage_day_revisions`。版本不变时复用原输入。最多 8 个日期变化时只重读有变化的日期，重新计算各块起始下标，未变日期共享原有存储。变更更多或缺失修订记录时全量重读。在途请求仍持有旧版本。单渠道独立查询在同一读事务内比对汇总的日期修订号。一致时共享不可变明细块，在释放读取名额后筛选渠道。会话、活动和额度等元数据仍重新读取。没有可用汇总或修订号不一致时，回退到按来源读库。仅汇总常驻历史明细。

[UsageEventSlice](../Sources/AgentVista/Data/Dashboard/UsageEventSlice.swift) 以连续下标访问日期块。完整日期按渠道和模型缓存四类 Token 及总数，遇到非 UTC 日界、订阅起点或查询截止时刻，仅部分覆盖的日期按明细计算。用量合并时检查整数溢出，合并完成后再定价。`DashboardQuotaQuery` 在读事务内取得额度观测和必要的套餐信息。释放读取权后，汇总与其单渠道结果共享一次额度归因、历史消耗和曲线计算。

活动、会话、工作区配置和额度记录在独立查询时按需读取。`hourly_usage` 缺少线程、回复和项目等维度，无法独立生成看板快照。

[`DashboardQueryWindow`](../Sources/AgentVista/Data/Dashboard/DashboardQueryWindow.swift) 固定本次查询时间、本地日期、统计日期和订阅周期边界。`DashboardUsageRows` 将有序事件划分为各时间段。累计概览和渠道累计保留全部已导入事件，趋势、项目与模型排行截至查询时刻。

| 模块 | 计算职责 |
| --- | --- |
| `WorkspaceUsageQuery`、`WorkspaceIdentityResolver` | 读取配置与会话，复用活动计数，处理工作区别名、父子继承和跨工作区的回复工时归属 |
| `ReplyAnalysis` | 解析子代理与根回复关系，计算生命周期、活动、有效工时和最近输出速率 |
| `WorkspaceUsageAnalysis` | 按时间边界归并回复，生成工作区、目录、任务和回复排行，子代理明细独立展示 |
| `ModelUsageAnalysis` | 聚合模型与渠道用量，复用模型定价计算费用和参考价标记 |
| `DashboardQuotaQuery`、`DashboardQuotaAnalysis` | 按渠道读取额度，计算有效窗口、消耗历史与每日额度归因 |
| `UsageTrendAnalysis` | 组装概览周期，计算日趋势和订阅周期趋势 |
| `ActivityRankingQuery` | 按线程、回复和名称一次查询四个时间段的活动次数，供回复明细和技能、工具排行共用 |

`DashboardUsageRows` 用二分查找重新确定各周期起点和查询截止位置。每版明细拥有独立的 `DashboardHistoryAnalysis`，汇总和前台刷新涉及的各个渠道各自保存分析结果，分析在读事务外执行。旧请求完成时只能写入它所持有的那一版。复用规则如下。

- 用量日期变化时，在同一读事务内比较各渠道文件修订号之和。修订号单调递增，未变渠道可以沿用该渠道的排行及趋势小计。汇总仍重算，共享套餐、额度及工作区配置取本次输入。首次读取和修订证据不完整时保守重算。
- 本地日历、各周期起点和截止范围一致时可复用模型与渠道统计。工作区排行还要求配置、别名、目录、会话、生命周期、子代理、活动计数与线程元数据一致。有进行中的回复时重新计算工时。任务标题仅留在内存。
- 日趋势和订阅趋势按实际行区间复用 Token 和模型小计，最多保留 2,048 个非空区间。日期标签、额度归因和订阅边界每次重新计算，订阅周期仍从首次订阅时间推算。
- 汇总增量修改后仅沿用首个变化日期之前的完整区间。最早周期边界之前的回复若可归并到原行数的一半以内，保留该段归并结果。任何归属、排行与工时仍以本次查询输入为准。

项目分析按工作区和目录组合去重。回复统计按渠道、线程、回复、模型、项目和工作区归并事件，按今日、近 7 日内每天、近 30 日和订阅周期的起点切分。每跨过一个边界就记录输出位置并清空当前分组索引。区间内同一回复可能多次更新，归并后的最后使用时间不保证单调，各排行按记录的位置取切片。

工具活动在 SQLite 中按线程、回复、类型和名称聚合各时段的次数。子代理创建事件单独读取精确时间，用于确定归属。父子线程和回复的根归属在单次查询中缓存，遇到循环时保留原线程及回复。额度归因仍使用原始事件。Codex 周额度展示和历史归因共用一次历史查询，滚动图只取最近 168 小时的 Codex 用量。

下列统计口径适用于汇总和渠道视图。

- 今日、7 日、30 日概览和对应排行以本地日历为准，分别从今日、6 天前和 29 天前的本地零点起算。
- 当前订阅周期：用户设置第一次订阅时间后，以该本地日历日期和时刻为锚点逐月计算；月末日期自动落在目标月的最后一天，查询范围从本周期起点精确到当前时刻。
- 累计：全部已导入事件。
- 用量日历支持日 / 周切换，默认按日展示；周视图按 UTC 周一至周日汇总所有与当前月份相交的完整周，跨月和跨年周保留相邻月份的数据，本周排除未来日期。日单元格、周行和热力图例仅在点击后打开浮层，悬停仅显示深色外缘与白色内缘的双层描边，确保深浅色块均可辨识；鼠标移出不关闭浮层，点击外部关闭，切换月份或日 / 周维度时清除选中状态。热力等级按当前月份所展示的日 / 周峰值计算。周明细累加四类 Token 和已有费用，按模型去重合并并重算占比；额度统计仅合并有效的日内样本，以累计匹配 Token / 累计消耗百分点计算加权比值，不建立跨日或跨重置窗口的新样本。
- 趋势和日历：按日汇总四类 Token，并复用模型排行聚合计算每个日期的模型构成、API 等值费用及参考价标记。日期悬浮明细按模型用量降序展示，模型较多时可滚动查看。7 天、30 天和订阅周期趋势以独立曲线展示总量及各模型，复用相同的聚合与定价规则；缺失模型日期补零。模型颜色在时间范围切换时保持一致，图例控制显隐；悬浮先按横向位置选择最近日期，再锚定该日最高的可见节点，节点使用原生浮层展示完整日汇总、四类 Token 与等值费用。
- 模型占比、活动排行、工作区/任务/回复用量、关联目录、回复级 Skill / 工具调用，以及按模型聚合的 Token 构成与 API 等值费用估算。
- Codex 最近有效的周额度观测和查询时传入的 Antigravity 额度，按所选渠道展示。

生产环境传入 `Calendar.current` 计算概览、今日任务和订阅周期，传入 `UsageCalendar.utc` 为四个渠道的日趋势、日历及每日额度归因划分日期。菜单栏 Codex 额度图的「7 日」取最近 168 小时。

`ModelPricingCatalog` 内置 API 标准单价，最近的价格更新为 2026-12-19。GPT-6.3 Astra 与 GPT-6.2 Astra 的输入 / 缓存输入 / 输出价格为 8 / 0.4 / 40，GPT-6.2 Sol 为 2 / 0.1 / 10，GPT-6.1 Terra 为 1 / 0.05 / 5，GPT-6.1 Sol 为 2 / 0.1 / 10，GPT-6 Astra 为 10 / 1 / 50，GPT-6 Sol 为 2 / 0.2 / 10，GPT-6 Luna 为 0.1 / 0.01 / 0.5，单位为美元每百万 Token。GPT-5.6 Sol（别名 `gpt-5.6`）的优惠已结束，估算统一使用标准价 5 / 0.5 / 30，不按历史日期切换价格。[GPT-6.3 Astra](https://developers.openai.com/api/docs/models/gpt-6.3-astra) · [GPT-6.2 Astra](https://developers.openai.com/api/docs/models/gpt-6.2-astra) · [GPT-6.2 Sol](https://developers.openai.com/api/docs/models/gpt-6.2-sol) · [GPT-6.1 Terra](https://developers.openai.com/api/docs/models/gpt-6.1-terra) · [GPT-6.1 Sol](https://developers.openai.com/api/docs/models/gpt-6.1-sol) · [GPT-6 Astra](https://developers.openai.com/api/docs/models/gpt-6-astra) · [GPT-6 Sol](https://developers.openai.com/api/docs/models/gpt-6-sol) · [GPT-6 Luna](https://developers.openai.com/api/docs/models/gpt-6-luna) · [GPT-5.6 Sol](https://developers.openai.com/api/docs/models/gpt-5.6-sol)

目录同时保留 GPT-5.6 Terra / Luna、GPT-5.5 和 GPT-5.4 / Mini 的单价，用于估算历史用量。设置页以可滚动表格展示模型、最近价格更新日期和官方价格链接，单价保留必要的三位小数，例如 GPT-5.4 Mini 的缓存输入为 $0.075。`gpt-5.3-codex-spark`、`codex-auto-review`、`Unknown Model` 及其他未收录独立价格的非 Gemini 模型使用 GPT-5.5 参考价，计入总额并以 `≈` 标记。[Codex 模型说明](https://learn.chatgpt.com/docs/models) · [GPT-5.6 Terra](https://developers.openai.com/api/docs/models/gpt-5.6-terra) · [GPT-5.6 Luna](https://developers.openai.com/api/docs/models/gpt-5.6-luna) · [GPT-5.5](https://developers.openai.com/api/docs/models/gpt-5.5) · [GPT-5.4](https://developers.openai.com/api/docs/models/gpt-5.4) · [GPT-5.4 Mini](https://developers.openai.com/api/docs/models/gpt-5.4-mini)

Gemini 4 Carbon / Neon / Hydrogen 的输入、缓存输入和输出价格分别为 4 / 0.20 / 20、3 / 0.15 / 15、1.5 / 0.075 / 7.5 美元每百万文本 Token；另收录 Gemini 3.8 Flash、3.1 Pro / Flash Lite、3 Flash 和 2.5 系列标准文本价格。Gemini 3.8 Flash 当前优惠价为 0.75 / 0.075 / 3.75，自 2027-01-01 00:00 UTC 切换为 1.5 / 0.15 / 7.5；与其他模型一样，历史用量统一按查询时目录价格重估。Gemini 2.5 使用 [Vertex AI 公开价格](https://cloud.google.com/model-garden/pricing)作为参考，实际 Gemini Developer API 可能将旧模型请求路由至其他模型。`-low`、`-medium`、`-high` 仅作为推理强度后缀归一化；未收录的 `gemini-*` 使用 Gemini 4 Hydrogen 参考价并标记 `≈`。价格静态内置，运行时不请求价目表。[Gemini 官方价格](https://ai.google.dev/gemini-api/docs/pricing)

所有费用入口共用 `(未缓存输入 × 输入单价 + 缓存输入 × 缓存输入单价 + 可见输出 × 输出单价 + 推理输出 × 输出单价) / 1,000,000`，展示按当前标准单价计算的 API 等值费用。目录保留适用模型的 API 长上下文和缓存写入元数据。GPT-6.3 Astra、GPT-6.2 Astra / Sol、GPT-6.1 Sol / Terra 超过 272K 输入时，单次请求的输入及缓存价格为 2 倍，输出为 1.5 倍，30 分钟缓存写入为输入价的 1.25 倍。聚合数据缺少单次请求边界、缓存写入、处理模式、区域和工具计费信息，估算范围为四类 Token 的标准价格。

`SessionQueryService` 是独立的会话查询能力，当前主看板由 `DashboardQueryService` 组装，未提供独立会话筛选页。该服务支持按展示状态、活动状态、归档状态、来源、模型、套餐和更新时间筛选。查询结果只包含线程短 ID、时间、状态、新鲜度、来源、模型、套餐和 Token 汇总，不包含对话内容。

## 14. UI 信息架构与演进

[AgentVistaScrollView](../Sources/AgentVista/Support/AgentVistaScrollView.swift) 统一显示滚动提示。组件用 `onGeometryChange` 比较内容尺寸和可见区域，只有末端仍有内容时才在底部或右侧显示箭头。提示层不占布局空间，不接收鼠标事件。内容折叠、切换、窗口缩放和程序定位都沿用相同判断。

### 14.1 菜单栏

摘要展示位置通过 `menuBar.summaryPlacement` 持久化，默认使用状态栏（`menuBar`），未知配置值也回退为状态栏；用户可选择刘海（`notch`）。`NotchSummaryController` 只管理非激活 `NSPanel`，复用 `StatusItemPresentation` 与 `StatusItemRenderer`，不新增数据源。使用 `NSScreen.safeAreaInsets` 和左右辅助区域的全局坐标，将 32 pt 高的摘要放在摄像头下沿；通过屏幕参数变化通知重新定位，无刘海时恢复完整状态栏摘要。有刘海时保留状态栏图标入口，两个入口复用同一个弹窗。每 30 秒重算展示时间，不触发采集；关闭实时预览会隐藏刘海面板。

状态栏绘图、刘海面板和设置预览共享 `StatusItemTheme`，从 `AgentVistaPalette` 解析当前皮肤与有效明暗；水墨和仙侠固定浅色，未来科技固定深色。额度与倒计时使用不透明主题底色以保证壁纸上的对比度，图标独立显示时仍使用系统文字色。刘海面板的底色、文字和边线跟随主题，未来科技使用分段进度。重绘缓存包含皮肤和有效色系；额度数字及倒计时统一为 11 pt，偏好变化立即更新摘要，不等待数据刷新。弹窗复用主题字体、数字、边线和 Token 分类颜色。

状态栏、刘海和设置预览共用额度显示规则。

- 从所选渠道读取状态栏配置允许显示的额度。Codex 只展示 `7d`，Antigravity 使用 `AGY` 简称，Gemini 以外的池保留组名。GLM 的 5 小时与 MCP 月度额度分别标为 `GLM 5H` 和 `GLM MCP 月`。DeepSeek 按币种显示可用金额，不绘制进度条。
- 百分比可选择已用或剩余，默认显示剩余。
- 重置倒计时使用 `xd` / `xh` / `xm` 紧凑单位，不足一小时显示分钟。
- 没有可见额度或关闭实时预览时，状态栏只保留应用图标。

弹窗与看板共用 `DashboardQuotaSettings` 和 `DashboardQuotaPresentation`，按「看板」设置分卡展示套餐、额度和余额，隐藏的项目不保留空卡片。今日 Token 和最近输出速率取自筛选后的用量快照。展开后可查看四类 Token 和可用的 Codex 周额度趋势。内容区超过屏幕可用高度时可滚动，底部操作固定。

### 14.2 详细看板

[DashboardView](../Sources/AgentVista/Features/Dashboard/DashboardView.swift) 保存选中周期、分析标签和展开状态，组合概览、额度区及分析面板。[DashboardQuotaPresentation](../Sources/AgentVista/Features/Dashboard/DashboardQuotaPresentation.swift) 统一处理可见额度、渠道分组、缺失提示与套餐标题。完整和紧凑概览共用这些规则。窗口尺寸桥接、加载骨架和各面板的绘制分开维护，入口见[项目结构](PROJECT_STRUCTURE.md#数据流与入口)。

看板从早期 `1040 × 700` 滚动原型收敛为紧凑原生布局：

- 看板可用内容区最小为 `920 × 690`；展示当前订阅周期时保持相同最小尺寸，标题栏与工具栏高度另外预留。窗口尺寸桥接观察 `NSWindow.contentLayoutRect`，在工具栏延迟挂载或布局变化后合并校正尺寸，避免透明标题栏遮挡内容。扩展时保持窗口顶部位置且不使用窗口缩放动画；切换皮肤重新挂载时保留用户已放大的宽高。
- 不使用页面级 `ScrollView`。
- 首次读取本地统计时展示与额度、周期汇总和分析区真实布局一致的动画骨架；系统启用“减少动态效果”时停止循环动画。
- 顶部默认展开为 310 pt 完整额度与所选周期 Token 构成；多项额度按服务分组，在固定标题下纵向滚动。`DashboardQuotaCard` 按界面显示的整数百分比排序，将显示为 0% 的窗口和缺失提示一起放到可用项目之后，同一服务的可用窗口仍保留在前面。DeepSeek 所有币种余额均不大于零时置底。展开和紧凑概览共用排序。可手动收起为 140 pt 紧凑概览，显示额度、重置时间、模型入口和各周期 Token / 耗时；设置订阅时间后增加订阅周期。点击周期自动展开，展开状态只保留于当前视图，不新增偏好。周期切换独立于下方趋势范围。
- 每个周期展示总量和四类 Token，用量占比通过安全的 `0...1` 计算。`TokenCompositionView` 和 `TokenCompositionMetric` 统一菜单栏、周期卡、详情与浮层的数字层级和分类颜色，保留调用方总量作为分母；`TokenCompositionCostTable` 对齐费用明细列。可选数据保留缺失状态，零值不绘制色段，小占比不人为放大。九套有效皮肤/明暗配色的 Token 分类色保持 CIE Lab ΔE76 ≥ 35，并通过小文字 4.5:1 对比度回归；占比条在相邻色段都至少 4 pt 时绘制 1 pt 边界，避免细小色段被分隔覆盖。周期切换复用同一明细区域，启用订阅周期不再增加概览高度。
- 趋势范围只影响趋势图，不改变顶部四周期或额度。
- 当前趋势支持 7 天、30 天和订阅周期；订阅周期选项仅在已设置第一次订阅时间时显示，并按逐月锚点汇总全部历史周期。
- 今日、7 日、30 日、累计和可选的当前订阅周期共用所选周期明细区的模型数量入口；普通悬浮展示所选时间范围 Token 用量前 5 名，超过 5 个模型时显示省略提示和未展示数量；固定弹窗时展开完整排行，取消固定后恢复前 5 名预览。
- 顶部标签可切换今日任务、用量趋势、Skills / Tools 和项目用量；模型用量不再维护独立标签和重复的时间范围选择器。
- 刷新按钮用角标区分成功、部分更新和失败，刷新时切换为进度指示；悬浮提示集中展示结果、重试语义和 `⌘R` 快捷键。
- Skills 排行先按命名空间汇总；名称允许两行，计数右对齐，条形在名称下方。存在细分项的行通过悬浮预览、点击或键盘激活打开可固定明细。
- 项目用量排行在同一行依次放置标题、搜索框和右侧摘要，项目名称列弹性伸展。项目详情固定标题与三个标签，五项紧凑统计卡仅出现在概览；任务/回复页直接展示列表。今日任务详情默认回复标签，统计与目录独立分组。
- 任务列表提供搜索和“最近消息 / 用量”排序；回复列表直接展示状态、耗时、模型、Skill 与工具调用总数。
- 任务与回复调用悬浮卡共用窗口外侧子面板，分别展示任务聚合或单次回复的模型、四类 Token、完整 Skill / 工具名称和次数，不遮挡列表；面板随项目详情窗口移动。
- 周期用量卡的模型悬浮窗展示模型排名、占比、四类 Token、费用和参考价模型数量；排行范围继承所在卡片，Token 与费用明细继续支持悬浮查看，在「订阅与额度」中点击对应服务的「API 计费」查看价格规则。

周期与订阅汇总共用 `AgentVistaMetricSurface`，使用主题 `dashboardGrid` 分隔线，移除内层重复边框和阴影；标题统一使用 `headingFont`，仙侠与水墨保留宋体语义。Token 分类文字使用不透明主题色，浅色色板加深分类色以提升可读性。

模型排行弹窗按可见行数、周期副标题和更多模型入口计算高度，上限为 420 pt；前 5 名预览只裁剪条目，不裁剪周期 Token 和 API 等值费用总计。更多模型入口位于列表底部，点击后固定并展开全部。

四类视觉语义保持一致：未缓存输入、缓存输入、可见输出和推理分别使用固定主题色。

调用链使用 `ReplyTraceWindowController` 创建可缩放子窗口，跟随来源层级与关闭生命周期；窄宽度默认隐藏检查器，时间线支持方向键。`DetailReadingWindowController` 为每日用量和模型价格说明提供独立阅读窗口。趋势图例最多两行，更多曲线由菜单选择。

### 14.3 设置

设置使用原生 TabView，尺寸为 640 × 700 pt。外观、看板与摘要、数据与更新、订阅与额度四个分类独立滚动。状态栏预览中的「额度显示设置…」通过 `Category.subscription` 跳转至订阅与额度并定位到摘要选项。

设置页管理：

- `appearance.skin` 独立持久化经典／水墨／青瓷／暮霞／未来科技／仙侠皮肤，未知值回退经典；`appearance.colorScheme` 保存支持切换的皮肤的跟随系统、浅色和深色偏好；`fixedColorScheme` 将水墨、仙侠固定浅色，未来科技固定深色，不覆盖保存值，切回经典、青瓷或暮霞时恢复此前偏好。`AgentVistaPalette` 集中定义六款皮肤的九组色板，经典、青瓷、暮霞按外观解析，水墨、仙侠始终解析为浅色色板，未来科技始终解析为深色色板，切换皮肤时重建窗口的临时展示状态，共享数据与统计状态保持不变。经典额度环刻度、水墨纸纹、山水远舟及额度笔触由确定性的静态 Canvas 绘制，装饰不接收点击，也不进入辅助功能树；额度条长度来自实际剩余额度，水墨山水装饰与数据无关，在额度区下方使用独立高度布局，与重置行分离；印章作为画面右下角落款，右侧统计统一使用 `AgentVistaMetricSurface` 平面分组，在提高对比度时恢复清晰轮廓；水墨另外去除图标底块。皮肤预览卡采用三列紧凑网格并沿用既有偏好键；扩展枚举值 `celadon`、`dusk`、`cyber`、`xianxia`，已移除的 `midnight` 按未知值回退经典。涟漪、落日、电路是静态 Canvas 装饰；仙侠使用独立的 `AgentVistaXianxiaQuota` 左景右数布局，`AgentVistaXianxiaScene` 将月轮、长剑、剑穗与远山绘制在有明确尺寸的左栏，不与额度文字、重置时间重叠；未来科技分段额度条和仙侠细额度条均按实际剩余比例绘制；热力图透明度由皮肤提供并覆盖文字对比度回归测试。
- 皮肤预览卡显示对应字体、额度图形与 Token 分类色，统一使用 68% 示例额度；三列按钮提供选中轮廓、悬浮反馈、独立键盘焦点环和可换行说明。
- 看板置顶及关闭按钮行为（关闭看板／退出应用）。
- 「订阅与额度」按服务列出每个周期和余额，通过「看板」和「状态栏」两个按钮独立切换显示。停用时按钮置灰，仍可点击。[QuotaDisplayPreferences](../Sources/AgentVista/Support/QuotaDisplayPreferences.swift) 将 `QuotaDisplayOption` 映射到 `dashboard.quotas.<option>` 和 `menuBar.quotas.<option>`。SwiftUI 按键观察，AppKit 通过 `QuotaDisplayScope.load` 读取相同配置。
- 升级时仅补齐缺失的键。旧的 `menuBar.showsFiveHourQuota` 对应 AGY 与 GLM 的 5 小时窗口，`menuBar.showsWeeklyQuota` 对应 Codex 和 AGY 的 7 天窗口及 GLM 月度窗口。没有旧值时默认显示，之后各自独立保存。
- 状态栏或刘海下方的摘要展示位置、实时预览、额度口径与倒计时。
- 「数据与刷新」管理本机用量自动刷新、分渠道 `data.automaticRefresh.<service>`、本地手动刷新以及 `antigravity.collectionEnabled`、`data.glm.usageEnabled` 和 `data.deepseek.usageEnabled`。关闭采集保留历史统计。
- 「订阅与额度」管理 `quota.automaticRefreshEnabled` 和 `quota.antigravity.enabled`。首次升级分别继承原自动刷新和 Antigravity 采集的开关状态，后续独立保存。`AntigravityCLIQuotaReader.executable(home:)` 同时供查询和安装检测使用。`antigravityCLISessions` 表示安装和本机会话状态，`antigravityCLI` 表示安装与最近一次额度查询状态，Orca 回落不能证明 CLI 查询成功。
- 「订阅与额度」按服务管理 `glm.collectionEnabled` 与 `deepseek.collectionEnabled`，默认关闭。可配置、测试或移除密钥。旧 `pi.collectionEnabled`、`piFiveHour`、`piMonthly` 分别迁移至 GLM 的同类选项，保留新键已有值。DeepSeek 的余额显示独立于旧窗口设置。
- 「清空并重抓」依次重建 Codex、GLM、DeepSeek、Antigravity，跳过已关闭采集的渠道。切换显示渠道不改变重建范围。
- 来源健康状态。
- 「订阅与额度」管理第一次订阅时间和 `antigravity.manualPlan`，展示 Codex 套餐、Antigravity 套餐及模型价格。手动指定套餐仅影响显示。
- 每个服务名称后的「API 计费」单独打开该服务的计费说明和模型费用。`SubscriptionService` 在 `ServicePricing.swift` 中维护显示选项和报价来源。OpenAI 与 Gemini 按模型前缀分组并复用 `ModelPricingCatalog` 的规则和生效时间。GLM 国内与全球、DeepSeek 人民币与美元使用独立展示价表，切换价表不会变更连接区域、余额币种或本机费用估算。
- 自动检查更新默认开启，自动下载默认关闭。

## 15. 应用状态与更新

`DashboardLoadState` 区分：`loading`、`loaded`、`empty`、`stale`、`failed` 和 `unsupported`。存在部分来源问题时继续展示最后成功数据并明确标记，不回退为预览数字。

更新规则：

- 从 `https://github.com/ychp-ai/AgentVista/releases/latest` 获取最新版本。
- 比较语义化版本，包括预发布标识。
- 下载 `AgentVista-macOS-unsigned.dmg`。
- 使用 Release 提供的 SHA-256 校验信息验证下载文件。
- 安装仍由用户确认，不在后台替换正在运行的应用。

## 16. 失败与兼容策略

- 本机没有 Codex 记录时，仍可加载已导入的 Antigravity 用量或有效额度。
- 单个 rollout 不可读：保留其他来源和上次有效数据。
- Codex 单文件读取或事务失败：保留受控错误类别并在后续刷新重试；即使存在旧的成功检查点，也只在该文件成功处理后清除失败状态。前台每轮额外轮换重试至多 8 个非活跃历史文件，避免历史异常长期阻塞实时刷新。
- JSON 尾行不完整：等待下一次刷新。
- Codex 单行 JSON 损坏时，暂停该文件后续导入，不越过未知累计状态。
- Codex SQLite 被锁：短暂重试后退回文件发现。
- 未知事件：忽略。
- 已知统计事件字段不兼容：标记来源不支持并保留已有统计。
- SQLite 事务失败：回滚事件、聚合、状态和检查点。
- 模型缺失时，Codex 依次查找 turn 和线程索引模型，最终使用 `Unknown Model`。Antigravity 沿用当前上下文的模型，缺失时使用 `unknown`。
- Codex 缺少明确套餐记录时展示「未检测到套餐」。Antigravity 未手动选择且无有效 CLI 推测时，只展示渠道名称。
- 额度过期：不展示为满额。
- 没有真实数据：显示空状态，不展示静态预览数字。

## 17. 测试策略

测试只使用手写或生成的匿名化最小数据，不复制真实对话。XCTest App Host 会注入不可用的测试 Store，并跳过刷新和更新启动逻辑，禁止连接或迁移用户正式的 AgentVista 数据库。

覆盖范围：

- 事件解码、字段缺失、未知载荷和隐私白名单。
- 累计计数转增量、计数回退、四类 Token 拆分和溢出。
- 文件追加、半行、分块边界、截断、替换和归档移动。
- 重复刷新、应用重启、父历史复制和事件指纹幂等性。
- SQLite 迁移、事务回滚、腐坏字段和结构校验。
- 今日、7 日、30 日、累计、可选当前订阅周期、趋势、额度、活动/工作区/模型排行和费用估算。
- 工作区根目录组合归属、同目录跨工作区拆分、目录聚合、任务排序、回复 Token 与生命周期归属、回复级 Skill / 工具聚合，以及无 `turn_id` 活动不被误归属。
- 共享目录下的任务明确项目关联、子代理继承与自身关联优先级、任务移动后的缓存历史纠正及旧备份隔离。
- 项目配置变更时的无新增用量刷新、当前配置优先级、历史根集合绑定、Git 身份变化后的安全修复、同名项目隔离，以及迁移、重启和重建后的数据保留。
- 会话状态乱序、归档正交性、子代理和 stale 新鲜度。
- `DashboardStore` 本地增量刷新与加载状态转换，以及 `DashboardRefreshCoordinator` 的启动时序、自动刷新启停、并发合并和重建排队。
- `DashboardPublicationPolicy` 在启动、订阅变更、前台刷新、历史补齐、额度查询与重建交错时的发布规则。使用临时 SQLite 阻塞重建前的订阅读取，验证旧结果不会让重建中的看板恢复旧快照。
- Codex 默认额度池筛选、周窗口识别、过期观测处理和 rollout 本地读取降级。
- Antigravity 三类来源发现、同 UUID 去重、只读索引、半行与日志改写、项目归属修复。
- CLI 额度及可用模型解析、Orca 默认记录隔离、套餐推测有效期与手动覆盖。
- 读事务期间写入可提交、读快照一致性、只读连接禁止写入、读失败回滚、导入期间查询、重建隔离与偏好变化后补齐数据的发布。暂停内存分析时还会验证另一类查询能完成、新旧提交的用量和来源状态各自一致、取消重建归还查询名额，以及迟到的已取消结果被丢弃。
- 渠道切换、启动导入期间各渠道的首次展示、乱序完成与额度隔离、预热与直接查询一致性、刷新和偏好变更后的缓存失效、空选择、各渠道额度显隐与用量筛选相互独立。
- 四个渠道的按需调用链、节点正文边界、混合模型会话归属及旧版应用数据迁移。
- GitHub Release 版本解析、DMG 下载和校验失败。
- 菜单栏渲染、格式化和偏好配置。

常用验证命令：

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  xcodebuild -project AgentVista.xcodeproj \
  -scheme AgentVista \
  -configuration Debug \
  -destination "platform=macOS" \
  -derivedDataPath /private/tmp/AgentVista-Tests \
  test

./script/build_and_run.sh --verify
```

发布前运行 `bash script/verify_release_app.sh "$APP_PATH"`，其中 `APP_PATH` 指向构建出的 `AgentVista.app`。脚本检查 `arm64` 和 `x86_64` 架构、完整 App 的签名、代码签名标识与 Bundle ID（`com.ychp.AgentVista`）。

### 17.1 全量查询基准

`DashboardQueryBenchmark.testFullHistory` 只在启用 `DASHBOARD_BENCHMARK` 时编译。它在临时 SQLite 库中生成两个渠道 120 天的 10 万条用量、2 万条活动和 3,000 条额度记录，覆盖 1,000 个线程和 1 万次回复。每轮校验工作区、模型、日趋势、订阅趋势和渠道总量。计时范围是 `DashboardQueryService.snapshot`，不含导入、外部额度请求或界面渲染。基准未生成会话生命周期与父子关系。

在 Apple Silicon 上运行以下命令。为允许 XCTest 注入临时签名的宿主，关闭强化运行时的设置只用于这次测试，发布构建保持原配置。

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  xcodebuild -project AgentVista.xcodeproj -scheme AgentVista -configuration Release \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath /private/tmp/AgentVista-PerfTests \
  -parallel-testing-enabled NO -only-testing:AgentVistaTests/DashboardQueryBenchmark/testFullHistory \
  ENABLE_TESTABILITY=YES ENABLE_HARDENED_RUNTIME=NO ONLY_ACTIVE_ARCH=YES CODE_SIGN_IDENTITY=- \
  'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) DASHBOARD_BENCHMARK' test
```

在 `DASH_BENCH` 输出中对比预热一次后连续五次查询的中位耗时。`peakRSS` 是包含样本生成和预热在内的测试宿主进程峰值驻留字节数。分阶段耗时在上述采样结束后另测一次，只用于定位瓶颈。

2026-12-24 在同一台 arm64 Mac 上测得以下结果。不同数据分布与系统负载会影响结果，未将绝对耗时设为测试门槛。

| 全量快照 | 预热后 5 次耗时（毫秒） | 中位耗时（毫秒） | 宿主进程峰值（MiB） |
| --- | --- | ---: | ---: |
| 优化前 | 1083、943、982、927、953 | 953 | 345.7 |
| 优化后 | 469、593、475、473、484 | 475 | 243.5 |
| 优化后独立复测 | 437、419、422、442、504 | 437 | 251.6 |
| 跨刷新复用历史明细与计算结果 | 46、45、44、44、44 | 44 | 267.1 |

**跨刷新复用**。将命令中的 `testFullHistory` 换成 `testRepeatedFullHistory`。每轮追加一条用量，分别用保留历史的服务和新建服务查询同一份已提交数据。随后写入无关表、推进查询时间，再由原服务刷新。计时不包含写入或校验，三种路径均核对工作区、模型、渠道、日趋势和订阅周期。新建服务共用已打开的 SQLite 连接，不代表应用冷启动。

2026-12-24 在同一台机器上运行 6 项 Release 基准，再仅运行 2 项全量查询基准。每列中位数均取自对应场景的 5 次测量。

| 查询场景 | 综合测试中位数（毫秒） | 独立复测 5 次耗时（毫秒） | 复测中位数（毫秒） |
| --- | ---: | --- | ---: |
| 新建查询服务 | 431 | 419、403、398、407、397 | 403 |
| 追加一条用量 | 225 | 196、196、216、198、214 | 198 |
| 仅无关表发生写入 | 52 | 47、46、46、46、46 | 46 |

以上记录对应分日存储前的实现。该版本追加明细时需要重组有序数组。当前实现只替换变化的日期块，仍须更新受影响的汇总和排行。首次读取、跨多日回放、进行中的回复和大量会话元数据都会影响实际耗时。

**按日分块后的复测**。使用本地留存的上版和本次 Release 测试构建，连续运行 `testFullHistory` 和 `testRepeatedFullHistory`。运行顺序为本版、上版、上版、本版，重复两组。每版每种场景合计 20 次。下表为 `testRepeatedFullHistory` 中位耗时，单位为毫秒。

| 路径 | 上版 | 本版 |
| --- | ---: | ---: |
| 新建查询服务 | 406 | 390 |
| 追加一条用量 | 202.5 | 164 |
| 仅无关表发生写入 | 47 | 44 |

`testFullHistory` 结束前记录的宿主进程峰值，四轮上版为 256.0 至 259.5 MiB，本版为 242.0 至 256.5 MiB。首轮本版追加耗时中位数为 229 毫秒，轮间波动明显。以上结果用于比较这组固定输入。追加数据仍可能触发工作区排行和额度归因重算，无法保证每次都更快。

### 17.2 重启后首次切换渠道

`testFirstCodexSelection` 和 `testFirstAntigravitySelection` 分别使用同一组 10 万条合成数据，各自创建新的 `DashboardStore` 和真实数据客户端。加载全部渠道后将前台导入任务暂停 3 秒，此时选择目标渠道。`initial_ms` 记录首次汇总耗时，`first_codex_ms` 和 `first_antigravity_ms` 记录从选择到 Store 提供对应快照的时间，不含 SwiftUI 绘制。

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  xcodebuild -project AgentVista.xcodeproj -scheme AgentVista -configuration Debug \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath /private/tmp/AgentVista-ChannelSwitchDebug \
  -parallel-testing-enabled NO -only-testing:AgentVistaTests/DashboardQueryBenchmark/testFirstCodexSelection \
  -only-testing:AgentVistaTests/DashboardQueryBenchmark/testFirstAntigravitySelection \
  -test-iterations 3 ENABLE_TESTABILITY=YES ONLY_ACTIVE_ARCH=YES CODE_SIGN_IDENTITY=- \
  'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) DASHBOARD_BENCHMARK' test
```

2026-12-24 同一台 arm64 Mac 上的 Debug 基准。各渠道优化前的对照分别取自该渠道尚未开启预热时，双渠道预热完成后各复测三次。

| 目标渠道 | 开启该渠道预热前的首次切换 | 双渠道预热后的首次切换 | 双渠道预热时首次汇总（毫秒） |
| --- | ---: | ---: | ---: |
| Codex | 5,346 毫秒 | 三次均小于 1 毫秒 | 1,322、1,245、1,260 |
| Antigravity | 5,218 毫秒 | 三次均小于 1 毫秒 | 1,323、1,232、1,393 |

预热需要额外的 CPU 和内存，仅在首次加载时运行。实测结果随任务调度及数据分布变化。

同日在本机用 `./script/build_and_run.sh --verify` 分别重启 Debug 应用。看板首次可见后，通过辅助功能从全选切到单渠道，直至读到目标渠道单选且看板内容可见。Antigravity 耗时 47 毫秒，Codex 耗时 67 毫秒。两次都未观察到加载占位，随后恢复全选。各渠道仅测一次，时间包含辅助功能轮询开销。

### 17.3 导入期间的无缓存查询

将 [17.1 的 Release 命令](#171-全量查询基准)中的 `testFullHistory` 换成 `testUncachedQueriesDuringImport`。测试使用 10 万条合成记录，暂停已经获得写入权的导入任务，绕过界面缓存和渠道预热，依次调用生产客户端的 `loadCached(channel:)`。测试校验渠道、总用量与项目用量，并要求三个查询在导入恢复前完成。

2026-12-24 在本机 arm64 Mac 上单次测得 Codex 333 毫秒、Antigravity 114 毫秒、全部渠道 406 毫秒。该基准验证查询无需排在整个导入任务之后，不含 SwiftUI 绘制，也未模拟持续写盘时的资源竞争。读事务期间的并发提交由 `UsageStoreTests` 单独覆盖。

### 17.4 汇总与单渠道并发查询

将 [17.1 的 Release 命令](#171-全量查询基准)中的 `testFullHistory` 替换为 `testConcurrentChannelQueries`，单独运行以便对比测试进程峰值内存。该用例使用同一批 10 万条合成记录，绕过 Store 缓存和预热。在汇总刚取得读取权时发起渠道查询，校验渠道、总量、项目及模型统计。每组先测独立查询，再测与汇总重叠的查询，每次运行重复 5 轮。

`DASH_QUEUE` 输出中，`solo` 为单独查询耗时，`wait` 从发起渠道请求计到进入读取准备，包含任务调度时间，`work` 包含元数据、数据库读取和内存分析，`total` 为渠道请求从发起到返回的总耗时。持续写入组使用另一个连接向同一临时库的独立表每次提交 4 KiB，提交后等待 10 毫秒，保持被测用量不变。这个场景只模拟同库写入，未覆盖真实日志导入或 SwiftUI 绘制。

2026-12-24 在同一台 arm64 Mac 上对照 `dc23402` 与拆分后的实现。两边使用相同的基准代码，各独立运行两次，第二次交换版本运行顺序。表内为各列 10 次采样的中位耗时，单位为毫秒。

| 同库写入 | 渠道 | 优化前等待 | 优化后等待 | 优化前总耗时 | 优化后总耗时 |
| --- | --- | ---: | ---: | ---: | ---: |
| 无 | Codex | 441.5 | 250.5 | 774 | 638.5 |
| 无 | Antigravity | 425.5 | 236.5 | 551.5 | 380 |
| 持续写入 | Codex | 422.5 | 240 | 780.5 | 615.5 |
| 持续写入 | Antigravity | 424 | 241.5 | 541.5 | 376.5 |

四组渠道请求等待缩短约 43% 至 44%。两份查询输入可同时驻留，计算期间也可能竞争 CPU。测试宿主峰值驻留内存（`peakRSS`，含样本生成）从 262.5、263.5 MiB 增至 318.4、319.2 MiB。该测量刻意让请求重叠，结果受机器负载和历史规模影响，不代表日常使用的常驻内存或每次切换的耗时。

### 17.5 单渠道刷新与工作区修复

**刷新至所选渠道就绪**。在 [17.1 的 Release 命令](#171-全量查询基准)中将 `testFullHistory` 替换为 `testSelectedChannelRefresh`。固定 UTC 时间和订阅锚点，启用两个渠道，在临时库生成 7.5 万条 Codex 和 2.5 万条 Antigravity 用量、2 万条活动和 3,000 条额度记录。使用空来源目录，分别模拟 50 个工作区都未绑定和全部绑定的情况。先加载汇总并切换一次每个渠道，随后轮换选中渠道，测量从 `DashboardStore.refreshUsage()` 开始到加载标记消失且所选快照就绪的时间。测试校验渠道、用量、项目与模型用量合计、来源状态及读取次数。

2026-12-24 在同一台 arm64 Mac 上，每组预热后采样 5 次，独立运行两轮。表中为 10 次测量的中位耗时，单位为毫秒。基线为 `cd0809e` 上相同输入和计时边界的测试记录。

| 工作区绑定 | 选中范围 | 原耗时 | 本次耗时 |
| --- | --- | ---: | ---: |
| 全部绑定 | 全部渠道 | 100 | 97.5 |
| 全部绑定 | Codex | 461.5 | 138 |
| 全部绑定 | Antigravity | 243.5 | 105 |
| 均未绑定 | 全部渠道 | 202.5 | 73.5 |
| 均未绑定 | Codex | 612.5 | 78 |
| 均未绑定 | Antigravity | 319 | 75.5 |

本次 60 次采样每次均只进入一次看板读取准备流程，一次准备会执行多条 SQL。两轮独立测试宿主峰值分别为 329.8 和 324.0 MiB，包含建库、预热及各次查询。用量没有持续增长，复用率较高。结果受系统负载影响，不含真实日志解析、外部额度请求或 SwiftUI 绘制，不能代替冷启动首次切换的测量。

**修复候选**。将用例替换为 `testCodexBindingCandidates`，直接测量数据库筛选与按文件分组。传入全部 1,000 个文件 ID，未绑定时取出 75,000 条 Codex 记录，Antigravity 从 25,000 条降到零。全部绑定时无候选。综合测试中，预热后 5 次中位耗时分别为 100 和 26 毫秒。真实刷新只传待复核文件，文件集合为空时跳过候选查询。此处不计日志解码和绑定写入。

### 17.6 导入与跨渠道刷新复测

2026-12-25 在 arm64 Mac 上用 Release 对照 `b93e2ee` 的合成样例。两轮独立测试共 104 个计时样本，取各组中位数。启动次数另计。以下时间均以毫秒为单位。

| 场景 | 基线 | 本次 |
| --- | ---: | ---: |
| 100 份未变化的文件、5,000 个会话，返回的会话行数 | 500,000 | 100 |
| 同一批文件的导入耗时 | 499 | 12 |
| 只追加 1 条 Antigravity 用量，返回的 Codex 修复候选数 | 75,000 | 0 |
| 同一次修复耗时 | 106.16 | 0.44 |
| 所有输入不变，修复耗时 | 0.24 | 0.43 |
| 空目录启动，Antigravity 扫描次数 | 4 | 2 |
| 同一次启动，看板读取准备次数 | 5 | 3 |

文件测试每组 6 次。修复测试每组 10 次，预热 750 个未绑定文件的签名，包含读取候选、分组和核对签名。未变时仍需检查各文件的修订号。空目录启动启用两个渠道，关闭自动刷新和外部额度请求，执行两次。一次读取准备可能包含多条 SQL。

**追加一条 Codex 用量后的刷新**。沿用 [17.5 节](#175-单渠道刷新与工作区修复) 中工作区全部绑定的输入。每次在计时前写入，计时从前台刷新开始，直到 Store 提供所选快照。分组各 10 次，共 60 次，每次只准备一次看板查询。表中各列分别为基线和本次的中位数，分段中位数相加可能与总耗时不同。

| 所选渠道 | 无新写入时总耗时 | 追加后汇总耗时 | 汇总后等待所选渠道 | 追加后总耗时 |
| --- | ---: | ---: | ---: | ---: |
| 全部 | 55 → 56 | 163 → 165 | 0 → 0 | 163 → 165 |
| Codex | 65 → 66 | 164 → 167.5 | 116 → 119 | 281 → 286 |
| Antigravity | 62 → 63 | 163.5 → 175 | 49 → 8 | 213 → 182.5 |

主要收益来自保留未变化渠道的排行。追加记录所属的渠道及共享汇总仍需计算，耗时会受系统负载影响。另按 [17.2 节](#172-重启后首次切换渠道) 暂停前台导入 3 秒，首次切换到 Codex 两轮均小于 1 毫秒，到 Antigravity 两轮均小于 1 毫秒。计时从切换开始，按整数毫秒向下取整，不含之前的首次汇总。所有计时均使用临时库，不含真实会话解析、外部 CLI 请求或 SwiftUI 绘制。

### 17.7 全选刷新后手动切换与分叉核对

对比 `013d67f` 和本轮改动。两个临时工程都使用 arm64 Release，预热后各运行两轮，每轮去除首个样本，保留 5 个样本。下表取 10 次中位数，单位为毫秒。计数与计时探针仅加入临时副本。旧版分叉测试还包含一次匹配与数据库耗时的分段输出。

| 场景 | 改动前 | 改动后 |
| --- | ---: | ---: |
| 全选刷新后切到 Codex，后台校验完成 | 309.37 | 55.23 |
| 全选刷新后切到 Antigravity，后台校验完成 | 116.72 | 28.71 |
| 500 组分叉记录，两文件均未变化 | 21.02 | 0.48 |
| 3,000 组分叉记录，两文件均未变化 | 121.39 | 0.47 |
| 项目概览的 10,000 条回复计数 | 8.194 | 0.024 |

渠道使用 120 天内 10 万条用量、2 万条活动、3,000 条额度和 50 个已绑定项目。每次从全选开始，先完成一次无新增用量的前台刷新。两版都能立即显示缓存，计时持续到所选渠道加载结束。每次校验仍有一次读库准备，历史用量明细分别从 75,000 行和 25,000 行降到 0 行。相同版本再次切回时两版均无读库准备。项目概览对比原来展开排序再计数和直接统计可见回复，另核对单个任务筛选后仍只有 10 行明细。

另对 3,000 组分叉追加三轮独立进程测试。合计每版各取 5 次首次导入与追加的中位数。首次导入中位耗时由 1,437 降至 1,344 毫秒，测试进程峰值常驻内存中位数由 142.3 变为 148.9 MiB。两版分别在 140.9–148.2 和 133.2–155.6 MiB 之间，包含测试宿主和前序样例，无法单独归因于分叉缓存。向父文件追加 120 Token 后，耗时由 236.4 变为 149.0 毫秒，两版均正确增加 120 Token。普通无分叉对照的追加耗时为 3.6 和 5.4 毫秒。

启动测试另用一个已入库且未变的 Antigravity 文件，读取准备次数从 5 降至 3。持续坏行场景中，每轮前台刷新从两次导入、两次读取准备降至各一次，文件修复后下一轮正常恢复。以上均为合成数据，不计个人历史、外部额度请求或 SwiftUI 绘制。

## 18. 构建与发布

本地开发入口为 `script/build_and_run.sh`，支持运行、LLDB、日志、Telemetry 和启动验证。脚本会在构建前以及打开 App 前各停止一次旧进程，并通过 LaunchServices 的默认单实例语义启动，避免重叠的验证流程使用 `open -n` 留下多个 AgentVista 实例。

在默认分支手动触发 [Publish unsigned macOS release](../.github/workflows/unsigned-release.yml)。`highlights` 必填，多个亮点用 `|` 分隔。`prerelease` 和 `replace_existing` 默认为关闭，仅修复同版本附件时启用后者。

1. 发布前只在 `Config/Version.xcconfig` 更新并提交 `MARKETING_VERSION` 与 `CURRENT_PROJECT_VERSION`。
2. 工作流从当前提交读取统一版本配置，正式版生成 `v<版本>`，预发布版生成 `v<版本>-beta`，无需手工填写 Tag。
3. 校验运行分支、语义化版本、正整数构建号以及 Xcode 的实际构建设置，并默认拒绝覆盖已有同版本 Release。
4. 在 macOS 26 runner 上运行测试。
5. 使用 `ARCHS='arm64 x86_64'`、`ONLY_ACTIVE_ARCH=NO`、`CODE_SIGNING_ALLOWED=YES` 和 `CODE_SIGN_IDENTITY='-'` 构建 Release。通过 `script/verify_release_app.sh` 校验两种架构及完整 App 的临时签名；复制到 DMG 暂存目录后再次验证。
6. 创建包含 `AgentVista.app` 与 Applications 快捷方式的压缩 DMG。
7. 为 DMG 生成独立 SHA-256 校验文件，文件内容只引用 DMG 文件名，便于下载后直接校验。
8. 根据手动输入的版本亮点生成结构化中文版本说明，包含安装与校验、旧版迁移、芯片支持、首次打开方式、附件、已知限制和完整变更链接。
9. 创建 GitHub Release，正式标题固定为 `AgentVista v<版本号>`，Tag 指向工作流触发时的源码提交。

当前产物：

- `AgentVista-macOS-unsigned.dmg`
- `AgentVista-macOS-unsigned.dmg.sha256`
- GitHub 自动生成的 `Source code (zip)`
- GitHub 自动生成的 `Source code (tar.gz)`

GitHub 已为每个 Release 标签自动提供 ZIP 和 tar.gz 源码快照，因此工作流不再上传重复的自定义源码包，也不再生成与 DMG 独立校验文件内容重叠的 `SHA256SUMS.txt`。更新已有 Release 时会清理这些旧附件。

当前 DMG 未使用 Developer ID 签名或 Apple 公证。可信下载通过 SHA-256 校验后，如首次启动提示无法验证开发者，可在“系统设置 → 隐私与安全性”中选择“仍要打开”；不要绕过应用损坏或恶意软件警告。[Apple 官方说明](https://support.apple.com/zh-cn/102445)

正式无警告分发需要 Apple Developer Program、Developer ID Application 签名和公证。

不得通过 `CODE_SIGNING_ALLOWED=NO` 跳过完整 App 签名：链接器自动生成的 Mach-O 临时签名没有绑定 Info.plist 与资源，签名标识也可能退化为可执行文件名。已观察到这种安装包导致 TCC 反复报告 `Failed to match existing code requirement`，同一进程刚获准访问文稿目录便再次弹窗。完整 ad-hoc 签名用于保证单个构建的完整性和权限身份匹配，不保证不同构建之间沿用授权；需要跨版本稳定身份时应引入正式证书，不得将指定要求放宽为仅匹配 Bundle ID 来绕过系统验证。

## 19. 关键设计演进

| 日期 | 决策 |
| --- | --- |
| 2026-12-31 | 接入 GLM 和 DeepSeek 本机用量、任务名与调用链。PI 会话按实际模型归类。分开配置本机采集与账户查询，合并订阅、额度显示和分服务计费入口，更新 Codex 套餐并移除提醒模块 |
| 2026-12-24 | 普通前台刷新复用汇总输入，历史明细按日分块，额度归因移出读事务。拆分 Codex 文件导入、工作区修复及详细看板，按渠道和文件筛选修复候选 |
| 2026-12-25 | 保护 Codex 自动回放和分叉恢复，按时隐藏过期额度，隔离项目筛选，复用渠道历史与已核对分叉，减少启动查询和持续异常重试。保持数据库 v21 |
| 2026-12-25 | 取消后重试分叉去重，统一汇总与渠道时效处理，合并启动扫描和额度补查。v21 按来源文件记录修订，隔离工作区复核和渠道排行失效 |
| 2026-12-24 | v20 记录用量变化的日期，汇总刷新复用历史明细、区间小计和满足条件的排行。详见[全量查询基准](#171-全量查询基准) |
| 2026-12-24 | 看板读库和内存分析分离。汇总与单渠道可交错执行，重建与截断回放独占两个查询名额，详见[并发查询基准](#174-汇总与单渠道并发查询) |
| 2026-12-21 | 接入 Antigravity IDE、CLI 和 Orca 托管会话，增加按渠道查询、独立额度池、CLI 套餐推测、Gemini 定价与调用链（迁移 v18–v19） |
| 2026-12-21 | CodexVista 更名为 AgentVista，更新工程、发布源和应用标识，兼容两代旧版统计和偏好设置 |
| 2026-10-23 | 调用链第二批：子代理身份与独立配置、协作状态、上下文容量与压缩区间并集、执行会话关联、插件和 MCP 只读声明；保持内存白名单边界 |
| 2026-10-23 | 调用链命令节点显示具体工具名，保留显式调用名称与命名空间，区分执行启动、会话交互和用户 Shell，未知工具明确标记 |
| 2026-10-23 | 主概览支持展开与收起，按用户偏好默认展开；任务/回复优先，设置五分类，图例与表格优化，菜单摘要展开、完整阅读窗口及调用链缩放 |
| 2026-07-10 | 建立原生 SwiftUI/AppKit 工程、菜单栏、看板、设置和统一运行脚本 |
| 2026-07-10 | 看板从滚动式 1040 × 700 收敛为 920 × 620 紧凑布局 |
| 2026-07-10 | 周期扩展为今日、7 日、30 日、累计四宫格 |
| 2026-07-11 | 强化双额度环和周期总量视觉层级 |
| 2026-07-11 | 四类 Token 增加占比，并统一非重叠统计口径 |
| 2026-07-12 | 趋势范围移入趋势卡，底部趋势扩展为全宽 |
| 2026-07-14 | 从静态预览切换到索引辅助的增量 JSONL 导入与本地 SQLite |
| 2026-07-20 | 工程版本收敛到 `Config/Version.xcconfig`，发布流程从当前提交自动生成 Tag |
| 2026-07-20 | 增加按模型 Token 排行、内置 API 标准价格和等值费用明细 |
| 2026-07-20 | 用量刷新与官方额度刷新解耦，增加按需调度和本地额度缓存（迁移 v9） |
| 2026-07-30 | 项目任务支持按回复查看四类 Token、状态和耗时（迁移 v10） |
| 2026-07-31 | 项目排行改为独立详情窗口；增加概览、任务、回复标签，以及窗口外完整 Skill / 工具调用悬浮面板 |
| 2026-08-07 | Skills 排行改为先按命名空间归组再应用 Top 20，并增加悬浮细分明细 |
| 2026-08-11 | 用量一级口径改为 `workspace_roots` 工作区组合；同目录跨工作区分别归属，详情内继续展示目录、任务和回复（迁移 v11） |
| 2026-08-11 | 旧记录增加工作目录推测身份并与确定工作区分开；任务名增加代理昵称和角色安全回退（迁移 v12） |
| 2026-08-11 | 工作区名称优先使用 Codex 项目元数据，归档名称进入安全目录表；Git worktree 与主目录按仓库身份合并（迁移 v13-v14） |
| 2026-08-11 | 同名单目录工作区增加安全查询归并：共享项目路径或仓库身份时合并路径/仓库历史 ID，仅同名不合并 |
| 2026-08-11 | 增加持久化工作区别名，经确认的历史临时身份可显式并入目标工作区（迁移 v15） |
| 2026-08-20 | 删除独立账户额度请求、代理检查和官方缓存，只读取 rollout 中的本地 7 天额度（迁移 v16） |
| 2026-08-21 | 增加跟随系统、清爽浅色和科技深色三种色系，并统一看板、菜单栏弹窗、设置与项目详情外观 |
| 2026-08-21 | 看板加载状态改为与真实布局一致的动画骨架，并兼容系统“减少动态效果”设置 |
| 2026-08-21 | 展开看板增高至 920 × 666，当前订阅周期模式增高至 920 × 728，避免下方分析列表出现半行裁切 |
| 2026-08-21 | 子代理 Token、模型和 Skill / Tool 调用递归归并到根主任务与实际创建它的主回复 |
| 2026-08-24 | 前台刷新遇到短暂 `stale` 结果时自动二次确认，确认期间保持刷新状态，减少部分数据提示闪烁 |
| 2026-08-24 | 移除重复看板头部并将普通/订阅周期高度压缩至 920 × 618 / 920 × 680，同时保留用户主动放大的窗口尺寸 |
| 2026-08-24 | 新增今日任务分析页和独立任务详情，按状态与更新时间排序，并复用回复明细和窗口外调用悬浮面板 |
| 2026-08-24 | 子代理生命周期保持独立，不再用子代理的完成、中断或回滚事件覆盖仍在运行的父任务状态 |
| 2026-08-27 | 项目、任务与回复增加 AI 工作时长统计；进行中的回复按查询窗口裁剪，子代理归并到主回复且不重复计时 |
| 2026-08-27 | 模型排行移入今日、7 日、30 日、累计和可选订阅周期用量卡；悬浮预览前 5 名，固定后展开全部排行 |
| 2026-08-27 | 模型费用说明集中到设置页；未收录独立价格的模型统一采用 GPT-5.5 参考价并以 `≈` 标记 |
| 2026-08-28 | 用户界面术语由“工作区”统一为“项目”，项目详情支持从任务明细直接筛选对应回复 |
| 2026-08-28 | 移除看板收起模式并优化项目空状态，使主看板交互与布局保持单一、稳定 |
| 2026-09-03 | 按固定 Codex 项目 ID 保存当前配置与历史根集合绑定，改名或目录调整无需新增用量即可刷新；结构 v17 保留已有用量和检查点 |
| 2026-09-03 | 历史 Git 身份变化时以原 Token 字节位置、线程、turn 和根集合证据修复项目关联，不改变用量；歧义根集合保持独立 |
| 2026-09-03 | 关联目录仅展示安全名称，移除缺少真实归属依据的目录级 Token、占比与用量状态 |
| 2026-09-04 | 新增可选刘海摘要，复用状态栏数据与弹窗；按屏幕安全区域定位，无刘海时自动回退状态栏 |
| 2026-09-04 | 刘海摘要按内容自适应宽度，统一提高倒计时字号；模型排行收紧高度并将更多模型入口整合进列表 |
| 2026-09-04 | 更名为 CodexVista，统一工程、Bundle ID 与发布源；以 SQLite backup 接续旧数据库并一次性合并支持的偏好，不覆盖新版已有数据 |
| 2026-09-04 | 提供经典、水墨、青瓷、暮霞、未来科技、仙侠六款皮肤，状态栏、刘海及弹窗共享主题；修复工具栏布局变化和切换皮肤时的看板尺寸保持 |
| 2026-09-04 | 周期统计使用平面分组与主题细线，加深浅色 Token 分类色；皮肤预览呈现实际字体及额度样式并完善键盘焦点 |
| 2026-09-04 | 文档截图统一由当前组件和匿名快照导出，覆盖主要页面、业务悬浮卡、设置与全部皮肤，保存可核验的来源清单 |
| 2026-09-07 | 额度重置不足一小时改为分钟级倒计时；新增 GPT-6 Astra 标准 API 等值费用，并统一展示四类 Token 占比与配色 |
| 2026-09-08 | 今日任务点击后直接打开合并用量与调用详情的独立窗口；任务、项目和回复详情进一步统一公共 Token 组件与紧凑布局 |
| 2026-09-08 | 用量趋势增加总量及按模型曲线、图例筛选和悬浮分项费用，复用模型聚合与定价规则 |
| 2026-09-11 | 顶部各统计周期增加回复累计 AI 工作时长；排除 Codex 可视化辅助目录，并将历史工作目录推测记录安全归入唯一匹配的项目 |
| 2026-09-16 | 趋势与日历共用单日用量悬浮卡，默认突出总 Token、四类构成和等值费用；模型明细按需展开并保持卡片显示，趋势按横向日期稳定选择最高可见节点 |
| 2026-09-18 | 项目任务明细在根任务下缩进展示子代理，并支持独立搜索、排序、悬浮与回复下钻；独立行仅作明细投影，不重复累计项目汇总 |
| 2026-09-18 | 每日趋势与日历基于既有额度观测展示变动记录，并按同日、同重置窗口和同套餐的有效区间估算每 1% Token；悬浮卡固定尺寸并统一为单层滚动 |
| 2026-09-20 | 菜单栏弹窗新增近 7 天完整额度变化曲线，保留跨周期消耗与回升、压缩连续平点，并在冲突、无效观测和已过期重置边界处断线 |
| 2026-09-23 | 按 Codex 0.155.0 可选列表补充 GPT-6 Sol / Luna，并使用官方标准 API 价格计算等值费用 |
| 2026-09-28 | 手动和自动扫描成功后即使额度未变化，也重新查询并发布最新用量快照与刷新时间 |
| 2026-09-29 | 用量日历增加日 / 周切换，按 UTC 周一至周日汇总完整周，跨月与跨年保留相邻月份数据并提供周明细 |
| 2026-09-29 | 菜单栏额度图增加今日 / 7 日范围与周期累计 Token 叠加，悬停展示节点增量；额度曲线改用单调插值避免过冲 |
| 2026-09-29 | Release App 改为完整 ad-hoc 签名，并在打包前后验证 Universal Binary 架构、签名完整性和应用标识 |
| 2026-10-08 | 兼容 Codex 为历史 Guardian 权限检查补填标题的记录，继续从任务与回复明细排除内部检查且保留真实 Token 总量 |
| 2026-10-08 | 补充 GPT-6.1 Sol 独立标准 API 价格 2 / 0.1 / 10，并验证模型、回复、任务和订阅周期费用一致 |

## 20. 文档截图与复现

```bash
python3 script/export_screenshots.py
```

脚本使用 Python 3 和当前 Xcode 编译器，在临时目录构建独立 `AgentVistaDocs.app`，并编译项目内置的 Zstandard 解码器。它复用当前组件，在临时源码副本中开放私有视图和状态入口，并固定组件使用的当前时间；不修改生产源码，不加入正式 App Target。`script/screenshots/DocumentationFixture.swift` 提供手写的匿名快照，看板展示 Codex 周额度及 Antigravity 的 Gemini 5H 和 7d。菜单栏弹窗另含 GLM Lite 套餐、5 小时额度和 DeepSeek 人民币余额。皮肤与摘要对照只使用 Codex 周额度。套餐与 API 计费视图分别导出。数据和更新服务分别注入测试替身，不连接任何来源的原始目录或正式数据库，不发起下载。

截图应用使用独立 Bundle ID 与进程内易失偏好，不改变 AgentVista 的皮肤、订阅时间或刷新设置。通过 `NSHostingView` 与 AppKit 以 2× 导出当前视图。设置截图直接导出各分类的生产内容，原生工具栏因离屏材质渲染限制另行交互检查；悬浮组件单独导出；不再导出无法可靠捕获的原生重建确认图。文档页头用于标注场景和示例数据，不能当作真实系统标题栏。

所有图片成功生成后才复制到 `docs/images/`；`manifest.json` 记录源码提交、源码、资源与导出脚本的联合 SHA-256、固定示例时间、图片尺寸和文件哈希。六款皮肤九组配色放在 `docs/images/themes/`。这条流程验证组件能渲染，不替代真实窗口定位、鼠标悬浮、键盘焦点测试；运行最新产品仍使用 `script/build_and_run.sh --verify`。

## 21. 维护原则

- 修改 Token 口径、事件指纹、额度池、工作区或目录身份语义时，必须评估数据库迁移和历史重抓。
- 引入原生 framework、dylib 或命令行工具时，必须验证同时支持 `arm64` 与 `x86_64`。
- 增加新的 Codex 或 Antigravity 字段前，先确认其统计必要性和隐私边界。
- 不以未知字段或缺失生命周期事件推断用户状态。
- 所有刷新入口必须保持幂等，检查点必须与业务数据原子提交。
- 调整模型价格目录时必须同步价格来源说明、参考价回退策略和查询测试；不能把 API 等值估算描述为订阅账单或官方额度。
- README 面向用户；本文档面向开发与维护，架构变化应同步更新本文档。

## 22. 应用更名与本地数据迁移

应用、Target、Scheme、模块和 Bundle ID 已统一为 AgentVista（`com.ychp.AgentVista`），更新源为 `ychp-ai/AgentVista`。`AppIdentityMigration` 分别为偏好和数据库选择迁移来源。优先使用 CodexVista，缺少对应来源时回退到 SpendScope。启动时只从一个旧偏好域导入支持的设置，保留新域已有值并记录一次性标记。新版数据库不存在时，以 SQLite backup 从旧数据库读取完整快照（包含已提交的 WAL），关闭后原子移入 `~/Library/Application Support/AgentVista/AgentVista.sqlite`。旧数据库保留，不迁移下载缓存、不修改原始 Codex 记录、不改变数据库 schema；失败时不发布半成品，下次启动可重试。
