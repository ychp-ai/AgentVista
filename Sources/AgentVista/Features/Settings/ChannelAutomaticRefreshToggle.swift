import SwiftUI

struct ChannelAutomaticRefreshToggle: View {
    let service: SubscriptionService
    let available: Bool
    @AppStorage private var selected: Bool

    init(service: SubscriptionService, available: Bool) {
        self.service = service
        self.available = available
        _selected = AppStorage(wrappedValue: true, AppPreferenceKeys.automaticRefresh(service))
    }

    var body: some View {
        Toggle("自动刷新", isOn: available ? $selected : .constant(false))
            .toggleStyle(.checkbox)
            .disabled(!available)
            .accessibilityLabel("\(service.title) 自动刷新")
            .help(available ? "关闭后，启动和手动刷新时仍会读取此渠道" : "需开启全局自动刷新和本渠道的数据来源")
    }
}
