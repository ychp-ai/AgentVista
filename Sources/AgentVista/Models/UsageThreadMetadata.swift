struct UsageThreadMetadata: Equatable, Sendable {
    var displayTitlesByThreadID: [String: String] = [:]
    var parentThreadIDsByChildThreadID: [String: String] = [:]
    var childThreadRelationsByChildThreadID: [String: ChildThreadRelation] = [:]
    var workspaceConfigurationIDsByThreadID: [String: String] = [:]

    mutating func merge(_ other: UsageThreadMetadata) {
        displayTitlesByThreadID.merge(other.displayTitlesByThreadID) { _, new in new }
        parentThreadIDsByChildThreadID.merge(other.parentThreadIDsByChildThreadID) { _, new in new }
        childThreadRelationsByChildThreadID.merge(other.childThreadRelationsByChildThreadID) { _, new in new }
        workspaceConfigurationIDsByThreadID.merge(other.workspaceConfigurationIDsByThreadID) { _, new in new }
    }
}

struct ChildThreadRelation: Equatable, Sendable {
    let parentThreadID: String
    let childCreatedAtMilliseconds: Int64
}
