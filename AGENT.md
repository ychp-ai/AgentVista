# AgentVista Agent 开发指南

本文档用于约束在 AgentVista 仓库中工作的自动化开发 Agent。开始修改前先阅读本文件；涉及架构、统计口径、存储或发布流程时，同时阅读 `docs/TECHNICAL_ARCHIVE.md`。

## 1. 项目目标

AgentVista 是一款原生 macOS 菜单栏应用，用于读取本机 Codex CLI / Desktop、Antigravity IDE / CLI / Orca 托管会话以及 GLM、DeepSeek 的本机用量记录，并展示 Token 用量、已观测的官方额度与余额、趋势、活动/项目/模型排行和 API 等值费用估算。

必须保持以下产品边界：

- 所有统计和导入进度只保存在本机。
- 后台统计导入不读取提示词、回复、摘要、推理正文或工具输入输出；Antigravity 文件/目录类工具调用的路径字段例外，仅在内存用于 Skill 与项目身份识别，不保存完整路径或其他参数。仅当用户打开模型、推理、回复或受支持的工具节点的“输入 / 输出”详情时，可按需读取该回复的本地文本片段（包括记录中的工具调用参数和返回）；只在当前详情的内存中保留，不入库、不写日志、不上传。不得主动读取记录引用的附件、文件内容、项目代码或认证文件。
- 不读取认证文件内容，不保存原始 Git remote 或完整项目路径。AgentVista 自身保存的用户提供的 GLM Coding Plan 与 DeepSeek API Key 除外：以仅本用户可读的文件保存在本机，不写日志、不入库、不进 UserDefaults，仅用于向对应服务查询额度或余额。
- 不修改或删除 Codex、Antigravity、Orca、ZCode、DeepSeek CLI 或 PI 原始文件和数据库。
- 不把 API 等值费用估算描述为订阅实际账单或服务商额度。暂不实现账单对账、账户预算管理、API Key 实际消费分析、账号体系、云同步或跨设备汇总。

## 2. 技术基线

- 平台：macOS 14.0 及以上。
- 工程：`AgentVista.xcodeproj`，共享 Scheme 为 `AgentVista`。
- 语言：Swift 6。
- UI：SwiftUI、AppKit、Swift Charts。
- 并发与状态：Swift Concurrency、Observation。
- 存储：系统 SQLite3。压缩历史读取内置官方 Zstandard 精简 C 解码器；来源、许可证和更新步骤见 `Sources/AgentVista/Vendor/Zstd/README.md`，不依赖外部命令或包管理器。
- Bundle ID：`com.ychp.AgentVista`。
- 发布架构：Universal Binary，必须同时包含 `arm64` 和 `x86_64`。
- 发布渠道：GitHub Releases；当前 DMG 未签名、未公证。

不要无充分理由引入第三方依赖、额外构建系统或新的持久化框架。确需引入时，先说明体积、隐私、Universal 架构和长期维护影响。

## 3. 目录职责

```text
Config/Version.xcconfig    工程与发布版本的唯一来源
Sources/AgentVista/
├── App/                  应用入口、生命周期、共享状态和刷新协调
├── Data/
│   ├── Codex/            来源发现、事件解码、增量导入和会话归约
│   ├── Antigravity/      多来源发现、增量导入与按需调用链
│   ├── Accounts/         GLM、DeepSeek 本机用量、调用链与独立账户查询
│   ├── Providers/        渠道协议、调度、来源状态和调用链路由
│   ├── Dashboard/        看板查询、统计分析与会话查询
│   └── Storage/          SQLite、迁移、事件、聚合和检查点
├── Features/
│   ├── Dashboard/        详细看板、日历、活动/项目/模型排行和费用明细
│   ├── MenuBar/          状态栏项目和弹窗
│   └── Settings/         设置窗口
├── Models/               UI 与查询层共享模型
├── Resources/            App、状态栏和各服务图标
└── Support/              偏好、更新、模型价格、格式化和设计系统

Tests/AgentVistaTests/    XCTest 单元与集成测试
script/                   构建、运行、日志和版本说明脚本
.github/workflows/        GitHub Actions 测试与发布流程
docs/                     截图和技术档案
```

核心数据链路入口：

| 领域 | 入口文件 |
| --- | --- |
| 渠道接入与调度 | `Sources/AgentVista/Data/Providers/UsageDataSource.swift`、`LiveDashboardDataClient.swift` |
| 数据源发现 | `Sources/AgentVista/Data/Codex/CodexSourceDiscovery.swift` |
| 增量 JSONL 读取 | `Sources/AgentVista/Data/Codex/IncrementalJSONLReader.swift` |
| 事件白名单解码 | `Sources/AgentVista/Data/Codex/CodexEventDecoder.swift` |
| Token 增量计算 | `Sources/AgentVista/Data/Codex/UsageAccumulator.swift` |
| 幂等导入 | `Sources/AgentVista/Data/Codex/CodexImporter.swift` |
| Antigravity 发现与导入 | `Sources/AgentVista/Data/Antigravity/AntigravitySourceDiscovery.swift`、`AntigravityImporter.swift` |
| 账户级额度源协议 | `Sources/AgentVista/Data/Providers/QuotaObservingSource.swift` |
| 账户额度与余额 | `Sources/AgentVista/Data/Accounts/`、`Sources/AgentVista/Support/AccountCredentialStore.swift` |
| GLM、DeepSeek 按需调用链 | `Sources/AgentVista/Data/Accounts/LocalModelReplyTraceReader.swift`、`LocalJSONTrace.swift`、`LocalZCodeTrace.swift` |
| Antigravity 按需调用链 | `Sources/AgentVista/Data/Antigravity/AntigravityReplyTraceReader.swift` |
| SQLite 存储 | `Sources/AgentVista/Data/Storage/UsageStore.swift` |
| 看板查询 | `Sources/AgentVista/Data/Dashboard/DashboardQueryService.swift` |
| 模型价格 | `Sources/AgentVista/Support/ModelPricing.swift` |
| 模型排行界面 | `Sources/AgentVista/Features/Dashboard/ModelUsagePanel.swift` |
| 全局界面状态 | `Sources/AgentVista/App/DashboardStore.swift` |
| 软件更新 | `Sources/AgentVista/Support/AppUpdateService.swift` |

## 4. 不可破坏的实现约束

### 数据与隐私

- 统计链路只解码统计白名单中的最小字段；正文详情使用独立、有限额、可取消的读取器。不得把完整 JSON、消息正文或工具参数写入日志或数据库；正文按原始文本展示，不执行内容，不加载外部资源。
- Codex 与 Antigravity 的索引数据库必须只读访问。索引不可用时应降级到文件系统发现，不能阻断全部导入。
- Codex 页面展示名称优先从只读索引的 `threads.name` / `threads.title` 临时读取；系统模板不可透传，仅可使用 `agent_nickname`、`agent_role` 或 `source` 中的安全代理类型元数据生成回退名称。名称不得写入 AgentVista 数据库、日志或网络请求；不得用第一条用户消息生成回退标题。
- GLM 和 DeepSeek 任务名只从 ZCode 会话表、DeepSeek CLI 标题事件、PI 会话名称或 Orca 的 PI 会话索引读取。Orca 原生句柄必须精确匹配已发现的 PI 文件，不跟随外部路径，不读聊天日志。标题只在内存展示，不写入统计库、日志或网络请求。
- 项目身份只保存派生 ID、展示名和哈希指纹，不保存原始 remote 和完整路径。
- 测试只能使用匿名合成数据，不能提交真实 rollout、认证信息或对话内容。

### Token 统计

- `total_token_usage` 是线程内累计快照，必须计算正增量，不能逐条直接求和。
- 计数回退时开启新分段，不能产生负 Token。
- 四类 Token 必须保持互不重叠：未缓存输入、缓存输入、可见输出、推理输出。
- 每日统计继续按 UTC 日期归属，除非产品明确改变口径并同步迁移、测试和文档。
- 7 天额度按 `window_minutes = 10080` 识别。
- 额度过期且没有新观测时不得推断为 100%。
- Codex 7 天额度与 Token 用量必须通过同一条本地 rollout 增量导入路径读取；只接受 `limit_id = codex` 且 `window_minutes = 10080` 的额度观测，不启动 Codex app-server、不发起独立 Codex 账户请求，也不依赖系统代理或额度缓存。
- API 等值费用优先使用显式收录的模型价格；未收录独立价格的 Gemini 模型按 Gemini 4 Hydrogen 参考价回退，其他模型按 GPT-5.5 参考价回退，均须标记为近似值，不能按相似名称猜价。长上下文、缓存写入等无法从聚合事件可靠还原的附加倍率不得计入总额。
- 额度只展示官方百分比，不以 API 等值费用或美元预算换算。Codex 周额度和 Token 归因只使用 Codex 来源；Antigravity 额度可运行用户本机 `agy usage --json` 请求官方数据，失败时只读 Orca 本地默认额度观测并标明来源和时间，不合并不同来源或账户。Codex 与 Antigravity 不得自行读取认证文件或直接调用额度接口。
- GLM Coding Plan 额度允许用用户在设置中提供的 API Key 直接请求智谱额度接口。Key 只出现在 Authorization 头，只发往用户所选区域端点（国内 `open.bigmodel.cn` / 全球 `api.z.ai`），不跟随重定向，不携带任何本机统计数据；不读取 PI 的 `auth.json`。最短请求间隔 60 秒，超时 15 秒，响应上限 512 KiB，与 Antigravity CLI 同一刷新触发点。请求失败保留上次观测直至其重置时间过期，无回落来源。响应解析按白名单校验，未知条目丢弃不猜测。套餐等级随同一份额度响应读取，仅用于当前账户展示，不归因到历史调用。
- DeepSeek 只使用用户单独提供的密钥向 `https://api.deepseek.com/user/balance` 查询可用余额，按原币种显示，不转换为百分比。密钥与 GLM 分离，沿用相同的请求限制与隐私保护。余额在上次成功查询 5 分钟后失效。
- 额度与用量分开计量。Codex 额度持久化并归因，Antigravity、GLM 额度与 DeepSeek 余额只在内存按账户观测，不归因、不参与 Codex 额度曲线。
- 用量渠道只有 Codex、Antigravity、GLM 和 DeepSeek。ZCode 仅按 `model_usage` 中已完成的 GLM 请求计量，调用链可关联同会话的轮次、消息与工具元数据。DeepSeek CLI 和 PI 会话按模型归入 GLM 或 DeepSeek，按客户端、会话与消息 ID 去重。用量导入不读取密钥、不发起联网请求。
- Antigravity 套餐可根据当前 CLI 的 Gemini 额度窗口和 `agy --output-format json models` 返回的可用模型进行粗略推测，必须标注 CLI 来源，手动选择优先；模型和窗口不能可靠区分 Pro 与 Ultra，也不能根据 Orca 未确认账户的额度推测套餐。结果只用于展示，不参与额度或用量计算。
- 用量渠道筛选首次默认全选，重启后保留选择。GLM 与 DeepSeek 独立配置，联网查询默认关闭。「订阅与额度」按服务配置看板和状态栏展示，菜单栏弹窗跟随看板配置，刘海及状态栏预览跟随状态栏配置。显示设置不改变采集或用量统计。

### 增量导入与存储

- 文件检查点只能推进到已完整提交的换行之后；半行留待下次读取。
- 文件移动、归档、重复扫描和应用重启不得重复累计同一事件。
- 事件、聚合、上下文和检查点应在同一事务中提交，失败时整体回滚。
- 修改表结构时增加显式迁移，并覆盖旧数据库升级路径；不要直接假设全新数据库。
- 手动刷新、自动刷新和全量重建必须共享同一统计口径。
- 「数据与刷新」只管理本机用量采集和刷新，菜单栏 5 秒轮询只读取本机用量。「订阅与额度」管理联网查询、密钥、额度刷新和显示。Antigravity 的 `agy` 查询与本地用量采集独立。CLI 是否安装按可执行文件判断，联网查询结果不代表已导入会话。
- 已确认的 Codex 项目配置及历史根集合绑定在重启和全量重建后保留；不得仅按名称或目录重叠猜测项目归属，也不得为了更新项目配置改写 Token 事件或导入检查点。
- 会话起始工作目录不能证明各目录的实际消耗；关联目录仅展示安全名称，不展示或均分目录级 Token。

### UI 与状态

- 生产界面不得使用静态预览数字兜底。
- 加载、正常、空、过期、失败和不兼容状态要保持可区分。
- 菜单栏、弹窗、看板和设置应继续复用共享状态与设计系统，避免平行实现同一指标或格式。
- 新增用户设置时，补充默认值、持久化、界面入口和相关测试。

## 5. 开发流程

修改前：

1. 确认改动属于采集、标准化、存储查询、状态还是展示层。
2. 阅读相邻实现和对应测试，优先沿用现有模型与命名。
3. 涉及统计口径、隐私边界、数据库或发布产物时，先检查技术档案中的相关约束。

修改时：

- 保持改动聚焦，不顺带重构无关模块。
- 优先修复根因，不在 UI 层掩盖数据层错误。
- 对未知或未来 Codex 字段采取安全降级，不猜测业务语义。
- 保留工作区中已有的无关改动，不覆盖或删除不属于当前任务的内容。
- 不提交 `.build/`、`DerivedData/`、`xcuserdata/`、`.DS_Store`、DMG 或其他生成文件。

修改后：

1. 运行与改动最接近的测试。
2. 数据口径、导入或存储变更应运行完整测试。
3. 构建或界面变更至少执行一次构建；需要实际启动时使用项目脚本。
4. 每次功能迭代完成后，必须使用当前工作区的最新代码通过项目脚本重新构建并重启一次应用，确认运行进程来自本次生成的 App。
5. 同步更新受影响的 README、技术档案或发布说明。
6. 检查 `git diff --check` 和最终 diff，确认没有敏感数据及无关文件。

## 6. 构建、运行和测试

统一使用项目脚本构建并启动：

```bash
./script/build_and_run.sh
./script/build_and_run.sh --verify
```

脚本会按工作区路径隔离 DerivedData，在源码、资源、工程配置或脚本输入变化时自动清理当前工作区的构建产物，并验证启动进程来自刚生成的 App。每次迭代后启动前，Agent 必须确认预期改动确实位于当前工作区；不得绕过脚本启动固定 DerivedData 或 `/Applications` 中的旧副本，也不要复用其他 worktree 的构建目录。

调试和日志：

```bash
./script/build_and_run.sh --debug
./script/build_and_run.sh --logs
./script/build_and_run.sh --telemetry
```

完整测试：

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  xcodebuild -project AgentVista.xcodeproj \
  -scheme AgentVista \
  -configuration Debug \
  -destination "platform=macOS,arch=arm64" \
  -derivedDataPath /private/tmp/AgentVista-Tests \
  test
```

验证原则：

- 纯文档改动：检查链接、命令、Markdown 和 `git diff --check`。
- UI 或格式化改动：运行相关测试并构建 App；必要时启动验证。
- 解码、Token、导入、SQLite、查询或迁移改动：运行完整 XCTest。
- 发布工作流改动：解析 YAML，检查所有 Shell 片段，并本地运行可独立执行的脚本。
- 不要声称未实际执行的构建、测试、启动或发布已经成功。

## 7. 发布约束

发布入口为 `.github/workflows/unsigned-release.yml`，只能在明确要求发布时触发。

- `Config/Version.xcconfig` 是工程版本的唯一来源；不得在 `project.pbxproj`、Swift 源码或文档中重复维护当前版本字面量。
- 发布前更新并提交 `MARKETING_VERSION` 与 `CURRENT_PROJECT_VERSION`；工作流只读取当前提交中的配置，不自动修改或推送版本文件。
- Release Tag 由 `MARKETING_VERSION` 自动生成，必须指向触发工作流的 `GITHUB_SHA`。
- 正式标签使用 `v<语义化版本>`；预发布标签固定使用 `v<版本>-beta`。
- 已存在的同版本 Release 默认不得覆盖；仅修复发布附件时可显式启用 `replace_existing`。
- Release App 必须使用 `ARCHS='arm64 x86_64'`、`ONLY_ACTIVE_ARCH=NO` 构建，并通过 `lipo` 验证。
- Release 标题固定为 `AgentVista v<版本号>`。
- 工作流只上传 `AgentVista-macOS-unsigned.dmg` 和对应 `.sha256`。
- ZIP 与 tar.gz 源码包使用 GitHub 根据标签自动生成的附件，不重复上传自定义源码包。
- DMG 校验文件必须只引用同目录下的 DMG 文件名，保证下载后可直接执行 `shasum -a 256 -c`。
- 版本说明必须面向用户，包含版本亮点、安装方法、系统与芯片支持、未签名打开方式、附件说明、已知限制和完整变更链接。
- 当前包未签名、未公证，不得描述为已签名、安全警告已消除或可无提示安装。
- 不要在没有用户明确授权时创建 Tag、Release、推送分支或删除远端附件。

## 8. 文档维护

- `README.md` 面向用户，描述产品能力、安装、隐私、使用、开发和发布方法。
- `docs/TECHNICAL_ARCHIVE.md` 面向开发维护，记录架构、统计口径、迁移、兼容与演进决策。
- 行为发生变化时更新现在时描述，删除已经失效的步骤，不保留互相矛盾的旧说明。
- 新增截图时放入 `docs/images/`（皮肤图放入 `themes/`），使用稳定、可读的文件名，并提供有意义的替代文本。
- 全量更新文档截图使用 `python3 script/export_screenshots.py`；当前组件与手写匿名数据通过独立应用导出，不使用真实任务、项目路径或用量。同步检查 `docs/images/manifest.json`、图片布局和所有相对链接。
- 截图脚本只在临时源码副本中开放私有视图和固定时间，不得为截图修改生产行为或引入运行时示例数据兜底。原生窗口交互仍用最新产品单独验证。

## 9. 完成交付标准

交付说明应包含：

- 实际完成的结果和涉及的文件。
- 执行过的测试、构建或验证命令及结果。
- 尚未验证的内容和剩余风险。
- 用户下一步需要执行的操作，例如提交、推送或在 GitHub Actions 中触发发布。

不要仅描述计划；在授权范围内完成实现和验证后再交付。
