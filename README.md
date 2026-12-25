<p align="center">
  <img src="Sources/AgentVista/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon-128@2x.png" width="128" alt="AgentVista 图标">
</p>

<h1 align="center">AgentVista</h1>

<p align="center">在 macOS 菜单栏查看 Codex 与 Antigravity 的额度，按项目、任务和回复分析 Token 用量。</p>

<p align="center">
  <a href="https://github.com/ychp-ai/AgentVista/releases">下载应用</a> ·
  <a href="#安装与快速开始">安装与升级</a> ·
  <a href="docs/FEATURES.md">完整功能说明</a> ·
  <a href="#本地开发">本地开发</a>
</p>

AgentVista 是一款第三方原生 macOS 应用。它读取这台 Mac 上的会话记录，帮助你了解哪些项目用量最高、一次回复花了多久、调用了哪些工具。两个渠道可以单独使用。统计保存在本机，无需注册 AgentVista 账户。

| 渠道 | 本机用量来源 | 额度来源与范围 |
| --- | --- | --- |
| Codex | Codex CLI 和 macOS 桌面应用的活跃、归档及压缩会话 | 从本机记录读取默认额度池的 7 天额度，不单独请求账户信息 |
| Antigravity（AGY） | Antigravity IDE、CLI 和 Orca 托管的 Antigravity 会话 | 通过本机 `agy` 查询各额度池可用的 5 小时和 7 天额度。查询失败时尝试显示 Orca 保存的默认账户记录 |

**用量可以相加，额度按渠道和额度池分别显示。** Codex 的额度变化曲线、每消耗 1% 对应的 Token 估算和低额度提醒只使用 Codex 数据。Antigravity 的本地用量统计不依赖 `agy` 查询成功。

![AgentVista 今日任务看板，展示 Codex 周额度、Antigravity 两个额度窗口、Token 构成和任务进度](docs/images/agentvista-today-tasks.png)

## 安装与快速开始

需要 macOS 14 或更高版本，支持 Apple 芯片和 Intel 芯片。只要本机有任一渠道可识别的会话记录，就可以查看用量。使用旧版的用户请先阅读[升级说明](#从-codexvista-或-spendscope-升级)。

1. 从 [GitHub Releases](https://github.com/ychp-ai/AgentVista/releases) 下载同一版本的 `AgentVista-macOS-unsigned.dmg` 和 `AgentVista-macOS-unsigned.dmg.sha256`。如果只有旧名称的安装包，可按[本地开发](#本地开发)从源码运行。
2. 在两个文件所在目录运行以下命令，确认输出为 `AgentVista-macOS-unsigned.dmg: OK`。

   ```bash
   shasum -a 256 -c AgentVista-macOS-unsigned.dmg.sha256
   ```

3. 打开 DMG，把 AgentVista 拖入「应用程序」并启动。当前发布包中的应用使用临时签名，尚未使用 Apple Developer ID 签名或通过公证。
4. 点击菜单栏图标，查看今日 Token 和可用额度。点击「打开看板」查看任务与趋势。第一次导入历史记录可能需要一些时间。

如果 macOS 提示无法验证开发者，请先核对下载来源和校验结果，再按 [Apple 的说明](https://support.apple.com/zh-cn/102445)前往「系统设置 → 隐私与安全性」选择「仍要打开」。如果系统提示应用已损坏或不安全，请停止安装。

当前代码会在首次运行时把本地统计库升级到 v21，保留已导入的数据。只支持 v20 或更早数据库结构的旧版无法直接打开升级后的统计库。

### 从 CodexVista 或 SpendScope 升级

旧版下载器使用旧安装包名，请从 Releases 手动下载一次 AgentVista，先退出旧版再启动新版。首次启动时，统计库和偏好设置分别优先从 CodexVista 迁移，缺少对应来源时再查找 SpendScope。应用保留旧数据库，不覆盖已有的 AgentVista 数据和设置。使用额度提醒时，请为 AgentVista 重新授权通知。

### 选择渠道与管理采集

菜单栏弹窗和看板共用 Codex、Antigravity 两个筛选按钮。默认全选，取消一个即可单独查看另一个。全部取消会提示选择渠道，重启后恢复全选。切换渠道会检查日期和订阅周期，并复用已核对过版本的本地用量。即使关闭自动刷新，已到重置时间的额度也会隐藏。切换渠道会保留刷新失败提示。

**筛选只改变显示范围。** 如果想停止导入 Antigravity 新会话和通过 `agy` 查询额度与模型，请到「设置 → 数据与更新」关闭默认开启的「Antigravity 采集」。已导入的历史统计会保留。

在「设置 → 看板与摘要 → 状态栏与刘海」可以分别开关 `5H` 和 `7d`，同时控制摘要、弹窗和看板的额度显示。也可以切换已用或剩余比例、重置倒计时，或将摘要移到刘海下方。无刘海屏幕自动使用状态栏。

在「设置 → 提醒」可选择 Codex 周额度剩余 20%、10% 或 5% 时通知。提醒默认关闭，开启后不受渠道筛选影响。

## 核心功能

| 想了解什么 | 从哪里看 |
| --- | --- |
| 今天有哪些任务还在运行？ | [今日任务](docs/FEATURES.md#今日任务)优先显示进行中的任务。点击任务可查看每次回复的耗时、输出速率、模型与调用明细 |
| 哪天用量最高？ | 在[用量趋势](docs/FEATURES.md#用量趋势与日历)切换 7 天、30 天或订阅周期。点击日历中的日期或整周，查看各模型用量及 API 等值费用 |
| 哪些工具用得最多？ | 在 [Skills / Tools](docs/FEATURES.md#skills--tools-排行) 查看调用次数，展开命名空间查看细分 Skill |
| 哪个项目消耗了最多 Token？ | 在[项目用量](docs/FEATURES.md#项目用量排行)查看排行，搜索并打开项目可查看关联目录、任务、子代理和回复 |
| 每个模型占多少？ | 在概览中选择周期，悬停在模型数量上预览前五名，点击可固定[完整排行](docs/FEATURES.md#模型用量与费用) |

![用量趋势与月度热力日历，可按模型筛选曲线](docs/images/agentvista-dashboard.png)

### 查看一次回复的调用链

在「今日任务」中点击任务，再点「最新回复调用链」。要检查历史回复，可从「项目用量」进入项目详情，打开「回复明细」，点击对应行的「查看调用链」。

![回复调用链中的树形节点、时间线与详情](docs/images/layout/reply-trace-1040.png)

Codex 记录可提供首 Token 延迟、推理阶段、慢工具、缓存命中率、子代理和上下文压缩信息。Antigravity 按步骤展示模型、工具和可关联的子代理。缺少起止时间的节点只显示时间点。展开「输入 / 输出」时才读取本地文本片段。[查看调用链的字段与限制](docs/FEATURES.md#回复调用链)

### 如何读懂数字

| 指标 | 读法 |
| --- | --- |
| Token | 未缓存输入、缓存输入、可见输出和推理输出相加。子代理用量归入主任务，单独查看时不重复累加 |
| 统计时间 | 概览的今日、7 日、30 日按本地自然日计算。日趋势和日历按 UTC 划分，周视图为周一至周日。设置「第一次订阅时间」后可按月查看订阅周期 |
| Codex 额度消耗 | 在弹窗「展开趋势与构成」切换今日或最近 168 小时。应用将同一套餐和重置窗口内观测到的额度降幅相加。跨周期累计可超过 100%，没有可比观测时显示「—」 |
| 输出速率 | 可见输出与推理输出之和除以回复耗时，包含等待和工具执行。弹窗取最近一次有完整数据的已完成回复 |
| API 等值费用 | 按内置模型单价估算，历史用量也按查询时的价格计算。缺少独立单价的 Gemini 模型参考 Gemini 4 Hydrogen，其他模型参考 GPT-5.5，以 `≈` 标记。该金额仅供比较用量规模，实际账单以服务商为准 |

在「设置 → 订阅与关于」可查看 Codex 套餐、Antigravity 套餐和模型费用说明。Antigravity 默认根据 AGY CLI 返回的 Gemini 额度窗口和可用模型推测套餐，无法可靠区分 Pro 与 Ultra。截图中的 Google AI Pro 为手动选择。手动选择优先，仅影响展示。[了解套餐与估算规则](docs/FEATURES.md#套餐与计费说明)

### 软件界面

| 菜单栏弹窗 | 模型排行 |
| --- | --- |
| ![按渠道展示额度、今日用量与最近输出速率](docs/images/agentvista-popover.png) | ![固定展开的模型排行及 API 等值费用](docs/images/agentvista-model-hover-details.png) |

在「设置 → 外观」选择经典、水墨、青瓷、暮霞、未来科技或仙侠。查看[六款皮肤的九组配色](docs/design/README.md#全部九组配色)、[状态栏与刘海摘要](docs/images/themes/agentvista-summary-themes.png)和[全部界面截图](docs/images/README.md#覆盖清单)。截图均使用匿名数据。菜单栏和看板示例展示两个渠道的额度，皮肤对照图只选中 Codex。

## 数据与隐私

- **后台统计**只读本机记录中的计数、时间、模型、额度、状态和调用标识等必要字段。项目路径、Git 信息和部分 Antigravity 工具路径只在本机用于识别项目或 Skill，统计库不保存完整项目路径或原始 Git remote。
- **节点详情**可能包含消息、推理、代码片段、工具参数和返回值。文本只在当前详情内存中保留，不入库、不写日志、不上传。点击复制才会写入系统剪贴板。应用不主动打开记录引用的附件或项目文件。
- **网络访问**包括启用 Antigravity 采集时由本机 `agy` 请求额度和查询可用模型，以及通过 GitHub Releases 检查或下载更新。AgentVista 不直接读取认证文件，不上传统计数据或会话内容。自动检查更新默认开启，自动下载默认关闭，均可在「数据与更新」调整。
- **本地存储**位于 `~/Library/Application Support/AgentVista/AgentVista.sqlite`。AgentVista 不会修改或删除 Codex、Antigravity 或 Orca 的原始记录，也不跨设备同步。

## 常见问题

**为什么有 Token 却没有额度？** 用量和额度需要不同记录。Codex 需要有效的周额度观测。Antigravity 的 `5H` 只在有数据时出现，`7d` 缺失时会提示。Orca 的记录可能来自另一账户，应用会标注来源和时间，不与 CLI 结果合并。过期额度不会自动填为 100%。

**为什么看板没有新数据？** 先确认选中了对应渠道，再到「设置 → 数据与更新」查看来源状态并点「立即刷新」。默认每 60 秒增量刷新，历史较多时首次扫描可能需要更久。如果 Codex 正在改写日志，应用会在替换内容通过校验后更新统计。分叉记录核对中断时，应用会在下次启动时尝试恢复。若要重新计算历史，可使用「清空并重抓」。重建只能恢复本机仍可读取的记录，已删除的会话可能无法恢复。

## 本地开发

使用支持 Swift 6 的 Xcode 打开 `AgentVista.xcodeproj`，选择共享 Scheme `AgentVista`。也可以在仓库根目录运行以下脚本。它会停止已有的 AgentVista 实例，构建当前工作区并验证新启动的应用。

```bash
./script/build_and_run.sh --verify
```

以下命令使用本机架构运行完整 XCTest。

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  xcodebuild -project AgentVista.xcodeproj \
  -scheme AgentVista \
  -configuration Debug \
  -destination "platform=macOS" \
  -derivedDataPath /private/tmp/AgentVista-Tests \
  test
```

如需更新文档截图，请在已登录的 macOS 图形会话中使用 Python 3 和完整 Xcode 运行导出脚本。

```bash
python3 script/export_screenshots.py
```

脚本使用独立应用和匿名数据生成图片及来源清单，不读取本机真实会话或用量。详细流程见[截图维护说明](docs/images/README.md)。发布流程及约束见[技术档案](docs/TECHNICAL_ARCHIVE.md#18-构建与发布)。

## 项目文档

- [完整功能说明](docs/FEATURES.md)：所有用户可见功能、设置、数据口径、刷新机制和限制。
- [技术档案](docs/TECHNICAL_ARCHIVE.md)涵盖统计口径、隐私边界和存储迁移。了解代码可从[总体架构](docs/TECHNICAL_ARCHIVE.md#3-总体架构)和[首次切换渠道时序图](docs/TECHNICAL_ARCHIVE.md#重启后首次切换渠道)开始。
- [项目文件结构](docs/PROJECT_STRUCTURE.md)：目录职责、核心入口和可清理的生成物。
- [外观设计说明](docs/design/README.md)：六款皮肤、九组配色和共享交互规范。
- [截图维护说明](docs/images/README.md)：导出方法、匿名数据和图片覆盖清单。

## 反馈问题

遇到问题或有功能建议，欢迎提交 [GitHub Issue](https://github.com/ychp-ai/AgentVista/issues)。请附上应用版本、macOS 版本、所选渠道和复现步骤。截图请先脱敏，避免上传原始会话、数据库、认证信息或项目代码。
