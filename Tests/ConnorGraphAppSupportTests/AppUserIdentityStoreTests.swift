import Foundation
import Combine
import Testing
import ConnorGraphAppSupport

@Suite("App User Identity Store Tests")
struct AppUserIdentityStoreTests {
    @Test @MainActor func networkRecoveryRestoresSavedSessionAutomatically() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ConnorIdentityRecovery-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let credentials = AppConnorAccountCredentialStore(store: LocalEncryptedCredentialStore(rootDirectory: root))
        try credentials.saveTokens(.init(accessToken: "valid-access", refreshToken: "valid-refresh"))
        let available = CurrentValueSubject<Bool, Never>(false)
        let suite = "ConnorIdentityRecovery-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AppUserIdentityStore(baseURL: URL(string: "http://127.0.0.1:1/")!, credentials: credentials,
            transport: IdentityTestTransport(currentUserFailureCount: 1),
            networkIsAvailable: { available.value }, syncAvailability: available.eraseToAnyPublisher(), syncDefaults: defaults)
        await store.restoreSession()
        #expect(store.currentUser == nil)
        #expect(store.hasStoredSession)
        available.send(true)
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while store.currentUser == nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        #expect(store.currentUser?.username == "shiwen")
        await store.logout()
    }
    @Test @MainActor func deviceSyncIsOptInAndWaitsForLogin() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ConnorIdentityPreference-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "ConnorIdentitySyncPreferenceTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = AppUserIdentityStore(
            baseURL: URL(string: "https://backend.example")!,
            credentials: AppConnorAccountCredentialStore(store: LocalEncryptedCredentialStore(rootDirectory: root)),
            transport: IdentityTestTransport(),
            syncDefaults: defaults
        )

        #expect(!store.isDeviceSyncEnabled)
        #expect(store.deviceSyncStatus == .disabled)

        store.setDeviceSyncEnabled(true)
        #expect(store.isDeviceSyncEnabled)
        #expect(store.deviceSyncStatus == .waitingForLogin)
        #expect(defaults.bool(forKey: "ConnorDeviceSyncEnabled"))

        store.setDeviceSyncEnabled(false)
        #expect(store.deviceSyncStatus == .disabled)
    }

    @Test func remoteIdentityUsesNicknameThenUsernameAsDisplayName() {
        let date = Date(timeIntervalSince1970: 0)
        let named = ConnorRemoteUserIdentity(id: 1, username: "shiwen", nickname: "诗闻", email: "s@example.com", avatarURL: nil, role: "user", createdAt: date, updatedAt: date)
        let unnamed = ConnorRemoteUserIdentity(id: 1, username: "shiwen", nickname: "  ", email: "s@example.com", avatarURL: nil, role: "user", createdAt: date, updatedAt: date)

        #expect(named.displayName == "诗闻")
        #expect(unnamed.displayName == "shiwen")
    }

    @Test func remoteIdentityDecodesBackendAvatarUrl() throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let user = try decoder.decode(
            ConnorRemoteUserIdentity.self,
            from: Data(#"{"id":1,"username":"shiwen","nickname":"诗闻","email":"s@example.com","avatarUrl":"https://cdn.example/avatar.png","role":"user","createdAt":"2026-07-13T04:00:00Z","updatedAt":"2026-07-13T04:00:00Z"}"#.utf8)
        )

        #expect(user.avatarURL == "https://cdn.example/avatar.png")
    }

    @Test func avatarUploadUsesAuthenticatedMultipartContract() async throws {
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("avatar-\(UUID().uuidString).png")
        try Data([0x89, 0x50, 0x4e, 0x47]).write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let transport = IdentityTestTransport()
        let client = ConnorBackendAPIClient(baseURL: URL(string: "https://backend.example")!, transport: transport)

        try await client.uploadAvatar(token: "avatar-token", fileURL: fileURL)

        let request = try #require(await transport.lastRequest(pathSuffix: "/users/auth/avatar"))
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer avatar-token")
        #expect(request.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("multipart/form-data; boundary=ConnorAvatar-") == true)
        let body = try #require(request.httpBody)
        let text = String(decoding: body, as: UTF8.self)
        #expect(text.contains("name=\"avatar\""))
        #expect(text.contains("Content-Type: image/png"))
    }

    @Test @MainActor func avatarUploadRefreshesPublishedUserIdentity() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ConnorAvatarRefreshTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let credentials = AppConnorAccountCredentialStore(store: LocalEncryptedCredentialStore(rootDirectory: root))
        try credentials.saveTokens(.init(accessToken: "valid-access", refreshToken: "valid-refresh"))
        let transport = IdentityTestTransport()
        let store = AppUserIdentityStore(
            baseURL: URL(string: "https://backend.example")!,
            credentials: credentials,
            transport: transport
        )
        await store.restoreSession()
        #expect(store.currentUser?.avatarURL == nil)

        let fileURL = root.appendingPathComponent("avatar.png")
        try Data([0x89, 0x50, 0x4e, 0x47]).write(to: fileURL)
        await store.uploadAvatar(fileURL: fileURL)

        #expect(store.errorMessage == nil)
        #expect(store.currentUser?.avatarURL == "https://cdn.example/avatar.png")
        #expect(store.avatarRevision == 1)
        #expect(await transport.avatarUploadRequestCount == 1)
        #expect(await transport.requestCount(pathSuffix: "/users/auth/me") == 2)
    }

    @Test func accountCredentialStoreEncryptsAndDeletesTokenPair() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ConnorIdentityCredentialTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AppConnorAccountCredentialStore(store: LocalEncryptedCredentialStore(rootDirectory: root))
        let tokens = ConnorAuthenticationTokens(accessToken: "private-access-token", refreshToken: "private-refresh-token")

        try store.saveTokens(tokens)
        #expect(try store.tokens() == tokens)

        let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        let contents = try files.filter { $0.pathExtension == "json" }.map { try String(contentsOf: $0, encoding: .utf8) }.joined()
        #expect(!contents.contains("private-access-token"))
        #expect(!contents.contains("private-refresh-token"))

        try store.clearTokens()
        #expect(try store.tokens() == nil)
    }

    @Test @MainActor func restoreRefreshesLibrariesAndCoalescesConcurrentTokenRefresh() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ConnorIdentityRestoreTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let credentials = AppConnorAccountCredentialStore(store: LocalEncryptedCredentialStore(rootDirectory: root))
        try credentials.saveTokens(.init(accessToken: "expired-access", refreshToken: "valid-refresh"))
        let transport = IdentityTestTransport()
        let store = AppUserIdentityStore(baseURL: URL(string: "https://backend.example")!, credentials: credentials, transport: transport)

        await store.restoreSession()

        #expect(store.currentUser?.username == "shiwen")
        #expect(store.ownedKnowledgeBases.map(\.kbId) == ["owned-kb"])
        #expect(store.subscribedKnowledgeBases.map(\.knowledgeBase.kbId) == ["subscribed-kb"])
        #expect(try credentials.tokens() == .init(accessToken: "fresh-access", refreshToken: "fresh-refresh"))
        #expect(await transport.refreshRequestCount == 1)
        #expect(await transport.requestCount(pathSuffix: "/knowledge-bases") == 2)
        #expect(await transport.requestCount(pathSuffix: "/knowledge-bases/subscriptions") == 2)
    }

    @Test @MainActor func logoutClearsCredentialsAndLibraries() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ConnorIdentityLogoutTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let credentials = AppConnorAccountCredentialStore(store: LocalEncryptedCredentialStore(rootDirectory: root))
        try credentials.saveTokens(.init(accessToken: "expired-access", refreshToken: "valid-refresh"))
        let transport = IdentityTestTransport()
        let store = AppUserIdentityStore(baseURL: URL(string: "https://backend.example")!, credentials: credentials, transport: transport)
        await store.restoreSession()

        await store.logout()

        #expect(store.authenticationState == .signedOut)
        #expect(store.ownedKnowledgeBases.isEmpty)
        #expect(store.subscribedKnowledgeBases.isEmpty)
        #expect(try credentials.tokens() == nil)
        #expect(await transport.logoutRequestCount == 1)
    }

    @Test @MainActor func offlineLogoutKeepsTheLocalSessionAndSkipsTheRequest() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ConnorIdentityOfflineLogoutTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let credentials = AppConnorAccountCredentialStore(store: LocalEncryptedCredentialStore(rootDirectory: root))
        try credentials.saveTokens(.init(accessToken: "expired-access", refreshToken: "valid-refresh"))
        let transport = IdentityTestTransport()
        let store = AppUserIdentityStore(
            baseURL: URL(string: "https://backend.example")!,
            credentials: credentials,
            transport: transport,
            networkIsAvailable: { false }
        )
        await store.restoreSession()

        await store.logout()

        #expect(store.currentUser?.username == "shiwen")
        #expect(try credentials.tokens() != nil)
        #expect(store.errorMessage == "当前没有网络连接。")
        #expect(await transport.logoutRequestCount == 0)
    }

    @Test @MainActor func failedRestoreKeepsCredentialsAvailableForRetry() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ConnorIdentityRetryTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let credentials = AppConnorAccountCredentialStore(store: LocalEncryptedCredentialStore(rootDirectory: root))
        try credentials.saveTokens(.init(accessToken: "valid-access", refreshToken: "valid-refresh"))
        let transport = IdentityTestTransport(currentUserFailureCount: 1)
        let store = AppUserIdentityStore(baseURL: URL(string: "https://backend.example")!, credentials: credentials, transport: transport)

        await store.restoreSession()
        #expect(store.authenticationState == .signedOut)
        #expect(store.hasStoredSession)
        #expect(store.errorMessage != nil)

        await store.restoreSession()
        #expect(store.currentUser?.username == "shiwen")
        #expect(store.errorMessage == nil)
    }

    @Test @MainActor func accountDeletionRequiresServerAcknowledgementAndRetainsOfflineFiles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ConnorDeletion-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let credentials = AppConnorAccountCredentialStore(store: LocalEncryptedCredentialStore(rootDirectory: root))
        try credentials.saveTokens(.init(accessToken: "valid-access", refreshToken: "valid-refresh"))
        try credentials.saveSyncKey(Data(repeating: 7, count: 32), userID: "1")
        let localFile = root.appendingPathComponent("offline-note.txt")
        try Data("keep offline note".utf8).write(to: localFile)
        let transport = IdentityTestTransport()
        let store = AppUserIdentityStore(baseURL: URL(string: "https://backend.example")!, credentials: credentials, transport: transport)
        await store.restoreSession()
        let deleted = await store.deleteAccount(password: "current-password", confirmation: "DELETE")
        #expect(deleted)
        #expect(store.authenticationState == .signedOut)
        #expect(!store.isDeletingAccount)
        #expect(try credentials.tokens() == nil)
        #expect(try credentials.syncKey(userID: "1") == nil)
        #expect(try String(contentsOf: localFile, encoding: .utf8) == "keep offline note")
        let request = await transport.lastRequest(pathSuffix: "/users/auth/me")
        #expect(request?.httpMethod == "DELETE")
        let body = try #require(request?.httpBody)
        let fields = try #require(JSONSerialization.jsonObject(with: body) as? [String: String])
        #expect(fields == ["password": "current-password", "confirmation": "DELETE"])
        #expect(store.accountDeletionMessage?.contains("正在清理") == true)
    }

    @Test @MainActor func accountDeletionFailurePreservesTheSessionAndSyncKey() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ConnorDeletionFailure-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let credentials = AppConnorAccountCredentialStore(store: LocalEncryptedCredentialStore(rootDirectory: root))
        try credentials.saveTokens(.init(accessToken: "valid-access", refreshToken: "valid-refresh"))
        try credentials.saveSyncKey(Data(repeating: 7, count: 32), userID: "1")
        let transport = IdentityTestTransport(deletionFailureStatus: 403)
        let store = AppUserIdentityStore(baseURL: URL(string: "https://backend.example")!, credentials: credentials, transport: transport)
        await store.restoreSession()
        #expect(await store.deleteAccount(password: "wrong-password", confirmation: "DELETE") == false)
        #expect(store.currentUser?.id == 1)
        #expect(try credentials.tokens() != nil)
        #expect(try credentials.syncKey(userID: "1") != nil)
        #expect(store.accountDeletionMessage == nil)
        #expect(store.errorMessage != nil)
    }

    @Test @MainActor func unconfirmedOrOfflineAccountDeletionSendsNoDeleteRequest() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ConnorDeletionOffline-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let credentials = AppConnorAccountCredentialStore(store: LocalEncryptedCredentialStore(rootDirectory: root))
        try credentials.saveTokens(.init(accessToken: "valid-access", refreshToken: "valid-refresh"))
        let transport = IdentityTestTransport()
        var online = true
        let store = AppUserIdentityStore(baseURL: URL(string: "https://backend.example")!, credentials: credentials, transport: transport, networkIsAvailable: { online })
        await store.restoreSession()
        #expect(await store.deleteAccount(password: "password", confirmation: "delete") == false)
        online = false
        #expect(await store.deleteAccount(password: "password", confirmation: "DELETE") == false)
        #expect(store.currentUser?.id == 1)
        #expect(try credentials.tokens() != nil)
        let requests = await transport.deleteRequestCount
        #expect(requests == 0)
    }

}

private actor IdentityTestTransport: ConnorBackendHTTPTransport {
    private var requests: [URLRequest] = []
    private var currentUserFailureCount: Int
    private var avatarUploaded = false
    private let deletionFailureStatus: Int?
    var deleteRequestCount: Int { requests.filter { $0.httpMethod == "DELETE" }.count }

    init(currentUserFailureCount: Int = 0, deletionFailureStatus: Int? = nil) {
        self.currentUserFailureCount = currentUserFailureCount
        self.deletionFailureStatus = deletionFailureStatus
    }

    var refreshRequestCount: Int { requests.filter { $0.url?.path.hasSuffix("/users/public/refresh") == true }.count }
    var logoutRequestCount: Int { requests.filter { $0.url?.path.hasSuffix("/users/auth/logout") == true }.count }
    var avatarUploadRequestCount: Int { requests.filter { $0.url?.path.hasSuffix("/users/auth/avatar") == true }.count }

    func requestCount(pathSuffix: String) -> Int {
        requests.filter { $0.url?.path.hasSuffix(pathSuffix) == true }.count
    }

    func lastRequest(pathSuffix: String) -> URLRequest? {
        requests.last { $0.url?.path.hasSuffix(pathSuffix) == true }
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request)
        let path = request.url?.path ?? ""
        if request.httpMethod == "DELETE", path.hasSuffix("/users/auth/me") {
            if let status = deletionFailureStatus { return response(request, status: status, json: #"{"code":403,"msg":"password incorrect"}"#) }
            return response(request, status: 200, json: #"{"code":0,"data":{"status":"deleted","storageCleanupPending":true}}"#)
        }
        let bearer = request.value(forHTTPHeaderField: "Authorization")
        switch path {
        case let value where value.hasSuffix("/users/auth/avatar"):
            avatarUploaded = true
            return response(request, status: 200, json: #"{"code":0,"data":{"objectName":"avatars/1/avatar.png"}}"#)
        case let value where value.hasSuffix("/users/auth/me"):
            if currentUserFailureCount > 0 {
                currentUserFailureCount -= 1
                throw URLError(.networkConnectionLost)
            }
            return response(request, status: 200, json: avatarUploaded ? Self.userWithAvatarEnvelope : Self.userEnvelope)
        case let value where value.hasSuffix("/users/public/refresh"):
            return response(request, status: 200, json: Self.authEnvelope)
        case let value where value.hasSuffix("/knowledge-bases/subscriptions"):
            if bearer == "Bearer expired-access" { return response(request, status: 401, json: Self.errorEnvelope) }
            return response(request, status: 200, json: Self.subscriptionsEnvelope)
        case let value where value.hasSuffix("/knowledge-bases"):
            if bearer == "Bearer expired-access" { return response(request, status: 401, json: Self.errorEnvelope) }
            return response(request, status: 200, json: Self.ownedEnvelope)
        case let value where value.hasSuffix("/users/auth/logout"):
            return response(request, status: 200, json: #"{"code":0,"msg":"ok"}"#)
        default:
            return response(request, status: 404, json: Self.errorEnvelope)
        }
    }

    private func response(_ request: URLRequest, status: Int, json: String) -> (Data, URLResponse) {
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        return (Data(json.utf8), response)
    }

    private static let userJSON = #"{"id":1,"username":"shiwen","nickname":"诗闻","email":"s@example.com","role":"user","createdAt":"2026-07-13T04:00:00Z","updatedAt":"2026-07-13T04:00:00Z"}"#
    private static let userWithAvatarJSON = #"{"id":1,"username":"shiwen","nickname":"诗闻","email":"s@example.com","avatarUrl":"https://cdn.example/avatar.png","role":"user","createdAt":"2026-07-13T04:00:00Z","updatedAt":"2026-08-03T10:00:00Z"}"#
    private static let userEnvelope = #"{"code":0,"data":\#(userJSON)}"#
    private static let userWithAvatarEnvelope = #"{"code":0,"data":\#(userWithAvatarJSON)}"#
    private static let authEnvelope = #"{"code":0,"data":{"user":\#(userJSON),"token":"fresh-access","refreshToken":"fresh-refresh"}}"#
    private static let summaryOwned = #"{"kbId":"owned-kb","name":"Owned","visibility":"private","subscriptionMode":"free","l2NodeCount":0,"l2StatementCount":0,"l3BeliefCount":0,"l4EntityCount":0,"l4RelationCount":0,"subscriberCount":0,"createdAt":"2026-07-13T04:00:00Z","updatedAt":"2026-07-13T04:00:00Z"}"#
    private static let summarySubscribed = #"{"kbId":"subscribed-kb","name":"Subscribed","visibility":"public","subscriptionMode":"free","l2NodeCount":0,"l2StatementCount":0,"l3BeliefCount":0,"l4EntityCount":0,"l4RelationCount":0,"subscriberCount":1,"createdAt":"2026-07-13T04:00:00Z","updatedAt":"2026-07-13T04:00:00Z"}"#
    private static let ownedEnvelope = #"{"code":0,"data":{"items":[\#(summaryOwned)],"total":1,"page":1,"pageSize":100}}"#
    private static let subscriptionsEnvelope = #"{"code":0,"data":{"items":[{"knowledgeBase":\#(summarySubscribed),"status":"active","subscribedAt":"2026-07-13T04:00:00Z"}],"total":1,"page":1,"pageSize":100}}"#
    private static let errorEnvelope = #"{"code":401,"msg":"expired"}"#
}
