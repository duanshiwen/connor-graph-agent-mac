import Foundation

public enum ProductOSRegistryEntryStatus: String, Codable, Sendable, Equatable, CaseIterable {
    case draft
    case enabled
    case disabled
    case needsReview
    case deprecated
}

public enum ProductOSSourceKind: String, Codable, Sendable, Equatable, CaseIterable {
    case localFilesystem
    // Decode old registry files without exposing a connector.
    case retiredConnector = "mcp"
    case restAPI
    case database
    case browser
    case sidecar
}

public enum ProductOSCredentialRequirement: String, Codable, Sendable, Equatable, CaseIterable {
    case none
    case bearerToken
    case basic
    case apiKeyHeader
    case apiKeyQuery
    case oauth
    case multiHeader
}

public struct ProductOSSourceDefinition: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var displayName: String
    public var kind: ProductOSSourceKind
    public var status: ProductOSRegistryEntryStatus
    public var endpoint: String?
    public var credentialRequirement: ProductOSCredentialRequirement
    public var allowedCapabilities: [AgentPermissionCapability]
    public var graphIngestionEnabled: Bool
    public var graphWritePolicy: AgentPermissionMode
    public var tags: [String]
    public var notes: String
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: String,
        displayName: String,
        kind: ProductOSSourceKind,
        status: ProductOSRegistryEntryStatus = .draft,
        endpoint: String? = nil,
        credentialRequirement: ProductOSCredentialRequirement = .none,
        allowedCapabilities: [AgentPermissionCapability] = [.readSession],
        graphIngestionEnabled: Bool = false,
        graphWritePolicy: AgentPermissionMode = .readOnly,
        tags: [String] = [],
        notes: String = "",
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.displayName = displayName
        self.kind = kind
        self.status = status
        self.endpoint = endpoint
        self.credentialRequirement = credentialRequirement
        self.allowedCapabilities = allowedCapabilities
        self.graphIngestionEnabled = graphIngestionEnabled
        self.graphWritePolicy = graphWritePolicy
        self.tags = tags
        self.notes = notes
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}


public struct ProductOSRegistrySnapshot: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var sources: [ProductOSSourceDefinition]
    public var updatedAt: Date

    public init(
        schemaVersion: Int = 1,
        sources: [ProductOSSourceDefinition] = ProductOSSourceDefinition.defaults,
        updatedAt: Date = Date()
    ) {
        self.schemaVersion = schemaVersion
        self.sources = sources.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
        self.updatedAt = updatedAt
    }

    public static let `default` = ProductOSRegistrySnapshot()
}

public extension ProductOSSourceDefinition {
    static let defaults: [ProductOSSourceDefinition] = [
        ProductOSSourceDefinition(
            id: "local-filesystem",
            displayName: "Local Filesystem",
            kind: .localFilesystem,
            status: .enabled,
            credentialRequirement: .none,
            allowedCapabilities: [.readSession],
            graphIngestionEnabled: false,
            graphWritePolicy: .readOnly,
            tags: ["built-in", "local"],
            notes: "Built-in local read surface. Graph writes must still pass Connor admission."
        ),
    ]
}
