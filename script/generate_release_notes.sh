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
  printf 'AgentVista 是一款第三方原生 macOS 菜单栏应用。你可以查看 Codex、Antigravity、GLM 和 DeepSeek 的 Token 用量、各服务的额度或余额，按项目、任务和回复分析模型与工具调用。统计保存在这台 Mac 上，无需注册 AgentVista 账户。\n\n'
  printf '## 本版本更新\n\n'

  normalized_highlights="${HIGHLIGHTS//|/$'\n'}"
  while IFS= read -r highlight || [[ -n "$highlight" ]]; do
    highlight="$(printf '%s' "$highlight" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
    highlight="${highlight#- }"
    if [[ -n "$highlight" ]]; then
      printf -- '- %s\n' "$highlight"
    fi
  done < <(printf '%s' "$normalized_highlights")

  cat <<'EOF'

## 功能全览

- **本机用量**支持 Codex、Antigravity、GLM 和 DeepSeek 四个渠道。看板与菜单栏弹窗共用筛选条件，默认全选。ZCode、DeepSeek CLI 和 PI 中的受支持调用按实际模型归类。
- **额度与余额**在「订阅与额度」中按服务和周期配置。看板与弹窗共享显示选项，独立于用量筛选。状态栏与刘海摘要共用另一组显示选项。
- **Codex 周额度**随本机用量更新。展开弹窗可查看今日或最近 168 小时的额度与周期累计 Token。在设置中可对比套餐并查看当前档位。
- **Antigravity** 通过本机 `agy` 查询额度和可用模型。查询失败时尝试显示 Orca 默认记录，标明来源和观测时间。本机采集与联网查询可分别开关。
- **GLM 和 DeepSeek** 的联网查询首次安装时默认关闭。可分别配置密钥查询 GLM 套餐、5 小时及 MCP 月度额度，或按币种查看 DeepSeek 可用余额。采集本机用量无需密钥。
- **用量分析**提供今日、7 日、30 日、累计和可选订阅周期统计，支持四类 Token 构成、模型趋势、日历、项目排行和 Skills / Tools 排行。
- **回复调用链**按时间线展示模型、工具和子代理。Codex 记录还可提供首 Token 延迟、慢工具和上下文压缩详情。GLM 和 DeepSeek 可显示本机任务名称和同一轮的多次模型请求。节点输入输出仅在打开详情时按需读取，不入库、不写日志、不上传。
- **输出速率**按可见输出和推理输出之和除以回复耗时计算。弹窗显示最近一次有效的已完成回复，任务与回复详情按所选范围汇总。
- **模型费用**在「订阅与额度」中点击服务名旁的「API 计费」查看。API 等值费用按内置模型单价估算，参考价以 ≈ 标记。
- **外观**可选经典、水墨、青瓷、暮霞、未来科技和仙侠六款皮肤。
- **本地统计**支持增量刷新和重建。Codex 支持压缩历史和分叉去重，Antigravity 按会话标识去重。应用不主动打开附件、项目文件或其他客户端的认证文件。

## 下载与安装

1. 在下方 **Assets** 下载 `AgentVista-macOS-unsigned.dmg` 和 `AgentVista-macOS-unsigned.dmg.sha256`。
2. 在下载目录执行下面的命令，确认输出为 `AgentVista-macOS-unsigned.dmg: OK`。

   ```bash
   shasum -a 256 -c AgentVista-macOS-unsigned.dmg.sha256
   ```

3. 打开 DMG，将 AgentVista 拖入「应用程序」文件夹。
4. 从「应用程序」启动 AgentVista，点击菜单栏图标查看额度和用量。

## 从 CodexVista 或 SpendScope 升级

- 旧版内置下载器使用旧安装包文件名，请从本页手动下载一次 AgentVista 安装包，并先退出旧版应用。
- 统计库与偏好分别优先从 CodexVista 迁移，缺少对应来源时再查找 SpendScope。保留旧数据库及 AgentVista 已有数据和设置。
- 确认新版正常后可移除旧版应用，保留旧数据目录。

## 系统与芯片支持

- macOS 14 或更高版本。
- Universal Binary，同时支持 Apple 芯片（arm64）和 Intel 芯片（x86_64）。

## 首次打开

应用使用临时签名，尚未使用 Apple Developer ID 签名或通过公证。如果 macOS 提示无法验证开发者，请先确认 DMG 来自本仓库的 GitHub Releases 并已通过 SHA-256 校验，再前往“系统设置 → 隐私与安全性”，选择“仍要打开”。[Apple 官方说明](https://support.apple.com/zh-cn/102445)

若系统提示应用已损坏或不安全，请勿强行打开。请重新下载并校验。如果仍有警告，请停止安装。

## 附件说明

- `AgentVista-macOS-unsigned.dmg`：macOS 安装包。
- `AgentVista-macOS-unsigned.dmg.sha256`：安装包 SHA-256 校验文件。
- `Source code (zip)` / `Source code (tar.gz)`：GitHub 根据本版本标签自动生成的源码包。

## 已知限制

- AgentVista 只统计本机可读取的会话。联网额度和余额查询无法补齐其他设备的用量明细。
- Antigravity 套餐推测无法可靠区分 Pro 与 Ultra。Orca 默认记录可能来自不同账户，不与 CLI 额度合并。
- API 等值费用仅供比较用量规模，实际账单以服务商为准。暂不提供账单对账或 API Key 实际消费分析。
- 输出速率是包含等待和工具执行的整轮回复平均值，不代表模型纯生成速度。缺少完整用量或有效耗时时显示“—”。
- 本地统计库使用结构 v21。仅支持 v20 或更早结构的旧版应用无法直接打开升级后的统计库。

## 完整变更

EOF
  printf '[%s](%s)\n' "$changelog_label" "$changelog_url"
} > "$OUTPUT_FILE"
