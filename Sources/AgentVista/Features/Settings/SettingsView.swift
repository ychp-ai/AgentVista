import SwiftUI

struct SettingsView: View {
    private enum Category: Hashable {
        case appearance, dashboard, data, subscription
    }

    private enum Layout {
        static let controlWidth: CGFloat = 248
        static let columnSpacing: CGFloat = 20
        static let rowHeight: CGFloat = 56
        static let cardHorizontalPadding: CGFloat = 16
    }

    let store: DashboardStore
    let updateService: AppUpdateService
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(AppPreferenceKeys.skin)
    private var skinRaw = AppSkinPreference.standard.rawValue
    @AppStorage(AppPreferenceKeys.colorScheme)
    private var colorSchemeRaw = AppColorSchemePreference.system.rawValue
    @AppStorage(AppPreferenceKeys.keepsDashboardOnTop) private var keepsDashboardOnTop = false
    @AppStorage(AppPreferenceKeys.dashboardCloseBehavior)
    private var dashboardCloseBehaviorRaw = DashboardCloseBehavior.closeDashboard.rawValue
    @AppStorage(AppPreferenceKeys.automaticRefreshEnabled) private var automaticRefreshEnabled = true
    @AppStorage(AppPreferenceKeys.showsLivePreview) private var showsLivePreview = true
    @QuotaDisplayPreferences(.dashboard) private var dashboardQuotas
    @QuotaDisplayPreferences(.menuBar) private var menuBarQuotas
    @AppStorage(AppPreferenceKeys.antigravityCollectionEnabled) private var antigravityCollectionEnabled = true
    @AppStorage(AppPreferenceKeys.antigravityQuotaEnabled) private var antigravityQuotaEnabled = true
    @AppStorage(AppPreferenceKeys.quotaAutomaticRefreshEnabled) private var quotaAutomaticRefreshEnabled = true
    @AppStorage(AppPreferenceKeys.antigravityPlan) private var antigravityPlanRaw = AntigravityPlanPreference.unspecified.rawValue
    @AppStorage(AppPreferenceKeys.glmUsageEnabled) private var glmUsageEnabled = true
    @AppStorage(AppPreferenceKeys.deepSeekUsageEnabled) private var deepSeekUsageEnabled = true
    @AppStorage(AppPreferenceKeys.glmCollectionEnabled) private var glmCollectionEnabled = false
    @AppStorage(AppPreferenceKeys.summaryPlacement) private var summaryPlacementRaw = SummaryPlacementPreference.menuBar.rawValue
    @AppStorage(AppPreferenceKeys.showsResetCountdown) private var showsResetCountdown = true
    @AppStorage(AppPreferenceKeys.quotaDisplay) private var quotaDisplayRaw = QuotaDisplayPreference.remaining.rawValue
    @AppStorage(AppPreferenceKeys.firstSubscriptionDate)
    private var firstSubscriptionTimestamp = 0.0
    @FocusState private var subscriptionDateIsFocused: Bool
    @State private var isEditingSubscriptionDate = false
    @State private var showsRebuildConfirmation = false
    @State private var showsAllPlans = false
    @State private var selectedCategory = Category.appearance
    @State private var openSummaryOptions = false
    @State private var credentialEditor: AccountCredentialEditorModel?
    @AppStorage(AppPreferenceKeys.deepSeekCollectionEnabled) private var deepSeekCollectionEnabled = false

    var body: some View {
        TabView(selection: $selectedCategory) {
            settingsPage { appearanceSettings }
                .tabItem { Label("外观", systemImage: "paintpalette") }
                .tag(Category.appearance)
            settingsPage { dashboardAndSummarySettings }
                .tabItem { Label("看板与摘要", systemImage: "rectangle.3.group") }
                .tag(Category.dashboard)
            settingsPage { dataAndRefreshSettings; softwareUpdateSettings }
                .tabItem { Label("数据与更新", systemImage: "externaldrive") }
                .tag(Category.data)
            ScrollViewReader { proxy in
                settingsPage { planAndBillingSettings; privacyNotice }
                    .task(id: openSummaryOptions) {
                        guard openSummaryOptions else { return }
                        proxy.scrollTo("summaryQuotaOptions", anchor: .top)
                        openSummaryOptions = false
                    }
            }
            .tabItem { Label("订阅与额度", systemImage: "creditcard") }
            .tag(Category.subscription)
        }
        .padding(12)
        .frame(width: 640, height: 700)
        .background { AgentVistaBackdrop() }
        .task {
            await store.start()
        }
        .onAppear {
            finishEditingSubscriptionDate()
        }
        .onDisappear {
            finishEditingSubscriptionDate()
        }
        .onChange(of: antigravityCollectionEnabled) { _, enabled in
            Task { await store.antigravityCollectionPreferenceDidChange(isEnabled: enabled) }
        }
        .onChange(of: antigravityQuotaEnabled) { Task { await store.quotaSettingsDidChange(.antigravity) } }
        .onChange(of: quotaAutomaticRefreshEnabled) { _, enabled in store.setQuotaAutomaticRefreshEnabled(enabled) }
        .onChange(of: glmUsageEnabled) { Task { await store.modelUsagePreferenceDidChange(.glm) } }
        .onChange(of: deepSeekUsageEnabled) { Task { await store.modelUsagePreferenceDidChange(.deepSeek) } }
        .onChange(of: glmCollectionEnabled) { Task { await store.quotaSettingsDidChange(.glm) } }
        .onChange(of: deepSeekCollectionEnabled) { Task { await store.quotaSettingsDidChange(.deepSeek) } }
        .sheet(item: $credentialEditor) { editor in
            AccountCredentialEditorView(model: editor) {
                await store.quotaSettingsDidChange(.init(account: editor.service))
            }
        }
        .alert("清空并重新抓取所有数据？", isPresented: $showsRebuildConfirmation) {
            Button("取消", role: .cancel) {}
            Button("清空并重新抓取", role: .destructive) {
                Task { await store.rebuildFromLocalData() }
            }
        } message: {
            Text("这会清空 AgentVista 已导入的本机统计和检查点，然后从已启用的本机数据源重新抓取。不会删除原始记录。")
        }
    }

    private func settingsPage<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        AgentVistaScrollView {
            AgentVistaGlassGroup(spacing: 20) {
                VStack(alignment: .leading, spacing: 20) { content() }
                    .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .padding(16)
        }
        .scrollIndicators(.automatic)
    }

    private var appearanceSettings: some View {
        settingsSection("外观") {
            VStack(spacing: 0) {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3), spacing: 10) {
                    ForEach(AppSkinPreference.allCases) { skin in
                        AgentVistaSkinPreview(
                            skin: skin,
                            isSelected: AppSkinPreference.resolved(from: skinRaw) == skin,
                            compact: true
                        ) { skinRaw = skin.rawValue }
                    }
                }
                .padding(.vertical, 14)
                settingsDivider
                preferenceRow("色系", detail: appearanceDetail) {
                    if let fixedScheme = selectedSkin.fixedColorScheme {
                        Label(fixedScheme == .light ? "浅色" : "深色", systemImage: fixedScheme == .light ? "sun.max" : "moon")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(AgentVistaTheme.selectionText)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 6)
                            .background(AgentVistaTheme.selectionSurface, in: RoundedRectangle(cornerRadius: 7))
                            .accessibilityLabel(appearanceDetail)
                    } else {
                        segmentedGroup {
                            selectionSegment(
                                "跟随系统",
                                isSelected: colorSchemePreference == .system
                            ) {
                                colorSchemeRaw = AppColorSchemePreference.system.rawValue
                            }
                            selectionSegment(
                                "浅色",
                                isSelected: colorSchemePreference == .light
                            ) {
                                colorSchemeRaw = AppColorSchemePreference.light.rawValue
                            }
                            selectionSegment(
                                "深色",
                                isSelected: colorSchemePreference == .dark
                            ) {
                                colorSchemeRaw = AppColorSchemePreference.dark.rawValue
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, Layout.cardHorizontalPadding)
            .settingsCard()
        }
    }

    private var colorSchemePreference: AppColorSchemePreference {
        AppColorSchemePreference.resolved(from: colorSchemeRaw)
    }

    private var selectedSkin: AppSkinPreference {
        AppSkinPreference.resolved(from: skinRaw)
    }

    private var appearanceDetail: String {
        if let fixedScheme = selectedSkin.fixedColorScheme {
            return "\(selectedSkin.title)皮肤仅支持\(fixedScheme == .light ? "浅色" : "深色")"
        }
        if selectedSkin != .standard {
            return colorSchemePreference == .system ? "\(selectedSkin.title)明暗自动跟随 macOS" : selectedSkin.detail
        }
        return switch colorSchemePreference {
        case .system: "自动跟随 macOS 外观设置"
        case .light: "铝灰底色，钴蓝与精密刻度"
        case .dark: "深钢蓝底色，清晰分层"
        }
    }

    private var settingsHeader: some View {
        HStack(spacing: 12) {
            Image("MenuBarIcon")
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .frame(width: 18, height: 18)
                .foregroundStyle(.white)
                .padding(8)
                .background(AgentVistaTheme.brandGradient, in: RoundedRectangle(cornerRadius: 9))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text("AgentVista 设置")
                    .font(.title3.weight(.semibold))
                Text("管理看板、状态栏、本机用量和订阅额度")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var dashboardAndSummarySettings: some View {
        dashboardSettings
        statusBarSettings
    }

    private func channelBinding(_ provider: UsageProvider) -> Binding<Bool> {
        Binding(
            get: { store.selectedChannel.includes(provider) },
            set: { _ in store.toggleChannel(provider) }
        )
    }

    private var dashboardSettings: some View {
        settingsSection("看板") {
            VStack(spacing: 0) {
                preferenceRow("置顶显示", detail: "让看板始终显示在其他普通窗口上方") {
                    Toggle("", isOn: $keepsDashboardOnTop)
                        .labelsHidden()
                        .toggleStyle(.switch)
                }
                settingsDivider
                preferenceRow("关闭按钮", detail: dashboardCloseBehaviorDetail) {
                    segmentedGroup {
                        selectionSegment(
                            "仅关闭看板",
                            isSelected: dashboardCloseBehavior == .closeDashboard
                        ) {
                            dashboardCloseBehaviorRaw = DashboardCloseBehavior
                                .closeDashboard.rawValue
                        }
                        selectionSegment(
                            "退出程序",
                            isSelected: dashboardCloseBehavior == .quitApplication
                        ) {
                            dashboardCloseBehaviorRaw = DashboardCloseBehavior
                                .quitApplication.rawValue
                        }
                    }
                }
                settingsDivider
                VStack(alignment: .leading, spacing: 9) {
                    settingLabel("看板渠道", detail: "筛选看板用量。额度与余额在「订阅与额度」中设置")
                    HStack(spacing: 18) {
                        ForEach(UsageProvider.allCases, id: \.self) { provider in
                            Toggle(provider.displayName, isOn: channelBinding(provider))
                        }
                    }
                    .toggleStyle(.checkbox)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 11)
            }
            .padding(.horizontal, Layout.cardHorizontalPadding)
            .settingsCard()
        }
    }

    private var dashboardCloseBehavior: DashboardCloseBehavior {
        DashboardCloseBehavior.resolved(from: dashboardCloseBehaviorRaw)
    }

    private var dashboardCloseBehaviorDetail: String {
        switch dashboardCloseBehavior {
        case .closeDashboard:
            "关闭后仍可从状态栏再次打开看板"
        case .quitApplication:
            "点击看板关闭按钮时退出 AgentVista"
        }
    }

    private var statusBarSettings: some View {
        settingsSection("状态栏与刘海") {
            VStack(spacing: 0) {
                preferenceRow("展示位置", detail: "无刘海屏幕自动使用状态栏") {
                    segmentedGroup {
                        selectionSegment("状态栏", isSelected: summaryPlacementRaw == SummaryPlacementPreference.menuBar.rawValue) {
                            summaryPlacementRaw = SummaryPlacementPreference.menuBar.rawValue
                        }
                        selectionSegment("刘海下方", isSelected: summaryPlacementRaw == SummaryPlacementPreference.notch.rawValue) {
                            summaryPlacementRaw = SummaryPlacementPreference.notch.rawValue
                        }
                    }
                }
                VStack(spacing: 0) {
                    settingsDivider
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            settingLabel("预览效果", detail: "与所选位置使用同一绘制样式")
                            Spacer()
                            Button("额度显示设置…") {
                                openSummaryOptions = true
                                selectedCategory = .subscription
                            }
                            .controlSize(.small)
                        }
                        ViewThatFits(in: .horizontal) {
                            statusBarPreviewContent
                                .frame(maxWidth: .infinity, minHeight: 38)
                            AgentVistaScrollView(.horizontal, showsIndicators: false) {
                                statusBarPreviewContent
                                    .padding(.horizontal, 10)
                                    .frame(minHeight: 38)
                            }
                        }
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 7))
                        .clipShape(RoundedRectangle(cornerRadius: 7))
                    }
                    .padding(.vertical, 10)
                }
            }
            .padding(.horizontal, Layout.cardHorizontalPadding)
            .settingsCard()
        }
    }

    @ViewBuilder
    private var dataAndRefreshSettings: some View {
        settingsSection("数据与刷新") {
            VStack(alignment: .leading, spacing: 0) {
                preferenceRow(
                    "自动刷新用量",
                    detail: automaticRefreshEnabled
                        ? "每 60 秒从本机读取勾选渠道的 Token 用量"
                        : "已暂停用量自动刷新，保留各渠道的选择"
                ) {
                    Toggle("自动刷新用量", isOn: automaticRefreshBinding)
                        .labelsHidden()
                        .toggleStyle(.switch)
                }
                settingsDivider
                localSourceRows
                settingsDivider
                modelUsageRow(.glm, enabled: $glmUsageEnabled)
                settingsDivider
                modelUsageRow(.deepSeek, enabled: $deepSeekUsageEnabled)
            }
            .padding(.horizontal, Layout.cardHorizontalPadding)
            .settingsCard()
        }

        settingsSection("数据维护") {
            VStack(spacing: 0) {
                settingsRow {
                    settingLabel("手动刷新本机用量", detail: "本机数据上次刷新 · \(lastRefreshText)")
                } control: {
                    Button {
                        Task { await store.refreshUsage(in: .local) }
                    } label: {
                        if store.isRefreshing {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Label("立即刷新", systemImage: "arrow.clockwise")
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(store.isRefreshing || store.isRebuildingData)
                }
                settingsDivider
                settingsRow {
                    settingLabel("重建本地数据", detail: "清空统计与检查点，重新读取已启用的本机来源")
                } control: {
                    Button(role: .destructive) {
                        showsRebuildConfirmation = true
                    } label: {
                        if store.isRebuildingData {
                            HStack(spacing: 6) {
                                ProgressView()
                                    .controlSize(.small)
                                Text("正在重新抓取")
                            }
                        } else {
                            Label("清空并重抓", systemImage: "arrow.triangle.2.circlepath")
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(store.isRefreshing || store.isRebuildingData)
                }
                if store.isRebuildingData, let progress = store.rebuildProgress {
                    rebuildProgressView(progress)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .padding(.horizontal, Layout.cardHorizontalPadding)
            .settingsCard()
            .animation(.easeOut(duration: 0.16), value: store.isRebuildingData)
        }
    }

    @ViewBuilder
    private var localSourceRows: some View {
        let summary = store.sourceSummary
        VStack(alignment: .leading, spacing: 7) {
            channelHeader(.codex, active: true) {
                localRefreshTime(summary?.codexLastSuccessfulRefresh)
                Spacer(minLength: 0)
            }
            HStack(spacing: 12) {
                sourceStatus("CLI", health: summary?.cli, detail: "Codex 命令行会话与用量")
                sourceStatus("macOS", health: summary?.desktop, detail: "Codex 桌面端会话与用量")
                sourceStatus("线程索引", health: summary?.index, detail: "本地线程状态与归档信息")
            }
        }
        .padding(.vertical, 11)

        settingsDivider

        VStack(alignment: .leading, spacing: 7) {
            channelHeader(.antigravity, active: antigravityCollectionEnabled) {
                if antigravityCollectionEnabled {
                    if summary?.antigravity == .degraded {
                        healthLabel(.degraded)
                    } else {
                        localRefreshTime(summary?.antigravityLastSuccessfulRefresh)
                    }
                }
                Spacer(minLength: 0)
                Toggle("采集", isOn: $antigravityCollectionEnabled)
                    .toggleStyle(.switch)
                    .accessibilityLabel("Antigravity 采集")
            }
            if antigravityCollectionEnabled {
                HStack(spacing: 12) {
                    sourceStatus("IDE", health: summary?.antigravityIDE, detail: "Antigravity 桌面端会话")
                    sourceStatus("CLI (agy)", health: summary?.antigravityCLISessions, detail: "已安装表示检测到 agy，已连接表示已读取本机 CLI 会话")
                    sourceStatus("Orca 托管", health: summary?.antigravityOrca, detail: "Orca 托管的 Antigravity 会话")
                }
            }
            if !antigravityCollectionEnabled {
                Text("本机用量采集已关闭，已导入的历史统计仍可查看。")
                    .font(.caption)
                    .foregroundStyle(AgentVistaTheme.dashboardMutedText)
            }
        }
        .padding(.vertical, 11)
    }

    private func modelUsageRow(_ service: AccountService, enabled: Binding<Bool>) -> some View {
        let provider = service.usageProvider
        let summary = store.sourceSummary
        func health(_ kind: UsageSourceKind) -> SourceHealth? {
            summary.map { $0.modelSources.contains(kind) ? .connected : .missing }
        }
        return VStack(alignment: .leading, spacing: 7) {
            channelHeader(.init(account: service), active: enabled.wrappedValue) {
                if enabled.wrappedValue {
                    if summary?.failedModelProviders.contains(provider) == true {
                        healthLabel(.degraded)
                    } else {
                        localRefreshTime(summary?.modelLastRefresh[provider])
                    }
                }
                Spacer(minLength: 0)
                Toggle("采集", isOn: enabled)
                    .toggleStyle(.switch)
                    .accessibilityLabel("\(provider.displayName) 采集")
            }
            if enabled.wrappedValue {
                HStack(spacing: 12) {
                    if service == .glm {
                        sourceStatus("ZCode", health: health(.glmZCode), detail: "ZCode 本机 GLM 请求用量")
                    }
                    sourceStatus("DeepSeek CLI", health: health(service == .glm ? .glmDSH : .deepSeekCLI),
                                 detail: "DeepSeek CLI 中的 \(provider.displayName) 模型用量")
                    sourceStatus("PI", health: health(service == .glm ? .glmPI : .deepSeekPI),
                                 detail: "PI 中的 \(provider.displayName) 模型用量")
                }
            } else {
                Text("本机用量采集已关闭，已导入的历史统计仍可查看。")
                    .font(.caption)
                    .foregroundStyle(AgentVistaTheme.dashboardMutedText)
            }
        }
        .padding(.vertical, 11)
    }

    private func channelHeader<Controls: View>(
        _ service: SubscriptionService, active: Bool, @ViewBuilder controls: () -> Controls
    ) -> some View {
        HStack(spacing: 12) {
            serviceTitle(service, usage: true)
            controls()
            ChannelAutomaticRefreshToggle(service: service, available: active && automaticRefreshEnabled)
        }
        .controlSize(.small)
        .frame(minHeight: 24)
    }

    private func refreshTime(_ date: Date) -> String {
        date.formatted(date: Calendar.current.isDateInToday(date) ? .omitted : .abbreviated, time: .standard)
    }

    @ViewBuilder
    private func localRefreshTime(_ date: Date?) -> some View {
        if let date {
            Text("上次读取 \(refreshTime(date))")
                .font(.caption.monospacedDigit())
                .foregroundStyle(AgentVistaTheme.dashboardMutedText)
        }
    }

    private func rebuildProgressView(_ progress: ImportProgress) -> some View {
        HStack(spacing: 0) {
            Spacer(minLength: 0)

            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 8) {
                    Text(rebuildProgressTitle(progress))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)

                    Spacer(minLength: 8)

                    if let total = progress.totalFileCount {
                        Text("\(progress.completedFileCount) / \(total) 个文件")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }

                Group {
                    if let fraction = progress.fractionCompleted {
                        ProgressView(value: fraction)
                    } else {
                        ProgressView()
                    }
                }
                .progressViewStyle(.linear)
            }
            .frame(width: Layout.controlWidth)
        }
        .padding(.bottom, 12)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("本地数据重建进度")
        .accessibilityValue(rebuildProgressAccessibilityValue(progress))
    }

    private func rebuildProgressTitle(_ progress: ImportProgress) -> String {
        switch progress.stage {
        case .resetting: "正在清空旧统计"
        case .discovering: "正在扫描 Codex 数据"
        case .importing:
            progress.totalFileCount == 0 ? "未发现可抓取文件" : "正在抓取本地记录"
        case .finalizing: "正在生成统计结果"
        }
    }

    private func rebuildProgressAccessibilityValue(_ progress: ImportProgress) -> String {
        guard let total = progress.totalFileCount else {
            return rebuildProgressTitle(progress)
        }
        let percentage = Int(((progress.fractionCompleted ?? 0) * 100).rounded())
        return "\(rebuildProgressTitle(progress))，已处理 \(progress.completedFileCount) / \(total) 个文件，\(percentage)%"
    }

    private var subscriptionList: some View {
        settingsSection("套餐与额度") {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 12) {
                    Text("联网额度与余额")
                        .font(AgentVistaTheme.headingFont(size: 14))
                    Spacer()
                    Button {
                        store.refreshQuotas()
                    } label: {
                        Label(store.isRefreshingQuotas ? "查询中…" : "立即查询", systemImage: "arrow.clockwise")
                    }
                    .help("查询已启用的联网服务，同一账户的查询间隔至少为 60 秒")
                    .disabled(store.isRefreshingQuotas || store.isRebuildingData ||
                              !(antigravityQuotaEnabled || glmCollectionEnabled || deepSeekCollectionEnabled))
                    Toggle("自动刷新", isOn: $quotaAutomaticRefreshEnabled)
                        .toggleStyle(.switch)
                        .accessibilityLabel("自动刷新联网额度与余额")
                        .help("每 60 秒刷新下方已开启联网查询的服务。Codex 周额度随本机用量更新。")
                }
                .controlSize(.small)
                .padding(.vertical, 11)
                settingsDivider
                subscriptionRow(.codex) {
                    Text(store.aggregateSnapshot?.planName ?? DashboardSnapshot.unknownCodexPlan)
                        .foregroundStyle(AgentVistaTheme.dashboardMutedText)
                    Button("查看全部套餐") { showsAllPlans = true }
                        .popover(isPresented: $showsAllPlans) {
                            CodexPlanList(currentPlanName: store.aggregateSnapshot?.planName)
                        }
                }
                settingsDivider
                subscriptionRow(.antigravity) {
                    Picker("Antigravity 当前套餐", selection: $antigravityPlanRaw) {
                        ForEach(AntigravityPlanPreference.allCases) { plan in
                            Text(plan.pickerTitle).tag(plan.rawValue)
                        }
                    }
                    .labelsHidden()
                    .frame(width: Layout.controlWidth)
                } detail: {
                    HStack(spacing: 10) {
                        sourceStatus("agy CLI", health: store.sourceSummary?.antigravityCLI,
                                     detail: "通过 Antigravity CLI 查询额度和可用模型")
                        Text("额度与可用模型")
                        Spacer()
                        Toggle("联网查询", isOn: $antigravityQuotaEnabled)
                            .toggleStyle(.switch)
                            .accessibilityLabel("Antigravity 通过 agy CLI 联网查询额度与可用模型")
                    }
                    .controlSize(.small)
                    TimelineView(.periodic(from: .now, by: 60)) { context in
                        let detail = AntigravityPlanPreference.resolved(from: antigravityPlanRaw).detail(
                            inference: antigravityQuotaEnabled ? store.aggregateSnapshot?.antigravityPlanInference : nil,
                            at: context.date
                        )
                        HStack(spacing: 12) {
                            Text(detail)
                                .minimumScaleFactor(0.9)
                                .help(detail)
                            HStack(spacing: 12) {
                                Link("Google AI 价格 ↗", destination: URL(string: "https://gemini.google/us/subscriptions/")!)
                                Link("AGY 价格 ↗", destination: URL(string: "https://antigravity.google/pricing/")!)
                            }
                            .fixedSize()
                            .foregroundStyle(AgentVistaTheme.dashboardAccent)
                        }
                        .lineLimit(1)
                    }
                }
                settingsDivider
                accountRow(.glm, enabled: $glmCollectionEnabled)
                settingsDivider
                accountRow(.deepSeek, enabled: $deepSeekCollectionEnabled)
            }
            .padding(.horizontal, Layout.cardHorizontalPadding)
            .settingsCard()
            Text("菜单栏弹窗跟随「看板」，刘海摘要跟随「状态栏」。隐藏项目不影响数据采集。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)
        }
    }

    private func accountRow(_ service: AccountService, enabled: Binding<Bool>) -> some View {
        subscriptionRow(.init(account: service)) {
            if service == .glm, enabled.wrappedValue, let plan = store.aggregateSnapshot?.quotas.glmPlan(at: .now) {
                Text(plan.rawValue)
                    .foregroundStyle(AgentVistaTheme.dashboardMutedText)
                    .accessibilityLabel("当前套餐 \(plan.rawValue)")
            }
            Button("管理密钥…") {
                credentialEditor = AccountCredentialEditorModel(store: service.store())
            }
            .accessibilityLabel("\(service.title) 管理 API 密钥")
            Toggle("联网查询", isOn: enabled)
                .toggleStyle(.switch)
                .accessibilityLabel("\(service.title) 联网查询")
        }
    }

    private func serviceTitle(_ service: SubscriptionService, usage: Bool = false) -> some View {
        HStack(spacing: 6) {
            SubscriptionServiceIcon(service: service)
            Text(usage && service == .glm ? "GLM" : service.title).font(AgentVistaTheme.headingFont(size: 14))
        }
    }

    private func subscriptionRow<Controls: View, Detail: View>(
        _ service: SubscriptionService,
        @ViewBuilder controls: () -> Controls, @ViewBuilder detail: () -> Detail = { EmptyView() }
    ) -> some View {
        let title = service.title
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 10) {
                serviceTitle(service)
                ServicePricingButton(service: service)
                Spacer(minLength: 6)
                controls()
            }
            .controlSize(.small)
            .frame(minHeight: 24)

            detail()
                .font(.caption)
                .foregroundStyle(AgentVistaTheme.dashboardMutedText)

            ForEach(service.options, id: \.self) { option in
                HStack(spacing: 8) {
                    Text(option.title).foregroundStyle(AgentVistaTheme.dashboardPrimaryText)
                    Spacer()
                    quotaDisplayButton("看板", isOn: $dashboardQuotas.binding(for: option))
                        .accessibilityLabel("\(title) \(option.title) 看板与菜单栏弹窗")
                    quotaDisplayButton("状态栏", isOn: $menuBarQuotas.binding(for: option))
                        .accessibilityLabel("\(title) \(option.title) 状态栏与刘海")
                }
            }
        }
        .padding(.vertical, 11)
    }

    private func quotaDisplayButton(_ title: String, isOn: Binding<Bool>) -> some View {
        let selected = isOn.wrappedValue
        let tint = selected ? AgentVistaTheme.dashboardAccent : Color.gray
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        return Button {
            isOn.wrappedValue.toggle()
        } label: {
            HStack(spacing: 4) {
                if selected {
                    Image(systemName: "checkmark").font(.caption.weight(.bold))
                }
                Text(title).font(.callout.weight(.medium))
            }
            .frame(minWidth: 72, minHeight: 24)
            .foregroundStyle(selected ? tint : Color(nsColor: .secondaryLabelColor))
            .background(tint.opacity(0.1), in: shape)
            .overlay { shape.strokeBorder(tint.opacity(selected ? 0.35 : 0.18)) }
        }
        .buttonStyle(AgentVistaControlStyle())
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityValue(selected ? "已启用" : "已停用")
        .help(selected ? "点击隐藏「\(title)」中的此项" : "点击在「\(title)」中显示此项")
    }

    private var planAndBillingSettings: some View {
        VStack(alignment: .leading, spacing: 20) {
            settingsSection("订阅周期") {
                VStack(spacing: 0) {
                    preferenceRow(
                        "第一次订阅时间",
                        detail: subscriptionCycleDetail
                    ) {
                        subscriptionDateControl
                    }
                }
                .padding(.horizontal, Layout.cardHorizontalPadding)
                .settingsCard()
            }

            subscriptionList

            settingsSection("状态栏与刘海额度") {
                VStack(spacing: 0) {
                    preferenceRow("显示额度与余额", detail: "关闭后仅保留状态栏图标") {
                        Toggle("", isOn: $showsLivePreview)
                            .labelsHidden()
                            .toggleStyle(.switch)
                    }

                    VStack(spacing: 0) {
                        settingsDivider

                        preferenceRow("额度口径", detail: "仅影响百分比，余额始终显示可用金额") {
                            segmentedGroup {
                                selectionSegment(
                                    "已用量",
                                    isSelected: quotaDisplayRaw == QuotaDisplayPreference.used.rawValue
                                ) {
                                    quotaDisplayRaw = QuotaDisplayPreference.used.rawValue
                                }
                                selectionSegment(
                                    "剩余量",
                                    isSelected: quotaDisplayRaw == QuotaDisplayPreference.remaining.rawValue
                                ) {
                                    quotaDisplayRaw = QuotaDisplayPreference.remaining.rawValue
                                }
                            }
                        }
                        settingsDivider

                        preferenceRow("重置倒计时", detail: "控制摘要及悬浮提示中的倒计时") {
                            Toggle("", isOn: $showsResetCountdown)
                                .labelsHidden()
                                .toggleStyle(.switch)
                        }
                    }
                    .disabled(!showsLivePreview)
                    .opacity(showsLivePreview ? 1 : 0.45)
                }
                .padding(.horizontal, Layout.cardHorizontalPadding)
                .settingsCard()
            }
            .id("summaryQuotaOptions")
        }
    }

    @ViewBuilder
    private var subscriptionDateControl: some View {
        if let firstSubscriptionDate {
            if isEditingSubscriptionDate {
                subscriptionDateEditor
            } else {
                subscriptionDateSummary(firstSubscriptionDate)
            }
        } else {
            Button("设置时间") {
                updateFirstSubscriptionDate(.now)
                beginEditingSubscriptionDate()
            }
            .buttonStyle(.bordered)
        }
    }

    private var subscriptionDateEditor: some View {
        HStack(spacing: 8) {
            DatePicker(
                "第一次订阅时间",
                selection: firstSubscriptionDateBinding,
                in: Date.distantPast...Date.now,
                displayedComponents: [.date, .hourAndMinute]
            )
            .labelsHidden()
            .frame(width: 200)
            .focused($subscriptionDateIsFocused)
            .onSubmit {
                finishEditingSubscriptionDate()
            }

            Button {
                finishEditingSubscriptionDate()
            } label: {
                Image(systemName: "checkmark")
            }
            .buttonStyle(.borderless)
            .foregroundStyle(Color.accentColor)
            .accessibilityLabel("完成设置第一次订阅时间")
            .help("完成编辑")
        }
    }

    private func subscriptionDateSummary(_ date: Date) -> some View {
        HStack(spacing: 8) {
            Text(subscriptionDateText(date))
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)

            Button {
                beginEditingSubscriptionDate()
            } label: {
                Image(systemName: "pencil")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("编辑第一次订阅时间")
            .help("编辑第一次订阅时间")

            Button {
                finishEditingSubscriptionDate()
                updateFirstSubscriptionDate(nil)
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .accessibilityLabel("清除第一次订阅时间")
            .help("清除第一次订阅时间")
        }
    }

    private func beginEditingSubscriptionDate() {
        isEditingSubscriptionDate = true
        Task { @MainActor in
            await Task.yield()
            subscriptionDateIsFocused = true
        }
    }

    private func finishEditingSubscriptionDate() {
        subscriptionDateIsFocused = false
        isEditingSubscriptionDate = false
    }

    private var firstSubscriptionDate: Date? {
        guard firstSubscriptionTimestamp.isFinite, firstSubscriptionTimestamp > 0 else {
            return nil
        }
        return Date(timeIntervalSince1970: firstSubscriptionTimestamp)
    }

    private var firstSubscriptionDateBinding: Binding<Date> {
        Binding(
            get: { firstSubscriptionDate ?? .now },
            set: { updateFirstSubscriptionDate($0) }
        )
    }

    private var subscriptionCycleDetail: String {
        guard let firstSubscriptionDate else {
            return "设置后按该时刻逐月汇总 Token 用量"
        }
        guard let cycle = SubscriptionCycleCalculator.cycle(
            containing: .now,
            firstSubscribedAt: firstSubscriptionDate,
            calendar: .current
        ) else {
            return "第一次订阅时间不能晚于当前时间"
        }
        return "本周期：\(subscriptionDateText(cycle.start)) 至 \(subscriptionDateText(cycle.end))"
    }

    private func subscriptionDateText(_ date: Date) -> String {
        date.formatted(date: .numeric, time: .shortened)
    }

    private func updateFirstSubscriptionDate(_ date: Date?) {
        let calendar = Calendar.current
        let normalizedDate = date.flatMap {
            calendar.date(from: calendar.dateComponents(
                [.year, .month, .day, .hour, .minute],
                from: $0
            ))
        }
        firstSubscriptionTimestamp = normalizedDate?.timeIntervalSince1970 ?? 0
        Task { await store.subscriptionPreferenceDidChange() }
    }

    private var softwareUpdateSettings: some View {
        settingsSection("软件更新") {
            VStack(spacing: 0) {
                preferenceRow("当前版本", detail: updateStatusDetail) {
                    Label(updateStatusText, systemImage: updateStatusSymbol)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(updateStatusColor)
                }
                settingsDivider
                preferenceRow("自动检查更新", detail: "启动后自动检查 GitHub 最新正式版") {
                    Toggle("", isOn: automaticallyChecksForUpdatesBinding)
                        .labelsHidden()
                        .toggleStyle(.switch)
                }
                settingsDivider
                preferenceRow("自动下载更新", detail: "发现新版本后在后台下载并校验 DMG") {
                    Toggle("", isOn: automaticallyDownloadsUpdatesBinding)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .disabled(!updateService.automaticallyChecksForUpdates)
                }
                settingsDivider
                settingsRow {
                    settingLabel("手动更新", detail: "立即检查，或前往 Releases 自行下载")
                } control: {
                    HStack(spacing: 8) {
                        Button("手动下载") {
                            updateService.openReleasePage()
                        }
                        .buttonStyle(.bordered)

                        updateActionButton
                    }
                }
            }
            .padding(.horizontal, Layout.cardHorizontalPadding)
            .settingsCard()
        }
    }

    @ViewBuilder
    private var updateActionButton: some View {
        switch updateService.state {
        case .checking:
            Button(action: {}) {
                ProgressView()
                    .controlSize(.small)
            }
            .buttonStyle(.borderedProminent)
            .disabled(true)
        case .available:
            Button("下载更新") {
                Task { await updateService.updateNow() }
            }
            .buttonStyle(.borderedProminent)
        case .downloading:
            Button(action: {}) {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                    Text("下载中")
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(true)
        case .ready:
            Button("打开安装包") {
                Task { await updateService.updateNow() }
            }
            .buttonStyle(.borderedProminent)
        case .idle, .upToDate, .failed:
            Button("检查更新") {
                Task { await updateService.checkForUpdates() }
            }
            .buttonStyle(.borderedProminent)
        }
    }

    private var automaticallyChecksForUpdatesBinding: Binding<Bool> {
        Binding(
            get: { updateService.automaticallyChecksForUpdates },
            set: { updateService.setAutomaticallyChecksForUpdates($0) }
        )
    }

    private var automaticallyDownloadsUpdatesBinding: Binding<Bool> {
        Binding(
            get: { updateService.automaticallyDownloadsUpdates },
            set: { updateService.setAutomaticallyDownloadsUpdates($0) }
        )
    }

    private var updateStatusText: String {
        switch updateService.state {
        case .idle: "v\(updateService.currentVersion)"
        case .checking: "正在检查"
        case .upToDate: "v\(updateService.currentVersion) · 最新"
        case .available(let release): "v\(release.version) 可用"
        case .downloading(let release): "正在下载 v\(release.version)"
        case .ready(let release, _): "v\(release.version) 已下载"
        case .failed: "检查失败"
        }
    }

    private var updateStatusDetail: String {
        switch updateService.state {
        case .idle: "尚未检查更新"
        case .checking: "正在连接 GitHub Releases"
        case .upToDate(let checkedAt): "最近检查：\(checkedAt.formatted(date: .omitted, time: .shortened))"
        case .available: "可自动下载更新，或前往 Releases 手动下载"
        case .downloading: "下载完成后会校验安装包完整性"
        case .ready: "打开 DMG 后将 AgentVista 拖入“应用程序”"
        case .failed(let message): message
        }
    }

    private var updateStatusSymbol: String {
        switch updateService.state {
        case .available, .ready: "arrow.down.circle.fill"
        case .failed: "exclamationmark.triangle.fill"
        case .upToDate: "checkmark.circle.fill"
        case .idle, .checking, .downloading: "arrow.triangle.2.circlepath"
        }
    }

    private var updateStatusColor: Color {
        switch updateService.state {
        case .available, .ready: Color.accentColor
        case .failed: .orange
        case .upToDate: .green
        case .idle, .checking, .downloading: .secondary
        }
    }

    private var automaticRefreshBinding: Binding<Bool> {
        Binding(
            get: { automaticRefreshEnabled },
            set: { isEnabled in
                automaticRefreshEnabled = isEnabled
                store.setAutomaticRefreshEnabled(isEnabled)
            }
        )
    }

    private var privacyNotice: some View {
        Label {
            VStack(alignment: .leading, spacing: 4) {
                Text("用量统计只读取本机记录，数据保存在本机。GLM 和 DeepSeek 用量来自 ZCode、DeepSeek CLI 或 PI。")
                Text("Antigravity 用量来自本机会话。启用联网查询后，agy CLI 会查询额度和可用模型。")
                Text("GLM 额度和 DeepSeek 余额按需通过各自的 API 查询。密钥仅保存在本机，查询不上传用量或会话。")
                Text("仅在打开「输入 / 输出」时读取节点正文。正文只在内存中保留，不入库、不写日志、不上传。")
            }
            .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "lock.shield")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 4)
    }

    private var menuBarConfiguration: MenuBarLabelConfiguration {
        MenuBarLabelConfiguration(
            showsLivePreview: showsLivePreview,
            quotaDisplay: QuotaDisplayPreference(rawValue: quotaDisplayRaw) ?? .remaining,
            quotaScope: menuBarQuotas,
            showsResetCountdown: showsResetCountdown
        )
    }

    @ViewBuilder
    private var statusBarPreviewContent: some View {
        if summaryPlacementRaw == SummaryPlacementPreference.notch.rawValue {
            NotchSummaryView(
                presentation: statusItemPresentation,
                quotaDisplay: QuotaDisplayPreference(rawValue: quotaDisplayRaw) ?? .remaining,
                theme: StatusItemTheme.resolve(appearance: previewAppearance)
            )
            .allowsHitTesting(false)
        } else {
            Image(nsImage: StatusItemRenderer(theme: .resolve(appearance: previewAppearance)).render(
                statusItemPresentation,
                appearance: previewAppearance
            ))
            .interpolation(.high)
            .accessibilityLabel("AgentVista 状态栏预览")
            .accessibilityValue(statusItemPresentation.label)
        }
    }

    private var statusItemPresentation: StatusItemPresentation {
        StatusItemPresentation(
            snapshot: store.snapshot,
            configuration: menuBarConfiguration
        )
    }

    private var previewAppearance: NSAppearance {
        NSAppearance(named: colorScheme == .dark ? .darkAqua : .aqua)!
    }

    private func settingLabel(_ title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.body)
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func preferenceRow<Control: View>(
        _ title: String,
        detail: String,
        @ViewBuilder control: () -> Control
    ) -> some View {
        settingsRow {
            settingLabel(title, detail: detail)
        } control: {
            control()
        }
    }

    private func settingsSection<Content: View>(
        _ title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: settingsSectionIcon(for: title))
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .padding(.leading, 4)

            content()
        }
    }

    private func settingsSectionIcon(for title: String) -> String {
        switch title {
        case "外观": "circle.lefthalf.filled"
        case "看板": "rectangle.3.group"
        case "套餐与额度": "creditcard"
        case "状态栏与刘海": "menubar.rectangle"
        case "数据与刷新": "externaldrive.badge.timemachine"
        case "数据维护": "arrow.triangle.2.circlepath"
        case "软件更新": "arrow.triangle.2.circlepath"
        case "订阅周期": "calendar.badge.clock"
        default: "gearshape"
        }
    }

    private var settingsDivider: some View {
        Divider()
            .accessibilityHidden(true)
    }

    private func segmentedGroup<Content: View>(
        @ViewBuilder content: () -> Content
    ) -> some View {
        HStack(spacing: 2) {
            content()
        }
        .padding(2)
        .background(AgentVistaTheme.dashboardControlBackground, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    private func selectionSegment(
        _ title: String,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.callout)
                .frame(maxWidth: .infinity, minHeight: 20)
                .foregroundStyle(isSelected ? AgentVistaTheme.selectionText : AgentVistaTheme.dashboardMutedText)
                .contentShape(Rectangle())
        }
        .buttonStyle(AgentVistaControlStyle())
        .background {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(isSelected ? AgentVistaTheme.selectionSurface : Color.clear)
        }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func settingsRow<Leading: View, Control: View>(
        @ViewBuilder label: () -> Leading,
        @ViewBuilder control: () -> Control
    ) -> some View {
        HStack(alignment: .center, spacing: Layout.columnSpacing) {
            label()
                .frame(maxWidth: .infinity, alignment: .leading)

            Spacer(minLength: 0)

            control()
                .frame(width: Layout.controlWidth, alignment: .trailing)
        }
        .padding(.vertical, 8)
        .frame(minHeight: Layout.rowHeight)
    }

    private func sourceStatus(_ title: String, health: SourceHealth?, detail: String) -> some View {
        HStack(spacing: 6) {
            Text(title).font(.callout)
            healthLabel(health)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .help(detail)
    }

    private func healthLabel(_ health: SourceHealth?) -> some View {
        Label(healthText(health), systemImage: healthSymbol(health))
            .font(.caption.weight(.medium))
            .foregroundStyle(healthColor(health))
    }

    private var lastRefreshText: String {
        guard let date = store.sourceSummary?.lastSuccessfulRefresh else { return "尚未成功刷新" }
        return date.formatted(date: .abbreviated, time: .standard)
    }

    private func healthText(_ health: SourceHealth?) -> String {
        switch health {
        case .connected: "已连接"
        case .installed: "已安装"
        case .queryFailed: "查询失败"
        case .missing: "未检测到"
        case .degraded: "部分不可用"
        case .unsupported: "格式不兼容"
        case nil: "正在检测"
        }
    }

    private func healthSymbol(_ health: SourceHealth?) -> String {
        switch health {
        case .connected: "checkmark.circle.fill"
        case .installed: "terminal"
        case .queryFailed: "exclamationmark.triangle.fill"
        case .missing, nil: "minus.circle"
        case .degraded: "exclamationmark.triangle.fill"
        case .unsupported: "xmark.octagon.fill"
        }
    }

    private func healthColor(_ health: SourceHealth?) -> Color {
        switch health {
        case .connected: .green
        case .installed: AgentVistaTheme.dashboardAccent
        case .queryFailed: .orange
        case .missing, nil: .secondary
        case .degraded: .orange
        case .unsupported: .red
        }
    }
}

private extension View {
    func settingsCard() -> some View {
        agentVistaGlassSurface(
            cornerRadius: 12,
            shadowOpacity: 0.54
        )
    }
}
