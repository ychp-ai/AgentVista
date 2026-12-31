import Foundation
import SwiftUI

@MainActor
final class AccountCredentialEditorModel: ObservableObject, Identifiable {
    let id = UUID()

    var service: AccountService { store.service }
    @Published var region: GLMRegion
    @Published var key: String
    @Published var isTesting = false
    @Published var testResult: TestResult?

    let hasExistingCredential: Bool
    private let store: AccountCredentialStore

    enum TestResult: Equatable {
        case connected(String)
        case saveFailed
        case failed
    }

    init(store: AccountCredentialStore) {
        self.store = store
        let existing = store.load()
        hasExistingCredential = existing != nil
        region = existing?.region ?? .china
        key = existing?.key ?? ""
    }

    var trimmedKey: String { key.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// An empty field removes the stored key; anything else must look like a key.
    var canSave: Bool { trimmedKey.isEmpty || AccountCredential.isValidKey(trimmedKey) }

    var isValidForKey: Bool { AccountCredential.isValidKey(trimmedKey) }

    func test() async {
        guard isValidForKey else {
            testResult = .failed
            return
        }
        isTesting = true
        defer { isTesting = false }
        let credential = AccountCredential(region: service == .glm ? region : nil, key: trimmedKey)
        switch service {
        case .glm:
            let quotas = await GLMQuotaReader.fetch(region: region, key: credential.key, observedAt: Date(), calendar: .current)
            testResult = quotas.map { values in
                let limits = values.isEmpty ? "没有可用额度" : values.map(\.remainingLabel).joined(separator: " · ")
                return .connected([values.glmPlan(at: .now)?.rawValue, limits].compactMap { $0 }.joined(separator: " · "))
            } ?? .failed
        case .deepSeek:
            let balance = await DeepSeekBalance.fetch(credential, at: Date())
            testResult = balance.map { .connected("可用余额 \($0.formatted) · \($0.detail)") } ?? .failed
        }
    }

    func save() throws {
        let trimmed = trimmedKey
        try store.save(trimmed.isEmpty ? nil : AccountCredential(region: service == .glm ? region : nil, key: trimmed))
    }

    func remove() throws {
        try store.save(nil)
    }
}

struct AccountCredentialEditorView: View {
    @ObservedObject var model: AccountCredentialEditorModel
    let onSaved: () async -> Void
    @Environment(\.dismiss) var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 6) {
                SubscriptionServiceIcon(service: SubscriptionService(account: model.service))
                Text("\(model.service.title) API Key")
                    .font(AgentVistaTheme.headingFont(size: 15))
            }
            Text(model.service == .glm
                 ? "密钥仅限本机当前用户读取，用于向所选智谱端点查询额度。留空保存即可移除。"
                 : "密钥仅限本机当前用户读取，用于向 api.deepseek.com 查询余额。留空保存即可移除。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if model.service == .glm {
                Picker("区域", selection: $model.region) {
                    ForEach(GLMRegion.allCases) { region in
                        Text(region.displayName).tag(region)
                    }
                }
                .frame(maxWidth: 320)
                .disabled(model.isTesting)
                .onChange(of: model.region) { model.testResult = nil }
            }
            SecureField("API Key", text: $model.key)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 320)
                .accessibilityLabel("\(model.service.title) API Key")
                .disabled(model.isTesting)
                .onChange(of: model.key) { model.testResult = nil }

            HStack(spacing: 8) {
                Button("测试连接") {
                    Task { await model.test() }
                }
                .disabled(model.isTesting || !model.isValidForKey)
                if model.isTesting {
                    ProgressView().controlSize(.small)
                }
                Spacer()
                Button("移除") {
                    do {
                        try model.remove()
                        dismiss()
                        Task { await onSaved() }
                    } catch {
                        model.testResult = .saveFailed
                    }
                }
                .disabled(model.isTesting || !model.hasExistingCredential)
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("保存") {
                    do {
                        try model.save()
                        dismiss()
                        Task { await onSaved() }
                    } catch {
                        model.testResult = .saveFailed
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(model.isTesting || !model.canSave)
            }

            if let result = model.testResult {
                switch result {
                case .connected(let message):
                    Label("连接成功，" + message, systemImage: "checkmark.circle")
                        .foregroundStyle(.green)
                case .saveFailed:
                    Label("密钥保存失败，请检查本机文件权限", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                case .failed:
                    Label(model.isValidForKey ? "连接失败，请检查密钥和网络" : "Key 格式无效", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
            }
        }
        .padding(20)
        .frame(width: 480)
        .background { AgentVistaBackdrop() }
    }
}
