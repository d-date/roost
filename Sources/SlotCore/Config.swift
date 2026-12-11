public struct Config: Sendable, Equatable {
    public var slotCount: Int
    public var gcMaxAgeDays: Int
    public var maxTotalGiB: Int
    public var routedCommands: [String]

    public static let defaults: Config = Config(
        slotCount: 3,
        gcMaxAgeDays: 14,
        maxTotalGiB: 60,
        routedCommands: ["xcodebuild", "swift build", "swift test"]
    )

    public init(slotCount: Int, gcMaxAgeDays: Int, maxTotalGiB: Int, routedCommands: [String]) {
        self.slotCount = slotCount
        self.gcMaxAgeDays = gcMaxAgeDays
        self.maxTotalGiB = maxTotalGiB
        self.routedCommands = routedCommands
    }
}
