<p align="center">
  <img src="Sources/AgentVista/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon-128@2x.png" width="128" alt="AgentVista 图标">
</p>

<h1 align="center">AgentVista</h1>

<p align="center">在 macOS 菜单栏查看 Codex 与 Antigravity 用量和趋势。</p>

<p align="center">仅在本机运行 · 无需额外登录 · 不上传使用数据</p>

AgentVista 是一款原生 macOS 菜单栏应用。它读取 Codex 和 Antigravity 保存在本机的使用记录，将分散的 Token、额度、项目和调用数据整理成菜单栏摘要与详细看板。

AgentVista 是第三方本地工具，并非 OpenAI 官方产品。

支持本机 Codex 与 Antigravity IDE / CLI / Orca 托管会话。额度显示官方百分比；API 等值费用仅用于用量估算，不换算为额度。

## 核心功能

- **额度常驻菜单栏**：查看 Codex 7 天及 Antigravity 可用的 5H / 7d 官方额度、已用或剩余百分比和倒计时；5H、7d 显隐设置作用于所有额度页面。Antigravity 通过本机 `agy usage --json` 请求官方额度，失败时显示 Orca 的本地默认记录及观测时间；未获取到的 5H 额度不显示，启用展示的 7d 额度不可用时会提示。Codex 弹窗额度图可切换今日 / 7 日，并叠加本机周期累计 Token。
- **渠道筛选**：看板和菜单栏分别提供 Codex、Antigravity 两个按钮，默认均选中并汇总全部用量；可单独选择渠道，或取消全部选择。Token、趋势、项目和活动排行随选择变化；Codex 周额度提醒不受渠道筛选影响。
- **刘海摘要**：默认在状态栏展示，可在设置中选择将额度与倒计时移到刘海下方，点击打开用量弹窗；无刘海屏幕自动回退状态栏。
- **Token 全景看板**：汇总今日、近 7 日、近 30 日、累计及可选的当前订阅周期用量，拆分未缓存输入、缓存输入、可见输出与推理 Token，并显示各类占对应周期总量的百分比（保留一位小数）。
- **趋势与用量日历**：通过 7 天、30 天、订阅周期趋势图，以及支持日 / 周切换的月度热力日历定位使用高峰，点击日期或完整周查看明细；周视图按 UTC 周一至周日汇总，跨月与跨年保留相邻月份数据，本周累计截至今日。日期与周明细突出总 Token、四类构成和 API 等值预估费用，可继续展开各模型明细。趋势图同时展示总量与各模型曲线，可通过图例切换显隐，并按鼠标横向位置稳定选择日期。
- **多维使用分析**：按 Skills、Tools、项目和模型查看排行，并按项目统计 AI 工作时长；项目识别排除 Codex 可视化辅助输出目录，避免同一项目被拆分；历史工作目录推测记录按目录归入对应项目，不单独展示推测条目；模型排行还覆盖可选的当前订阅周期。
- **额度变动与 Token 估算**：每日用量明细支持展开本地 7 天额度变动记录，并估算平均每消耗 1% 额度对应的 Token。估算仅匹配同日、同重置周期及同套餐的本机观测区间，样本不足时不显示数值；多设备使用与额度取整会影响结果。
- **额度提醒与自动刷新**：在剩余额度达到 20%、10% 或 5% 时发送 macOS 通知，并增量读取新增记录。

## 亮点功能

- **今日任务与回复下钻**：今日任务按状态与更新时间排序，支持独立任务详情；项目详情覆盖目录、任务、回复、状态、耗时、模型、Token 构成，以及每次回复调用过的完整 Skills / Tools。
- **输出速率**：状态栏弹窗显示最近一次已完成回复的输出速率，任务与回复详情显示当前范围的平均输出速率。按输出 Token（可见输出 + 推理输出）除以回复累计耗时计算，排除输入与缓存输入；耗时包含等待和工具执行，表示整轮回复的平均值。
- **回复调用链**：今日任务详情顶部可直接打开“最新回复调用链”；项目详情顶部的“查看回复明细”可前往回复列表，每条回复右侧都有“查看调用链”按钮。按树形层级和时间线查看工具、推理阶段、回复阶段、子代理与模型用量记录，支持名称筛选、失败筛选和节点详情。模型、推理、回复及 Antigravity 工具节点可切换“输入 / 输出”，展开或复制可关联的本地文本，并明确提示内容范围与缺失情况。可查看首 Token 延迟、推理强度、回复阶段细分、链路缓存命中率，以及能定位节点的慢工具排行；还可查看子代理昵称、角色和自身模型配置，上下文容量、压缩节点与耗时，以及工具执行会话、插件归属和 MCP 只读声明。缺失指标显示“未记录”；旧记录使用明确标记的估算时间，缺少请求起止时间的 Token 记录仅显示为时间点。
- **本地优先且边界清晰**：统计导入只读最小字段；Antigravity 工具的路径字段仅在内存中用于 Skill 与项目识别；节点的输入输出文本仅在打开详情时按需读取，不入库、不写日志、不上传；不主动访问附件、项目文件或认证文件。
- **可靠的增量统计**：基于检查点和事件去重读取活跃及归档记录，支持普通 JSONL 和 Zstandard 压缩历史（`.jsonl.zst`）；文件压缩、移动、重复扫描和应用重启不会重复累计。写入中的新增记录会在后续刷新补齐，单文件失败也会自动重试。分叉会话继承的历史会依据明确的分叉关系与原记录核对，自动移除已确认的重复用量，保留新增消耗。
- **模型费用透明估算**：Token 构成分项均展示数量及百分比（保留一位小数）；按模型展示公开 API 标准价格下的等值费用；未收录独立价格的 Gemini 模型使用 Gemini 4 Hydrogen 参考价，其他模型使用 GPT-5.5 参考价，均标记 `≈`。估算不代表订阅实际账单。
- **额度变化可追溯**：趋势与日历明细展示本机 7 天额度的变动记录，并按同一统计日、重置窗口和套餐内的有效样本估算平均每消耗 1% 额度对应的 Token。
- **子 agent 独立下钻**：项目任务明细在主任务下方缩进展示子 agent，可分别查看回复、模型及 Skills / Tools，项目汇总不会重复计数。
- **原生 macOS 体验**：提供经典、水墨、青瓷、暮霞、未来科技和仙侠六款皮肤；经典、青瓷、暮霞支持浅色、深色和跟随系统，水墨与仙侠固定浅色，未来科技固定深色，支持看板置顶、状态栏内容定制、数据源健康状态、全量重建进度和 GitHub Releases 更新检查。

> 菜单栏、看板、排行、项目详情、设置项、刷新机制、数据口径与隐私边界的逐项说明，见 [完整功能说明](docs/FEATURES.md)。

设置已按外观、看板与摘要、提醒、数据与更新、订阅与关于分为五类。调用链可在独立窗口缩放，窄窗口默认隐藏节点详情；每日用量和模型费用说明支持打开独立阅读窗口。逐页调整及验证记录见[布局优化记录](docs/design/2026-10-23-layout-optimization.md)。

## 软件界面

以下图片于 2026-12-21 从 SwiftUI / AppKit 组件导出，统一使用匿名示例数据。截图覆盖六款皮肤、模型费用、日 / 周日历、额度与 Token 变化和任务详情；双来源界面与设置以当前应用为准。顶部“示例数据”是文档标识，独立悬浮卡展示组件内容，窗口位置和系统标题栏以实际运行为准。生成方法和完整清单见[截图说明](docs/images/README.md)。

### 今日任务与用量趋势

![今日任务看板：7 天额度、订阅周期、四个统计周期及任务状态、项目、耗时和 Token](docs/images/agentvista-today-tasks.png)

顶部展示所选渠道的额度、今日、7 日、30 日、累计及可选的当前订阅周期用量，每个周期的 Token 下方显示对应回复累计耗时。概览默认展开，额度按 Codex 和 Antigravity 分块，空间不足时可点击“更多”在悬浮窗查看全部所选渠道额度；点击“收起概览”可切换为紧凑显示。切换皮肤会保留已经放大的看板尺寸。

下方提供今日任务、用量趋势、Skills / Tools 和项目用量四个分析页。今日任务优先显示进行中的任务，再按最后更新时间排序；点击任务行直接打开详情，默认展示回复明细；“用量与调用”和“关联目录”分开展示统计与目录；点击详情外的主窗口可关闭弹窗，鼠标移出不会关闭。

![用量趋势：月度热力日历、时间范围切换与每日 Token 趋势](docs/images/agentvista-dashboard.png)

「今日任务」顶部显示今天消耗了多少 7 天额度。「用量趋势」随所选范围汇总额度消耗，日历切换到「周」即可查看本周截至今日的消耗。百分比按本机观测到的额度下降累计，跨额度周期可超过 100%。缺少可比观测时显示「—」。

### 六款皮肤

| 经典浅色 | 经典深色 |
| --- | --- |
| ![经典浅色：铝灰与钴蓝](docs/images/themes/agentvista-light.png) | ![经典深色：石墨与钴蓝](docs/images/themes/agentvista-dark.png) |

| 水墨 | 青瓷 |
| --- | --- |
| ![水墨：雾白纸面、朱砂与山水](docs/images/themes/agentvista-ink-light.png) | ![青瓷浅色：瓷白、青绿与涟漪](docs/images/themes/agentvista-celadon-light.png) |

| 暮霞 | 未来科技 |
| --- | --- |
| ![暮霞浅色：暖灰、胭脂与落日](docs/images/themes/agentvista-dusk-light.png) | ![未来科技：电光青与分段额度条](docs/images/themes/agentvista-cyber-dark.png) |

![仙侠：月白青玉、长剑与远山，额度读数与重置时间独立布局](docs/images/themes/agentvista-xianxia-light.png)

在“设置 → 外观”通过三列紧凑预览卡切换皮肤。经典、青瓷、暮霞支持跟随系统、浅色和深色；水墨与仙侠固定浅色，未来科技固定深色。状态栏、刘海、弹窗、设置与详情同步跟随外观。全部九组配色及交互规范见[外观设计说明](docs/design/README.md)。

### 菜单栏与刘海摘要

![状态栏摘要：剩余额度与重置倒计时](docs/images/agentvista-status-bar.png)

![菜单栏弹窗：套餐、今日或 7 日额度与 Token 变化、今日 Token、刷新状态与操作入口](docs/images/agentvista-popover.png)

默认在状态栏展示摘要，也可在“设置 → 看板与摘要 → 状态栏与刘海 → 展示位置”选择“刘海下方”。摘要显示在摄像头遮挡区域下方，菜单栏保留图标入口；无刘海屏幕自动回退状态栏。设置预览与实际摘要共用绘制组件。

弹窗将当前额度、重置时间和本机额度观测集中在同一卡片；曲线可切换今天或最近 168 小时，叠加每个额度周期内累计的本机 Token。剩余额度使用单调平滑曲线避免过冲，悬停可查看观测时间、两个原始值，以及同周期上一节点以来的额度与 Token 变化。打开弹窗即可看到「今日额度消耗」。展开「趋势与构成」后，切换到「7 日」可查看最近 168 小时的额度消耗和趋势曲线。

两处的额度重置倒计时均在剩余时间小于 1 小时时按分钟显示（如 `30m`），小于 1 天时按小时显示，其余按天显示；数值向上取整。

![刘海下方摘要组件：额度和倒计时跟随当前皮肤](docs/images/agentvista-notch-summary.png)

### 模型与调用分析

![Skills / Tools 排行：按命名空间汇总 Skill，按名称统计工具](docs/images/agentvista-activity-usage.png)

每个周期用量卡均提供模型数量入口：悬浮预览前 5 名，点击可固定并展开全部。表头费用始终包含该周期的全部模型，未收录独立价格的模型以 `≈` 标记参考估算。

![固定展开的模型排行：Token、占比与 API 等值费用](docs/images/agentvista-model-hover-details.png)

### 项目、任务与回复详情

![项目用量排行：目录数、任务数、回复数、AI 耗时与 Token](docs/images/agentvista-project-usage.png)

![项目概览：关联目录、Token 构成与近 7 日趋势](docs/images/agentvista-project-overview.png)

项目名与关联目录随 Codex 项目配置刷新；明确的项目身份会保留改名或目录变更前的历史归属。目录只展示安全名称，Token 统计位于项目、任务和回复层级。

![今日任务详情：任务摘要、四类 Token、项目相关目录与回复](docs/images/agentvista-today-task-detail.png)

![回复明细：状态、耗时、模型调用次数及 Skills / Tools](docs/images/agentvista-reply-details.png)

任务和回复行均可悬浮查看完整模型、Skills / Tools、Token 和 API 等值费用。项目详情的任务明细在各主任务下方缩进展示所属子 agent，支持搜索、排序、悬浮查看调用与 Token 明细，并可点击查看其独立回复。子 agent 用量仍并入对应主任务与创建它的主回复，独立列表不会重复计入项目总量；子 agent 完成不会提前结束仍在运行的主任务。兼容新版 Codex 为历史权限检查补填名称的情况，内部检查不进入任务和回复明细，Token 总量仍完整保留。更多明细见[完整功能说明](docs/FEATURES.md)。

### 设置

![外观、看板与状态栏设置：六款皮肤预览、色系、关闭行为和刘海选项](docs/images/agentvista-settings-appearance.png)

套餐列表展示个人档位、团队席位和组织套餐的当前名称，以及公开美元月费。Pro 100、Pro 200 和 Pro 500 分别为每月 $100、$200 和 $500；Pro 200 的 GPT-6.2 Sol 支持 Ultrafast，Pro 500 的 GPT-6.2 Sol 和 Astra 均支持 Ultrafast。Business Premium 的价格见工作区结算页。[OpenAI 官方套餐与价格](https://learn.chatgpt.com/docs/pricing#pricing-options) · [GPT-6.2 套餐权益](https://learn.chatgpt.com/docs/whats-new/gpt-62-astra-sol)

模型费用说明涵盖 GPT-6.3 Astra、GPT-6.2 Astra / Sol、GPT-6.1 Sol / Terra、GPT-6 Astra / Sol / Luna、GPT-5.6 Sol / Terra / Luna、GPT-5.5、GPT-5.4 / Mini、GPT-5.3 Codex Spark 和 Gemini 4 / 3 / 2.5 系列。Spark 使用 GPT-5.5 参考价，Gemini 2.5 使用 Vertex AI 公开价格作为参考。

2026-12-15 收录 [GPT-6.3 Astra](https://developers.openai.com/api/docs/models/gpt-6.3-astra) 的标准价：每百万 Token 的未缓存输入、缓存输入和输出分别为 $8、$0.40、$40，推理 Token 按输出价估算。历史用量按当前单价重新估算，不修改 Token 数据。

GPT-6 Astra 于 2026-09-07 按[官方定价](https://developers.openai.com/api/docs/models/gpt-6-astra)收录：每百万 Token 输入 $10、缓存输入 $1、输出及推理 $50。模型排行、任务、回复和订阅周期均使用该单价重新估算历史用量。

GPT-6 Sol 和 Luna 于 2026-09-23 按[官方模型定价](https://developers.openai.com/api/docs/models/compare)补充：Sol 每百万 Token 的输入 / 缓存输入 / 输出为 $2 / $0.20 / $10，Luna 为 $0.10 / $0.01 / $0.50。推理 Token 按输出价估算；长上下文与缓存写入等附加计费无法从本机聚合记录准确还原，因此不计入估算。

GPT-6.1 Sol 于 2026-10-08 按[官方模型定价](https://developers.openai.com/api/docs/models/gpt-6.1-sol)补充：每百万 Token 的输入 / 缓存输入 / 输出为 $2 / $0.10 / $10，缓存输入使用独立于 GPT-6 Sol 的单价。

2026-11-09 复核公开单价并收录 GPT-6.1 Terra。每百万 Token 的输入、缓存输入、输出及推理分别按 $1.00、$0.05、$5.00 估算。[GPT-6.1 Terra 官方定价](https://developers.openai.com/api/docs/models/gpt-6.1-terra)

2026-11-18 复核公开单价并收录 GPT-6.2 Astra 和 Sol。每百万 Token 的输入 / 缓存输入 / 输出标准价分别为 $8 / $0.40 / $40 和 $2 / $0.10 / $10。[GPT-6.2 Astra 官方定价](https://developers.openai.com/api/docs/models/gpt-6.2-astra) · [GPT-6.2 Sol 官方定价](https://developers.openai.com/api/docs/models/gpt-6.2-sol)

GPT-5.6 Sol（含别名 `gpt-5.6`）的优惠已结束，现按每百万 Token $5 / $0.50 / $30 的输入 / 缓存输入 / 输出标准价估算，历史用量也使用同一标准价。[GPT-5.6 Sol 官方定价](https://developers.openai.com/api/docs/models/gpt-5.6-sol)

设置还提供额度提醒、来源健康状态、自动刷新、清空并重抓、软件更新、第一次订阅时间、套餐与模型费用说明。五类设置及截图见[功能说明](docs/FEATURES.md#提醒与个性化设置)。

Antigravity 套餐默认根据 AGY CLI 的 Gemini 额度窗口和可用模型做粗略推测，并在额度卡片标注来源；模型列表通过 `agy --output-format json models` 获取。CLI 不提供当前套餐字段，Pro 与 Ultra 无法可靠区分，推测不代表实际订阅或价格。「订阅与关于」中可手动选择具体套餐，手动选择始终优先；选项标注美国参考价格，实际费用以账户所在地及官方结算为准。套餐展示不参与额度或用量计算。

## 系统要求

- macOS 14 或更高版本。
- 已在这台 Mac 上使用过 Codex CLI / macOS 应用或 Antigravity IDE / CLI / Orca 托管会话中的任一种。

AgentVista 依赖这些应用保存在本机的使用记录；本机没有可识别的记录时，暂时不会有可统计的数据。

## 安装

1. 前往 [AgentVista Releases](https://github.com/ychp-ai/AgentVista/releases)。
2. 下载 `AgentVista-macOS-unsigned.dmg`。如果最新版本只有 `CodexVista-macOS-unsigned.dmg`，该版本仍使用旧名，可按下文的开发步骤从源码运行 AgentVista。
3. 打开 DMG，将 AgentVista 拖入“应用程序”文件夹。

发布包是同时支持 Apple 芯片（arm64）和 Intel 芯片（x86_64）的 Universal Binary。

### 从 CodexVista 或 SpendScope 升级

应用已更名为 AgentVista，安装包名和 Bundle ID 同步变更。旧版内置下载器仍使用旧附件名，因此请从上述 Releases 页面手动下载一次新安装包。

请先退出旧版应用，再启动 AgentVista。确认统计和设置正常后，可移除旧版应用，保留旧数据目录。使用额度提醒时，需要为 AgentVista 重新授权通知。

### 首次打开

当前安装包尚未使用 Apple Developer ID 签名和公证。首次打开时，如果 macOS 提示无法验证开发者，请先确认 DMG 来自本项目的 GitHub Releases 并通过随包 SHA-256 校验，然后在“系统设置 → 隐私与安全性”中选择“仍要打开”。无需修改全局安全设置。[Apple 官方说明](https://support.apple.com/zh-cn/102445)

发布构建使用完整 App 的临时签名（ad-hoc），并在打包前验证两种芯片架构的签名与应用标识，避免旧安装包签名不完整造成同一目录权限连续弹窗。临时签名不具备跨版本稳定身份，升级后系统仍可能要求重新授权；它也不替代 Developer ID 签名与公证。

若系统提示应用已损坏或不安全，请勿强行打开。重新下载并校验；若仍有警告，请停止安装。

## 开始使用

1. 启动 AgentVista，默认在状态栏显示额度摘要；可在“设置 → 看板与摘要 → 状态栏与刘海 → 展示位置”选择“刘海下方”。
2. 点击刘海摘要或菜单栏图标，查看今日 Token、额度状态与 Token 构成；在今日 / 7 日额度图中查看剩余额度与本机周期累计 Token，悬停查看观测时间及节点增量。
3. 点击“打开看板”，查看趋势、日历和多维排行；从项目排行继续进入任务与回复详情。
4. 打开“设置”，按需调整色系、状态栏、额度提醒、自动刷新、更新检查和看板置顶。

应用会先展示上一次成功保存的统计，再增量补充启用的本机 Antigravity 用量、Codex 用量和 7 天额度。API 等值费用仅用于用量统计，不换算成额度。

## 数据与隐私

AgentVista 的后台统计导入只读取统计所需的最小字段，包括 Token 计数、额度窗口、模型、套餐、会话状态、工作目录、项目根目录组合、Codex 项目名称，以及 Skills / Tools 调用标识。Antigravity 文件/目录类工具只读取路径字段，在内存中识别 Skill 和项目，不保存完整工具路径或其他参数。

调用链中选择模型、推理、回复或 Antigravity 工具节点，再打开“输入 / 输出”，会按需读取该回复在本地记录中的文本：用户消息、模型回复、推理正文或摘要，以及工具调用参数与返回。文本只在当前详情内存中保留，不写入统计数据库或日志，不上传；点击复制时才写入系统剪贴板。内容中可能包含记录已保存的代码片段或路径。

输入展示的是本轮上下文片段，不能还原完整请求。Antigravity 模型文本按步骤匹配；单工具调用后的相邻输出仅作估算关联，多工具调用不推断输出。Codex 模型输出按相邻用量记录的顺序关联，并明确提示无法确认精确归属。缺失、加密或截断内容均有提示。

应用不主动读取记录引用的附件、项目文件或 `auth.json` 等认证文件，也不会执行文本或加载其中的链接。

项目路径和 Codex 记录自带的 Git 元数据仅用于本地身份识别；应用不会为识别仓库而主动访问记录中的项目目录。数据库中只保留派生 ID、哈希指纹、安全名称和目录数量，不保存或上传原始 remote 和完整路径。

整理后的统计与导入进度只保存在：

```text
~/Library/Application Support/AgentVista/AgentVista.sqlite
```

首次启动时，AgentVista 优先从 CodexVista 迁移本地统计和偏好设置。找不到对应数据时，会尝试从 SpendScope 迁移。应用会保留旧数据库和已有的 AgentVista 数据。macOS 会按新应用标识管理通知权限。

AgentVista 不会修改或删除 Codex、Antigravity 或 Orca 的原始记录。Codex 7 天额度来自本机 Codex 记录；Antigravity 额度通过本机 CLI 向官方服务请求，不直接读取认证文件。启用更新检查时会访问本项目的 GitHub Releases，并且不会上传 AgentVista 的统计数据库。详细说明见 [完整功能说明：数据与隐私](docs/FEATURES.md#数据与隐私边界)。

## 当前限制

- API 等值费用不是订阅账单；本地估算阈值不能控制账户消费，暂不支持账单对账、账户预算管理或 API Key 实际消费分析。
- 只统计当前 Mac 上仍可读取的本地记录，不会同步其他设备的数据。
- 本地记录格式发生不兼容变化时，部分统计可能暂时停止更新；应用会保留已有数据并显示来源异常。
- 启动后的首次分叉去重仍需读取相关 Codex 历史记录；历史较多时后续刷新可能排队，已保存和已导入的 Antigravity 统计可先显示。
- 当前发布包未签名、未公证，首次打开需要手动确认。

## 本地开发

开发环境需要 macOS 14 或更高版本，以及 Xcode 26.6 或兼容的 Swift 6 Xcode。

构建、启动并验证本次产物：

```bash
./script/build_and_run.sh --verify
```

运行完整测试：

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  xcodebuild -project AgentVista.xcodeproj \
  -scheme AgentVista \
  -configuration Debug \
  -destination "platform=macOS,arch=arm64" \
  -derivedDataPath /private/tmp/AgentVista-Tests \
  test
```

更新文档截图（需要 Python 3、完整 Xcode 和已登录的 macOS 图形会话）：

```bash
python3 script/export_screenshots.py
```

脚本使用独立应用和匿名数据生成图片及来源清单，不读取本机 Codex 记录。详细流程见[截图维护说明](docs/images/README.md)。发布流程及约束见[技术档案](docs/TECHNICAL_ARCHIVE.md#18-构建与发布)。

## 项目文档

- [完整功能说明](docs/FEATURES.md)：所有用户可见功能、设置、数据口径、刷新机制和限制。
- [技术档案](docs/TECHNICAL_ARCHIVE.md)：架构、事件白名单、Token 口径、存储迁移和兼容策略。
- [项目文件结构](docs/PROJECT_STRUCTURE.md)：目录职责、核心入口和可清理的生成物。
- [外观设计说明](docs/design/README.md)：六款皮肤、九组配色和共享交互规范。
- [截图维护说明](docs/images/README.md)：导出方法、匿名数据和图片覆盖清单。

## 反馈问题

如遇到数据异常、无法启动或有功能建议，请在 [GitHub Issues](https://github.com/ychp-ai/AgentVista/issues) 中反馈。为了保护隐私，请不要上传包含提示词、回复内容、认证信息或项目代码的原始 Codex 记录。
