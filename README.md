<p align="center">
  <img src="Sources/AgentVista/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon-128@2x.png" width="128" alt="AgentVista 图标">
</p>

<h1 align="center">AgentVista</h1>

<p align="center">在 macOS 菜单栏查看 Codex、Antigravity、GLM 额度和 DeepSeek 余额，按项目、任务和回复分析 Token 用量。</p>

<p align="center">
  <a href="https://github.com/ychp-ai/AgentVista/releases">下载应用</a> ·
  <a href="#安装与快速开始">安装与升级</a> ·
  <a href="#选择渠道与管理采集">配置渠道与额度</a> ·
  <a href="docs/FEATURES.md">完整功能说明</a> ·
  <a href="#本地开发">本地开发</a>
</p>

AgentVista 是一款第三方原生 macOS 应用。它读取这台 Mac 上的会话记录，帮助你了解哪些项目用量最高、一次回复花了多久、调用了哪些工具。四个渠道可以单独使用。统计保存在本机，无需注册 AgentVista 账户。

| 渠道 | 本机用量来源 | 额度来源与范围 |
| --- | --- | --- |
| Codex | Codex CLI 和 macOS 桌面应用的活跃、归档及压缩会话 | 从本机记录读取默认额度池的 7 天额度，不单独请求账户信息 |
| Antigravity（AGY） | Antigravity IDE、CLI 和 Orca 托管的 Antigravity 会话 | 通过本机 `agy` 查询各额度池可用的 5 小时和 7 天额度。查询失败时尝试显示 Orca 保存的默认账户记录 |
| GLM | ZCode、DeepSeek CLI 和 PI 中的 GLM 模型用量 | 通过智谱接口查询套餐等级、5 小时模型额度和 MCP 月度调用额度 |
| DeepSeek | DeepSeek CLI 和 PI 中的 DeepSeek 模型用量 | 通过 DeepSeek 余额接口按币种显示可用余额，包括可用赠金 |

**用量可以相加，额度按渠道和额度池分别显示。** Codex 的额度变化曲线和每消耗 1% 对应的 Token 估算只使用 Codex 数据。Antigravity 的本地用量统计不依赖 `agy` 查询成功。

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

旧版下载器使用旧安装包名，请从 Releases 手动下载一次 AgentVista，先退出旧版再启动新版。首次启动时，统计库和偏好设置分别优先从 CodexVista 迁移，缺少对应来源时再查找 SpendScope。应用保留旧数据库，不覆盖已有的 AgentVista 数据和设置。

### 选择渠道与管理采集

**先选要看的用量，再决定要查哪些账户。** 看板、菜单栏弹窗和「看板与摘要」共用四个渠道的筛选结果，首次默认全选，重启后保留选择。PI 是本机数据来源。比如在 PI 中先用 GLM、再用 DeepSeek，两次调用分别计入对应渠道。

| 想做什么 | 操作 | 效果 |
| --- | --- | --- |
| 只看某个渠道 | 在看板或弹窗顶部切换渠道 | 用量、任务与排行跟随选择。即使取消全部渠道，看板和弹窗仍显示已配置的额度与余额 |
| 自动采集本机用量 | 「设置 → 数据与更新 → 数据与刷新」中勾选渠道 | 默认每 60 秒读取本机记录，无需 API Key。Codex 周额度随用量一起读取 |
| 查询账户额度或余额 | 在「设置 → 订阅与额度」打开对应服务的「联网查询」 | Antigravity 通过 `agy` 查询。GLM、DeepSeek 需要各自的密钥。这里的自动刷新与用量采集独立 |
| 选择额度显示位置 | 在「订阅与额度」逐行点击「看板」或「状态栏」 | 菜单栏弹窗跟随「看板」。刘海摘要和设置预览跟随「状态栏」。带对勾表示启用，灰色按钮可再次点击 |

**首次连接 GLM 或 DeepSeek** 时，点击服务右侧的「管理密钥…」，输入该服务的 API Key。GLM 还需选择密钥所属的国内或全球区域。点击「测试连接」，确认结果后保存，再启用「联网查询」。两项联网查询首次安装时默认关闭。只想统计 Token 可以跳过这一步。

在「看板与摘要」中选择状态栏或刘海下方的展示位置。点击「额度显示设置…」可调整百分比口径和重置倒计时。DeepSeek 始终显示金额。看板额度列表可直接滚动，底部箭头消失表示已到底。剩余 0%、余额已用完和暂无数据的项目排在最后。

[查看本机采集与刷新设置](docs/images/agentvista-settings-data.png) · [查看套餐、联网查询和显示开关](docs/images/agentvista-settings-plans.png) · [了解刷新与重建的区别](docs/FEATURES.md#手动操作)

## 核心功能

| 想了解什么 | 从哪里看 |
| --- | --- |
| 哪个模型产生了这笔用量？ | 打开任务，选择一条回复并查看[调用链](docs/FEATURES.md#回复调用链)。GLM 和 DeepSeek 可在同一轮回复下逐条查看请求、用量和工具调用 |
| 今天有哪些任务还在运行？ | [今日任务](docs/FEATURES.md#今日任务)优先显示进行中的任务。点击任务可查看每次回复的耗时、输出速率、模型与调用明细 |
| 哪天用量最高？ | 在[用量趋势](docs/FEATURES.md#用量趋势与日历)切换 7 天、30 天或订阅周期。点击日历中的日期或整周，查看各模型用量及 API 等值费用 |
| 哪些工具用得最多？ | 在 [Skills / Tools](docs/FEATURES.md#skills--tools-排行) 查看调用次数，展开命名空间查看细分 Skill |
| 哪个项目消耗了最多 Token？ | 在[项目用量](docs/FEATURES.md#项目用量排行)查看排行，搜索并打开项目可查看关联目录、任务、子代理和回复 |
| 每个模型占多少？ | 在概览中选择周期，悬停在模型数量上预览前五名，点击可固定[完整排行](docs/FEATURES.md#模型用量与费用) |

![用量趋势与月度热力日历，可按模型筛选曲线](docs/images/agentvista-dashboard.png)

### 查看一次回复的调用链

在「今日任务」中点击任务，再点「最新回复调用链」。要检查历史回复，可从「项目用量」进入项目详情，打开「回复明细」，点击对应行的「查看调用链」。

![回复调用链中的树形节点、时间线与详情](docs/images/layout/reply-trace-1040.png)

Codex 记录可提供首 Token 延迟、推理阶段、慢工具、缓存命中率、子代理和上下文压缩信息。Antigravity 按步骤展示模型、工具和可关联的子代理。GLM 和 DeepSeek 按实际模型展示本轮的各次请求、Token 构成、推理、回复和工具调用。缺少起止时间的节点只显示时间点。展开「输入 / 输出」时才读取本地文本片段。[查看调用链的字段与限制](docs/FEATURES.md#回复调用链)

### 如何读懂数字

| 指标 | 读法 |
| --- | --- |
| Token | 未缓存输入、缓存输入、可见输出和推理输出相加。子代理用量归入主任务，单独查看时不重复累加 |
| 统计时间 | 概览的今日、7 日、30 日按本地自然日计算。日趋势和日历按 UTC 划分，周视图为周一至周日。设置「第一次订阅时间」后可按月查看订阅周期 |
| Codex 额度消耗 | 在弹窗「展开趋势与构成」切换今日或最近 168 小时。应用将同一套餐和重置窗口内观测到的额度降幅相加。跨周期累计可超过 100%，没有可比观测时显示「—」 |
| 输出速率 | 可见输出与推理输出之和除以回复耗时，包含等待和工具执行。弹窗取最近一次有完整数据的已完成回复 |
| API 等值费用 | 按内置模型单价估算，历史用量也按查询时的价格计算。GLM 使用美元价表，DeepSeek 使用高峰时段美元参考价。未收录的 Gemini 型号参考 Gemini 4 Hydrogen，其他未收录型号参考 GPT-5.5。参考价以 `≈` 标记。该金额仅供比较用量规模，实际账单以服务商为准 |

在「设置 → 订阅与额度」点击 Codex 的「查看全部套餐」，可[对比套餐价格和权益](docs/images/agentvista-codex-plans.png)，也可查看 [OpenAI 的套餐说明](https://learn.chatgpt.com/docs/pricing#pricing-options)。当前套餐从本机用量和周额度记录识别，缺少明确记录时显示「未检测到套餐」。

在「设置 → 订阅与额度」点击服务名右侧的「API 计费」，可查看该服务的计费方式、模型单价和官方价格链接。GLM 可切换国内与全球价表，DeepSeek 分别列出人民币和美元的高峰、空闲价格。Antigravity 默认根据 AGY CLI 返回的 Gemini 额度窗口和可用模型推测套餐，无法可靠区分 Pro 与 Ultra。截图中的 Google AI Pro 为手动选择。手动选择优先，仅影响展示。[了解套餐与估算规则](docs/FEATURES.md#套餐与计费说明)

### 软件界面

| 菜单栏弹窗 | 模型排行 |
| --- | --- |
| ![按渠道展示额度、今日用量与最近输出速率](docs/images/agentvista-popover.png) | ![固定展开的模型排行及 API 等值费用](docs/images/agentvista-model-hover-details.png) |

在「设置 → 外观」选择经典、水墨、青瓷、暮霞、未来科技或仙侠。查看[六款皮肤的九组配色](docs/design/README.md#全部九组配色)、[状态栏与刘海摘要](docs/images/themes/agentvista-summary-themes.png)和[全部界面截图](docs/images/README.md#覆盖清单)。截图均使用匿名数据。菜单栏示例展示四个渠道，看板示例展示 Codex 和 Antigravity，皮肤对照图只选中 Codex。

## 数据与隐私

- **后台统计**只读本机记录中的计数、时间、模型、额度、状态和调用标识等必要字段。项目路径、Git 信息和部分 Antigravity 工具路径只在本机用于识别项目或 Skill，统计库不保存完整项目路径或原始 Git remote。
- **节点详情**可能包含消息、推理、代码片段、工具参数和返回值。文本只在当前详情内存中保留，不入库、不写日志、不上传。点击复制才会写入系统剪贴板。应用不主动打开记录引用的附件或项目文件。
- **网络访问**包括由本机 `agy` 查询额度和可用模型、通过 GitHub Releases 检查或下载更新，以及在你启用查询或测试连接时访问智谱或 [DeepSeek 官方余额接口](https://api-docs.deepseek.com/zh-cn/api/get-user-balance/)。GLM 和 DeepSeek 的密钥仅通过各自服务的授权请求头发送，请求不跟随重定向。应用不读取其他工具的认证文件，不上传统计数据或会话内容。自动检查更新默认开启，自动下载默认关闭，均可在「数据与更新」调整。
- **本地存储**位于 `~/Library/Application Support/AgentVista/AgentVista.sqlite`。AgentVista 只读各客户端的原始会话和索引，不跨设备同步。GLM 和 DeepSeek 的密钥各自存放在同目录下的独立文件中，仅当前用户可读写。

## 常见问题

**有 Token 却没有额度，应该查哪里？** 先在「订阅与额度」确认该周期的显示按钮已开启，再按服务检查来源。

- Codex 需要本机记录包含有效的周额度。没有可靠的套餐标识时显示「未检测到套餐」。
- Antigravity 的 CLI 显示「已安装」只表示找到了 `agy`。请在「订阅与额度」检查联网查询状态。Orca 默认记录可能来自另一个账户，界面会标明来源。
- GLM 先核对密钥区域并测试连接。接口没有返回套餐等级时，仍可显示有效额度。
- DeepSeek 显示最近一次成功查询的余额，5 分钟后失效。金额与本机 Token 的估算费用分开显示。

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
