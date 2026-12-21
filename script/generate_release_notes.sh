#!/usr/bin/env bash

set -euo pipefail

TAG="${1:?Usage: generate_release_notes.sh <tag> <output-file> <repository-url>}"
OUTPUT_FILE="${2:?Usage: generate_release_notes.sh <tag> <output-file> <repository-url>}"
REPOSITORY_URL="${3:?Usage: generate_release_notes.sh <tag> <output-file> <repository-url>}"
HIGHLIGHTS="${RELEASE_HIGHLIGHTS:-}"

if [[ ! "$TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z][0-9A-Za-z.-]*)?$ ]]; then
  echo "Invalid tag: $TAG" >&2
  exit 1
fi

if [[ -z "$(printf '%s' "$HIGHLIGHTS" | tr -d '[:space:]|')" ]]; then
  echo "RELEASE_HIGHLIGHTS must contain at least one user-facing change." >&2
  exit 1
fi

target_ref="HEAD"
if git rev-parse -q --verify "refs/tags/$TAG" >/dev/null; then
  target_ref="$TAG"
fi
previous_tag="$(git describe --tags --match 'v[0-9]*' --abbrev=0 "$target_ref^" 2>/dev/null || true)"

if [[ -n "$previous_tag" ]]; then
  changelog_url="$REPOSITORY_URL/compare/$previous_tag...$TAG"
  changelog_label="查看 $previous_tag 到 $TAG 的完整变更"
else
  changelog_url="$REPOSITORY_URL/commits/$TAG"
  changelog_label="查看 $TAG 的完整提交记录"
fi

mkdir -p "$(dirname "$OUTPUT_FILE")"

{
  printf '## 关于 AgentVista\n\n'
  printf 'AgentVista（原 CodexVista）是一款原生 macOS 菜单栏应用，将本机 Codex 和 Antigravity 的使用记录整理为额度摘要和详细看板，无需额外登录，不上传使用数据。\n\n'
  printf '## 本版本更新\n\n'

  normalized_highlights="${HIGHLIGHTS//|/$'\n'}"
  while IFS= read -r highlight || [[ -n "$highlight" ]]; do
    highlight="$(printf '%s' "$highlight" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
    highlight="${highlight#- }"
    if [[ -n "$highlight" ]]; then
      printf -- '- %s\n' "$highlight"
    fi
  done < <(printf '%s' "$normalized_highlights")

  cat <<EOF

## 功能全览

- **额度与提醒**：状态栏或刘海下方展示 7 天额度和重置倒计时；菜单栏弹窗支持今日 / 7 日额度趋势、周期累计 Token 和节点增量，并提供剩余额度 20%、10%、5% 本机提醒。
- **Token 与趋势**：今日、7 日、30 日、累计及可选订阅周期统计，包含四类 Token、用量趋势，以及可按日 / 完整周查看的月度日历。
- **输出速率**：状态栏弹窗显示最近一次有效已完成回复的输出速率，任务与回复详情按所选范围汇总；以可见输出与推理输出之和除以回复累计耗时，排除输入与缓存输入，耗时包含等待和工具执行。
- **项目与调用**：项目、任务、回复下钻，查看 AI 工作时长、模型、Skills / Tools 与回复调用链；节点详情覆盖首 Token 延迟、推理阶段、慢工具、缓存命中、子代理和上下文压缩等本机记录。
- **模型费用**：按公开 API 标准价格展示等值估算，参考价模型明确标记，不冒充 Codex 订阅账单。
- **六款皮肤**：经典、水墨、青瓷、暮霞、未来科技和仙侠，统一覆盖看板、状态栏、刘海摘要、弹窗与设置。
- **可靠统计**：支持普通 JSONL 与 Zstandard 压缩历史，文件压缩、移动和重复扫描不会重复累计；依据明确的分叉关系核对继承历史，自动移除已确认的重复用量并保留新增消耗。
- **本地优先**：增量导入、手动刷新与全量重建；后台统计只读取最小字段，节点输入输出仅在用户打开详情时按需读取并短暂驻留内存，不入库、不写日志、不上传，也不主动读取附件、项目文件或认证文件。

## 下载与安装

1. 在下方 **Assets** 下载 \`AgentVista-macOS-unsigned.dmg\`。
2. 打开 DMG，将 AgentVista 拖入“应用程序”文件夹。
3. 在“应用程序”中打开 AgentVista。如果系统提示无法验证开发者，请参照下方的首次打开说明。

## 从 CodexVista 或 SpendScope 升级

- 旧版内置下载器使用旧安装包文件名，请从本页手动下载一次 AgentVista 安装包，并先退出旧版应用。
- 首次启动在新版数据库不存在时接续旧版统计，合并支持的偏好且保留新版已有设置；旧数据库保留，不修改 Codex 原始记录。
- 确认新版正常后可移除旧版应用，保留旧数据目录。通知权限需为新应用重新授权。

## 系统与芯片支持

- macOS 14 或更高版本。
- Universal Binary，同时支持 Apple 芯片（arm64）和 Intel 芯片（x86_64）。

## 未签名版本首次打开

当前安装包尚未使用 Apple Developer ID 签名和公证。如果 macOS 提示无法验证开发者，请先确认 DMG 来自本仓库的 GitHub Releases 并通过下方的 SHA-256 校验，再前往“系统设置 → 隐私与安全性”，选择“仍要打开”。[Apple 官方说明](https://support.apple.com/zh-cn/102445)

若系统提示应用已损坏或不安全，请勿强行打开。重新下载并校验；若仍有警告，请停止安装。

## 附件说明

- \`AgentVista-macOS-unsigned.dmg\`：macOS 安装包。
- \`AgentVista-macOS-unsigned.dmg.sha256\`：安装包 SHA-256 校验文件。
- \`Source code (zip)\` / \`Source code (tar.gz)\`：GitHub 根据本版本标签自动生成的源码包。

下载 DMG 和校验文件后，可在同一目录执行：

\`\`\`bash
shasum -a 256 -c AgentVista-macOS-unsigned.dmg.sha256
\`\`\`

## 已知限制

- 当前安装包未签名、未公证，首次启动需要手动确认。
- AgentVista 仅统计本机 Codex 和 Antigravity 记录，不同步其他设备或服务端历史。
- 模型费用仅为 API 标准价下的等值估算，不代表 Codex 实际账单；暂不提供账单对账或 API Key 实际消费分析。
- 输出速率是包含等待和工具执行的整轮回复平均值，不代表模型纯生成速度；缺少完整用量或有效耗时时显示“—”。
- 本地统计库使用结构 v19，不支持直接降级到仅支持结构 v18 或更早版本的应用。

## 完整变更

[$changelog_label]($changelog_url)
EOF
} > "$OUTPUT_FILE"
