import AppKit
import SwiftUI

struct TodayTaskPanel: View {
    let ranking: WorkspaceUsageRanking
    let quotaConsumption: QuotaConsumption
    let showsCodexQuota: Bool

    @State private var selectedTaskID: TodayTaskUsageEntry.ID?
    @State private var detailWindowController: ProjectDetailWindowController?

    var body: some View {
        ZStack {
            panelContent

            if detailWindowController != nil {
                Color.black.opacity(0.12)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .contentShape(Rectangle())
                    .allowsHitTesting(true)
                    .transition(.opacity)
                    .accessibilityHidden(true)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            AgentVistaTheme.dashboardSurfaceStrong.opacity(0.74),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(AgentVistaTheme.dashboardBorder, lineWidth: 1)
        }
        .animation(.easeOut(duration: 0.14), value: detailWindowController != nil)
        .onChange(of: ranking.entries) { _, _ in
            guard let selectedTaskID else { return }
            guard
                let task = tasks.first(where: { $0.id == selectedTaskID }),
                let detailWindowController
            else {
                dismissTaskDetail()
                return
            }
            detailWindowController.update(task: task)
        }
        .onDisappear {
            dismissTaskDetail()
        }
    }

    private var panelContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            header

            Rectangle()
                .fill(AgentVistaTheme.dashboardBorder)
                .frame(height: 1)

            if tasks.isEmpty {
                emptyState
            } else {
                tableHeader
                taskList
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "checklist")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(AgentVistaTheme.dashboardAccent)
                .frame(width: 24, height: 24)
                .background(
                    AgentVistaTheme.dashboardAccent.opacity(0.09),
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )

            VStack(alignment: .leading, spacing: 1) {
                Text("今日任务")
                    .font(.system(size: 13, weight: .semibold))
                Text("进行中的任务优先")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(AgentVistaTheme.dashboardMutedText)
            }

            Spacer()

            headerMetric("任务", value: "\(tasks.count)")
            headerSeparator
            headerMetric("进行中", value: "\(runningTaskCount)")
            headerSeparator
            headerMetric("今日 Token", value: TokenFormatter.compact(ranking.totalTokens))
            if showsCodexQuota {
                headerSeparator
                headerMetric("Codex 额度消耗", value: quotaConsumption.formatted)
                    .help(QuotaConsumption.help)
            }
            headerSeparator
            headerMetric(
                "耗时",
                value: TokenFormatter.compactWorktime(ranking.totalAIWorktimeMilliseconds)
            )
        }
        .frame(height: 42)
        .padding(.horizontal, 12)
    }

    private var tableHeader: some View {
        taskColumns(
            status: "状态",
            task: "任务名",
            workspace: "所属项目",
            lastUpdated: "最后更新",
            replies: "回复",
            aiWorktime: "耗时",
            aiWorktimeHelp: "今日回复生命周期累计耗时",
            tokens: "今日 Token",
            action: "操作",
            isHeader: true
        )
        .padding(.horizontal, 12)
        .background(AgentVistaTheme.dashboardControlBackground.opacity(0.36))
    }

    private var taskList: some View {
        AgentVistaScrollView(.vertical) {
            LazyVStack(spacing: 0) {
                ForEach(tasks) { task in
                    Button {
                        presentTaskDetail(task)
                    } label: {
                        taskRow(task)
                    }
                    .buttonStyle(.plain)
                    .disabled(detailWindowController != nil)

                    if task.id != tasks.last?.id {
                        Rectangle()
                            .fill(AgentVistaTheme.dashboardBorder.opacity(0.62))
                            .frame(height: 1)
                            .padding(.leading, 64)
                    }
                }
            }
            .padding(.horizontal, 12)
        }
        .scrollIndicators(.visible)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyState: some View {
        ContentUnavailableView(
            "今日暂无任务",
            systemImage: "checklist",
            description: Text("今天产生 Token 用量的任务会显示在这里。")
        )
        .foregroundStyle(AgentVistaTheme.dashboardMutedText)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }

    private func taskRow(_ task: TodayTaskUsageEntry) -> some View {
        let status = ProjectReplyPresentation.status(task.status)
        return taskColumns(
            status: status.title,
            task: "\(task.conversation.sourceLabel) · \(task.title)",
            workspace: task.workspace.name,
            lastUpdated: ProjectUsageDateFormatter.relative(task.lastUpdatedAtMilliseconds),
            replies: "\(task.conversation.replies.count)",
            aiWorktime: TokenFormatter.compactWorktime(task.aiWorktimeMilliseconds),
            aiWorktimeHelp: "今日耗时："
                + TokenFormatter.worktime(task.aiWorktimeMilliseconds),
            tokens: TokenFormatter.compact(task.conversation.tokens),
            action: "查看详情",
            isHeader: false,
            statusColor: status.color,
            statusIcon: ProjectReplyPresentation.icon(task.status),
            isSelected: selectedTaskID == task.id
        )
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            "\(task.conversation.sourceLabel)，\(task.title)，所属项目 \(task.workspace.name)，"
                + "状态 \(status.title)，今日 "
                + "\(TokenFormatter.compact(task.conversation.tokens)) Token，"
                + "耗时 \(TokenFormatter.worktime(task.aiWorktimeMilliseconds))，"
                + "\(task.conversation.replies.count) 次回复"
        )
        .accessibilityHint("点击查看任务详情、用量、模型和 Skills / Tools 调用明细")
    }

    private func taskColumns(
        status: String,
        task: String,
        workspace: String,
        lastUpdated: String,
        replies: String,
        aiWorktime: String,
        aiWorktimeHelp: String,
        tokens: String,
        action: String,
        isHeader: Bool,
        statusColor: Color = AgentVistaTheme.dashboardMutedText,
        statusIcon: String? = nil,
        isSelected: Bool = false
    ) -> some View {
        let font: Font = isHeader
            ? .system(size: 12, weight: .semibold)
            : .system(size: 12, weight: .medium)
        let textColor = isHeader
            ? AgentVistaTheme.dashboardMutedText
            : AgentVistaTheme.dashboardPrimaryText.opacity(0.88)

        return HStack(spacing: 8) {
            HStack(spacing: 5) {
                if let statusIcon {
                    Image(systemName: statusIcon)
                        .font(.system(size: 8.5, weight: .semibold))
                }
                Text(status)
                    .lineLimit(1)
            }
            .foregroundStyle(isHeader ? textColor : statusColor)
            .frame(width: 62, alignment: .leading)

            HStack(spacing: 7) {
                if !isHeader {
                    Image(systemName: "text.bubble")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(AgentVistaTheme.dashboardAccentSecondary)
                }
                Text(task)
                    .help(task)
                    .font(isHeader ? font : .system(size: 12, weight: .semibold))
                    .lineLimit(2)
                    .truncationMode(.tail)
            }
            .frame(minWidth: 170, maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 6) {
                if !isHeader {
                    Image(systemName: "square.grid.3x3.topleft.filled")
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(AgentVistaTheme.dashboardAccentSecondary)
                }
                Text(workspace)
                    .help(workspace)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(width: 120, alignment: .leading)

            Text(lastUpdated)
                .monospacedDigit()
                .frame(width: 70, alignment: .leading)

            Text(replies)
                .monospacedDigit()
                .frame(width: 36, alignment: .trailing)

            Text(aiWorktime)
                .font(
                    isHeader
                        ? font
                        : .system(size: 12, weight: .semibold, design: .rounded)
                )
                .foregroundStyle(
                    isHeader ? textColor : AgentVistaTheme.dashboardAccentSecondary
                )
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.82)
                .frame(width: 64, alignment: .trailing)
                .help(aiWorktimeHelp)

            Text(tokens)
                .font(isHeader ? font : .system(size: 11, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .frame(width: 78, alignment: .trailing)

            HStack(spacing: 3) {
                Text(action)
                if !isHeader {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8, weight: .semibold))
                }
            }
            .foregroundStyle(isHeader ? textColor : AgentVistaTheme.dashboardAccent)
            .frame(width: 64, alignment: .trailing)
        }
        .font(font)
        .foregroundStyle(textColor)
        .frame(maxWidth: .infinity, minHeight: isHeader ? 28 : 44)
        .padding(.horizontal, 6)
        .background(
            isSelected ? AgentVistaTheme.dashboardAccent.opacity(0.09) : Color.clear,
            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
        )
    }

    private var tasks: [TodayTaskUsageEntry] {
        ranking.todayTasks
    }

    private var runningTaskCount: Int {
        tasks.filter { $0.status == .inProgress }.count
    }

    private var headerSeparator: some View {
        Rectangle()
            .fill(AgentVistaTheme.dashboardBorder)
            .frame(width: 1, height: 14)
    }

    private func headerMetric(_ title: String, value: String) -> some View {
        HStack(spacing: 5) {
            Text(title)
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(AgentVistaTheme.dashboardMutedText)
            Text(value)
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .foregroundStyle(AgentVistaTheme.dashboardAccent)
                .monospacedDigit()
        }
    }

    @MainActor
    private func presentTaskDetail(_ task: TodayTaskUsageEntry) {
        guard detailWindowController == nil,
              let parentWindow = NSApp.mainWindow ?? NSApp.keyWindow
        else { return }
        selectedTaskID = task.id
        let controller = ProjectDetailWindowController(
            task: task,
            parentWindow: parentWindow
        ) {
            detailWindowController = nil
            selectedTaskID = nil
        }
        detailWindowController = controller
        controller.show()
    }

    @MainActor
    private func dismissTaskDetail() {
        detailWindowController?.dismiss()
        detailWindowController = nil
        selectedTaskID = nil
    }
}

struct TodayTaskDetailView: View {
    let task: TodayTaskUsageEntry
    let onClose: () -> Void
    let onReplyHover: (ProjectReplyDetailRow?) -> Void
    @State private var selectedDetailTab = "回复明细"

    var body: some View {
        VStack(spacing: 0) {
            titleBar

            VStack(alignment: .leading, spacing: 12) {
                taskHeader
                HStack(spacing: 18) {
                    Text(task.conversation.sourceLabel)
                    Label("\(TokenFormatter.compact(task.conversation.tokens)) Token", systemImage: "number")
                    Label(TokenFormatter.compactWorktime(task.aiWorktimeMilliseconds), systemImage: "stopwatch")
                    Label("\(task.conversation.replies.count) 次回复", systemImage: "bubble.left")
                    Spacer(minLength: 0)
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(AgentVistaTheme.dashboardMutedText)
                Picker("详情内容", selection: $selectedDetailTab) {
                    Text("回复明细").tag("回复明细")
                    Text("用量与调用").tag("用量与调用")
                    Text("关联目录").tag("关联目录")
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .onChange(of: selectedDetailTab) { _, _ in onReplyHover(nil) }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            AgentVistaScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    switch selectedDetailTab {
                    case "用量与调用":
                        summaryCards
                        tokenBreakdownCard
                        activityUsageCard
                    case "关联目录":
                        workspaceDirectoryCard
                    default:
                        replyDetailCard
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 16)
            }
            .scrollIndicators(.visible)

            footer
        }
        .frame(minWidth: 720, minHeight: 520)
        .ignoresSafeArea(.container, edges: .top)
        .background { AgentVistaBackdrop() }
        .foregroundStyle(AgentVistaTheme.dashboardPrimaryText)
        .onDisappear { onReplyHover(nil) }
        .onExitCommand(perform: onClose)
    }

    private var titleBar: some View {
        ZStack {
            HStack(spacing: 8) {
                Image(systemName: "checklist")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(AgentVistaTheme.dashboardMutedText.opacity(0.55))
                Text("今日任务详情")
                    .font(.system(size: 12, weight: .semibold))
            }

            HStack {
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("关闭今日任务详情")
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity)
        .frame(height: 40)
        .background(AgentVistaTheme.dashboardSurfaceOpaque)
        .contentShape(Rectangle())
    }

    private var taskHeader: some View {
        let status = ProjectReplyPresentation.status(task.status)
        return HStack(spacing: 14) {
            Image(systemName: "text.bubble.fill")
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(Color.white)
                .frame(width: 52, height: 52)
                .background(
                    AgentVistaTheme.brandGradient,
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                )
                .shadow(color: AgentVistaTheme.dashboardAccent.opacity(0.22), radius: 8, y: 3)

            VStack(alignment: .leading, spacing: 5) {
                Text(task.title)
                    .font(.system(size: 20, weight: .semibold))
                    .lineLimit(2)
                    .truncationMode(.tail)

                HStack(spacing: 8) {
                    Label(task.workspace.name, systemImage: "square.grid.3x3.topleft.filled")
                    Label(
                        ProjectUsageDateFormatter.relative(task.lastUpdatedAtMilliseconds),
                        systemImage: "clock"
                    )
                }
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(AgentVistaTheme.dashboardMutedText)
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 10) {
                Label(status.title, systemImage: ProjectReplyPresentation.icon(task.status))
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(status.color)
                    .padding(.horizontal, 11)
                    .frame(height: 28)
                    .background(status.color.opacity(0.09), in: Capsule())
                    .overlay { Capsule().stroke(status.color.opacity(0.28), lineWidth: 1) }

                if let row = replyRows.first(where: { $0.reply.traceThreadID != nil }) {
                    Button {
                        onReplyHover(nil)
                        ReplyTraceWindowController.shared.show(row: row)
                    } label: {
                        Label("最新回复调用链", systemImage: "point.3.connected.trianglepath.dotted")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .tint(AgentVistaTheme.dashboardAccent)
                    .fixedSize()
                    .help("查看最新回复的调用链；其他回复可在下方回复明细中选择")
                }
            }
        }
        .padding(.horizontal, 2)
    }

    private var summaryCards: some View {
        LazyVGrid(
            columns: [GridItem(.flexible()), GridItem(.flexible())],
            spacing: 10
        ) {
            metricCard(
                "今日 Token",
                value: TokenFormatter.compact(task.conversation.tokens),
                icon: "number.square.fill",
                tint: AgentVistaTheme.dashboardAccent,
                tokenRate: task.conversation.averageOutputTokensPerSecond.map(TokenFormatter.rate) ?? "—"
            )
            metricCard(
                "耗时",
                value: TokenFormatter.compactWorktime(task.aiWorktimeMilliseconds),
                icon: "stopwatch.fill",
                tint: AgentVistaTheme.dashboardAccentSecondary
            )
            .help(
                "今日耗时："
                    + TokenFormatter.worktime(task.aiWorktimeMilliseconds)
            )
            .accessibilityLabel(
                "今日耗时 "
                    + TokenFormatter.worktime(task.aiWorktimeMilliseconds)
            )
            metricCard(
                "回复数",
                value: "\(task.conversation.replies.count)",
                icon: "bubble.left.and.text.bubble.right.fill",
                tint: AgentVistaTheme.accent
            )
            metricCard(
                "相关目录",
                value: "\(task.workspace.directories.count)",
                icon: "folder.fill",
                tint: AgentVistaTheme.dashboardAccentSecondary
            )
        }
    }

    private func metricCard(
        _ title: String, value: String, icon: String, tint: Color, tokenRate: String? = nil
    ) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 18, weight: .medium))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(tint)
                .frame(width: 32)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(AgentVistaTheme.dashboardMutedText)
                Text(value)
                    .font(.system(size: 18, weight: .semibold, design: .rounded))
                    .monospacedDigit()
            }
            Spacer(minLength: 12)
            if let tokenRate {
                VStack(alignment: .trailing, spacing: 3) {
                    Text("输出速率")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(AgentVistaTheme.dashboardMutedText)
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(tokenRate)
                            .font(.system(size: 18, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                        Text("Token/s")
                            .font(.system(size: 9, weight: .medium))
                            .foregroundStyle(AgentVistaTheme.dashboardMutedText)
                        TokenRateInfoButton(explanation: .todayTask)
                    }
                    .lineLimit(1)
                }
            }
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, minHeight: 66)
        .background(
            AgentVistaTheme.dashboardTile.opacity(0.82),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(AgentVistaTheme.dashboardBorder, lineWidth: 1)
        }
    }

    private var tokenBreakdownCard: some View {
        detailCard(title: "Token 用量构成", icon: "chart.bar.xaxis") {
            VStack(alignment: .leading, spacing: 12) {
                ProjectTokenCostEstimateCard(
                    tokenBreakdown: task.tokenBreakdown,
                    costBreakdown: task.conversation.estimatedCostBreakdown,
                    unpricedModelCount: task.conversation.unpricedModelCount,
                    referencePricedModelCount: task.conversation.referencePricedModelCount,
                    contextName: "本任务",
                    excludedTokenCount: task.unattributedTokens
                )

                if task.unattributedTokens > 0 {
                    Label(
                        "另有 \(TokenFormatter.compact(task.unattributedTokens)) Token 无法归属到具体回复",
                        systemImage: "info.circle"
                    )
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(AgentVistaTheme.dashboardMutedText)
                }
            }
        }
    }

    private var activityUsageCard: some View {
        detailCard(title: "模型与 Skills / Tools 用量", icon: "cpu") {
            VStack(alignment: .leading, spacing: 14) {
                activityUsageSection("模型调用", calls: task.conversation.modelCalls)
                Divider()
                activityUsageSection("Skills 调用", calls: task.conversation.skillCalls)
                Divider()
                activityUsageSection("Tools 调用", calls: task.conversation.toolCalls)
            }
        }
    }

    private func activityUsageSection(
        _ title: String,
        calls: [ProjectReplyActivityCall]
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title)
                Spacer()
                Text("\(calls.reduce(0) { $0 + $1.count }) 次")
                    .monospacedDigit()
            }
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(AgentVistaTheme.dashboardAccent)

            if calls.isEmpty {
                Text("本任务未调用")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(AgentVistaTheme.dashboardMutedText)
            } else {
                ForEach(calls) { call in
                    HStack(alignment: .top, spacing: 12) {
                        Text(call.name)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        Text("\(call.count) 次")
                            .monospacedDigit()
                            .foregroundStyle(AgentVistaTheme.dashboardMutedText)
                    }
                    .font(.system(size: 10.5, weight: .medium))
                }
            }
        }
    }

    private var workspaceDirectoryCard: some View {
        detailCard(title: "项目相关目录", icon: "folder.fill") {
            if task.workspace.directories.isEmpty {
                Text("未识别到相关目录")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(AgentVistaTheme.dashboardMutedText)
                    .frame(maxWidth: .infinity, minHeight: 42, alignment: .leading)
            } else {
                VStack(spacing: 0) {
                    ForEach(task.workspace.directories) { directory in
                        HStack(spacing: 9) {
                            Image(systemName: "folder")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(AgentVistaTheme.dashboardAccentSecondary)
                                .frame(width: 18)
                            Text(directory.name)
                                .font(.system(size: 10.5, weight: .semibold))
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(directory.name)
                            Spacer()
                        }
                        .frame(minHeight: 38)

                        if directory.id != task.workspace.directories.last?.id {
                            Rectangle()
                                .fill(AgentVistaTheme.dashboardBorder.opacity(0.62))
                                .frame(height: 1)
                                .padding(.leading, 28)
                        }
                    }
                }
            }
        }
    }

    private var replyDetailCard: some View {
        detailCard(title: "回复明细", icon: "bubble.left.and.text.bubble.right") {
            ProjectReplyDetailList(
                rows: replyRows,
                emptyDescription: "该任务今天还没有可展示的回复"
            ) { row in
                onReplyHover(row)
            }
        }
    }

    private func detailCard<Content: View>(
        title: String,
        icon: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: icon)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(AgentVistaTheme.dashboardPrimaryText.opacity(0.92))
            content()
        }
        .padding(13)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(
            AgentVistaTheme.dashboardTile.opacity(0.86),
            in: RoundedRectangle(cornerRadius: 11, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .stroke(AgentVistaTheme.dashboardBorder, lineWidth: 1)
        }
        .shadow(color: AgentVistaTheme.dashboardShadow.opacity(0.52), radius: 6, y: 2)
    }

    private var footer: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(AgentVistaTheme.dashboardBorder)
                .frame(height: 1)
            HStack {
                Spacer()
                Button("完成", action: onClose)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.white)
                    .frame(width: 78, height: 28)
                    .background(AgentVistaTheme.brandGradient, in: RoundedRectangle(cornerRadius: 7))
                    .buttonStyle(.plain)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 14)
            .frame(height: 48)
        }
        .background(AgentVistaTheme.dashboardSurfaceStrong.opacity(0.80))
    }

    private var replyRows: [ProjectReplyDetailRow] {
        task.conversation.replies.map { reply in
            ProjectReplyDetailRow(
                id: "\(task.id)-\(reply.id)",
                conversationTitle: task.title,
                reply: reply,
                sourceLabel: task.conversation.sourceLabel
            )
        }
        .sorted {
            if $0.reply.displayAtMilliseconds != $1.reply.displayAtMilliseconds {
                return $0.reply.displayAtMilliseconds > $1.reply.displayAtMilliseconds
            }
            return $0.id < $1.id
        }
    }

}
