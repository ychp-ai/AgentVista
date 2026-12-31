import SwiftUI

struct CodexPlan: Identifiable, Sendable {
    enum Section: String, CaseIterable, Sendable {
        case personal = "个人"
        case work = "团队与企业"
        case academic = "教育与科研"

        var note: String {
            switch self {
            case .personal: "Pro 的周额度由 ChatGPT 与 Codex 共享，不设 5 小时上限。"
            case .work: "Business 按每席每月计价，年付价格已折算为月均费用。"
            case .academic: "按本机记录区分教育和科研账号，具体权益以机构授权为准。"
            }
        }
    }

    let kind: PlanKind
    let section: Section
    let price: String
    let summary: String
    var id: PlanKind { kind }
    var name: String { kind.displayName }
}

enum CodexPlanCatalog {
    static let plans: [CodexPlan] = [
        .init(kind: .free, section: .personal, price: "$0/月",
              summary: "桌面端可用 GPT-6 Luna 标准速度，分批开放"),
        .init(kind: .go, section: .personal, price: "$8/月",
              summary: "适合轻量编码任务，桌面端分批开放 GPT-6 Luna"),
        .init(kind: .plus, section: .personal, price: "$20/月",
              summary: "支持 CLI、IDE 和云端任务，共享额度受 5 小时和每周上限约束"),
        .init(kind: .proLite, section: .personal, price: "$100/月",
              summary: "Pro 入门档，不含 Ultrafast"),
        .init(kind: .pro20x, section: .personal, price: "$200/月",
              summary: "周额度高于 Pro 100，GPT-6.2 Sol 可用 Ultrafast"),
        .init(kind: .proMax, section: .personal, price: "$500/月",
              summary: "Pro 最高周额度，最多 4 款模型可用 Ultrafast"),
        .init(kind: .businessStandard, section: .work, price: "年付 $20 · 月付 $25",
              summary: "ChatGPT 与 Codex 共享 5 小时额度和周额度"),
        .init(kind: .businessPremium, section: .work, price: "年付 $100 · 月付 $125",
              summary: "共享周额度高于 Standard，不设 5 小时上限"),
        .init(kind: .businessUsage, section: .work, price: "按用量结算",
              summary: "用量和费用可在工作区账单中查看"),
        .init(kind: .enterprise, section: .work, price: "联系销售",
              summary: "支持企业级安全、权限管理与用量分析"),
        .init(kind: .enterpriseAutomation, section: .work, price: "按合同结算",
              summary: "企业自动化任务，具体用量规则由工作区提供"),
        .init(kind: .enterpriseUsage, section: .work, price: "按用量结算",
              summary: "企业按用量计费，具体单价以组织合同为准"),
        .init(kind: .edu, section: .academic, price: "联系销售",
              summary: "面向高校的教育工作区"),
        .init(kind: .eduPlus, section: .academic, price: "机构授权",
              summary: "教育工作区的 Plus 档位"),
        .init(kind: .eduPro, section: .academic, price: "机构授权",
              summary: "教育工作区的 Pro 档位"),
        .init(kind: .research, section: .academic, price: "科研授权",
              summary: "学术研究人员账号"),
        .init(kind: .researchPlus, section: .academic, price: "科研授权",
              summary: "学术研究人员 Plus 账号")
    ]

    static func isCurrent(_ plan: CodexPlan, currentPlanName: String?) -> Bool {
        guard let currentPlanName else { return false }
        return plan.name.caseInsensitiveCompare(currentPlanName) == .orderedSame
    }

    static func section(for currentPlanName: String?) -> CodexPlan.Section {
        plans.first { isCurrent($0, currentPlanName: currentPlanName) }?.section ?? .personal
    }
}

struct CodexPlanList: View {
    let currentPlanName: String?
    @State private var section: CodexPlan.Section

    init(currentPlanName: String?) {
        self.currentPlanName = currentPlanName
        _section = State(initialValue: CodexPlanCatalog.section(for: currentPlanName))
    }

    var body: some View {
        let plans = CodexPlanCatalog.plans.filter { $0.section == section }
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                SubscriptionServiceIcon(service: .codex)
                Text("Codex 套餐").font(.headline)
                Spacer()
                Text("美元参考价").font(.caption).foregroundStyle(.secondary)
            }
            Picker("套餐类型", selection: $section) {
                ForEach(CodexPlan.Section.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            AgentVistaScrollView {
                VStack(spacing: 0) {
                    ForEach(plans) { plan in
                        if plan.id != plans.first?.id { Divider() }
                        row(plan)
                    }
                }
            }
            .frame(height: CGFloat(plans.count) * 60)
            Text(section.note)
                .font(.caption)
                .foregroundStyle(AgentVistaTheme.dashboardMutedText)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 16) {
                Link("官方套餐与价格 ↗", destination: URL(string: "https://learn.chatgpt.com/docs/pricing#pricing-options")!)
                if section == .personal {
                    Link("Pro 档位对比 ↗", destination: URL(string: "https://help.openai.com/en/articles/9793128-about-chatgpt-pro-tiers")!)
                } else if section == .work {
                    Link("Business 席位与计费 ↗", destination: URL(string: "https://help.openai.com/en/articles/8792536-managing-billing-and-seats-in-chatgpt-business")!)
                }
            }
            .font(.caption)
            .foregroundStyle(AgentVistaTheme.dashboardAccent)
        }
        .padding(16)
        .frame(width: 464)
        .background { AgentVistaBackdrop() }
    }

    private func row(_ plan: CodexPlan) -> some View {
        let current = CodexPlanCatalog.isCurrent(plan, currentPlanName: currentPlanName)
        let accent = AgentVistaTheme.isInk ? AgentVistaTheme.cinnabar : AgentVistaTheme.dashboardAccent
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(plan.name)
                    .font(AgentVistaTheme.headingFont(size: 14))
                    .foregroundStyle(current ? accent : AgentVistaTheme.dashboardPrimaryText)
                if current {
                    Label("当前套餐", systemImage: "checkmark.circle.fill")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(accent)
                }
                Spacer(minLength: 4)
                Text(plan.price).font(.callout.weight(.medium)).monospacedDigit()
            }
            Text(plan.summary)
                .font(.caption)
                .foregroundStyle(AgentVistaTheme.dashboardMutedText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 3)
        .frame(minHeight: 59)
    }
}
