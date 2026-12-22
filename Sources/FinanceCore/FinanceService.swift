#if canImport(CryptoKit) && canImport(Security)
import Foundation
import CryptoKit
import Security
import LocalAuthentication
import Darwin

// A host session is single-use. Logout, permission changes and focus loss retire
// it synchronously, including queued tasks that still hold an old service.
final class FinanceSession: @unchecked Sendable {
    struct Scope: Codable, Equatable, Sendable {
        let owner, device, session, epoch: String
        let generation: UInt64
    }

    let scope: Scope
    private let writable: Bool
    let csvExportEnabled: Bool
    let bookingDraftEnabled: Bool
    let planDraftEnabled: Bool
    let investmentDraftEnabled: Bool
    let reviewDraftEnabled: Bool
    private let mutex = NSLock()
    private var active = true
    private let host: FinanceSession?
    #if FINANCE_ISOLATED_TESTS
    private var isolatedEpoch: IsolatedEpoch?
    func bind(_ epoch: IsolatedEpoch) throws {
        try mutex.withLock {
            guard host == nil, active, isolatedEpoch == nil, scope == epoch.scope else { throw FinanceError.denied }
            try epoch.check()
            isolatedEpoch = epoch
        }
    }
    #endif

    init(scope: Scope, foreground: Bool, unlocked: Bool, writable: Bool, csvExportEnabled: Bool = false,
         bookingDraftEnabled: Bool = false, planDraftEnabled: Bool = false, investmentDraftEnabled: Bool = false, reviewDraftEnabled: Bool = false) throws {
        guard foreground, unlocked, let epoch = Int64(scope.epoch), epoch > 0, String(epoch) == scope.epoch,
               [scope.owner, scope.device, scope.session, scope.epoch].allSatisfy({ !$0.isEmpty })
        else { throw FinanceError.denied }
        self.scope = scope
        self.host = nil
        self.writable = writable
        self.csvExportEnabled = csvExportEnabled
        self.bookingDraftEnabled = bookingDraftEnabled
        self.planDraftEnabled = planDraftEnabled
        self.investmentDraftEnabled = investmentDraftEnabled
        self.reviewDraftEnabled = reviewDraftEnabled
    }

    // One binding selects the file, file lock, Keychain item and AES-GCM AAD.
    // Preserve the original first generation. A separate prefix prevents any
    // legacy owner string colliding with a later generation's path.
    var storageBinding: Data {
        let prefix = scope.epoch == "1" ? "finance_v1/local/" : "finance_v1/local-epoch/" + scope.epoch + "/"
        return Data(SHA256.hash(data: Data((prefix + scope.owner).utf8)))
    }

    func revoke() { mutex.withLock { active = false } }

    #if FINANCE_ISOLATED_TESTS
    // Only the local history reader uses this namespace. All authorization still
    // passes through the live host, including revocation and reset checks.
    private init(offlineHost:FinanceSession,epoch:String) {
        host=offlineHost
        let now=offlineHost.scope
        scope=Scope(owner:now.owner,device:now.device,session:now.session,epoch:epoch,generation:now.generation)
        writable=offlineHost.writable
        csvExportEnabled=false
        bookingDraftEnabled=false
        planDraftEnabled=false
        investmentDraftEnabled=false
        reviewDraftEnabled=false
    }
    func historySession(epoch:String) throws -> FinanceSession {
        try authorized(writing:true) {
            guard let current=Int64(scope.epoch),let previous=Int64(epoch),String(previous)==epoch,
                  previous>0,previous<current else { throw FinanceError.denied }
            return FinanceSession(offlineHost:self,epoch:epoch)
        }
    }
    #endif

    private init(host: FinanceSession) {
        self.host = host
        scope = host.scope
        writable = host.writable
        csvExportEnabled = host.csvExportEnabled
        bookingDraftEnabled = host.bookingDraftEnabled
        planDraftEnabled = host.planDraftEnabled
        investmentDraftEnabled = host.investmentDraftEnabled
        reviewDraftEnabled = host.reviewDraftEnabled
    }

    func bookSession() throws -> FinanceSession {
        try authorized { FinanceSession(host: self) }
    }

    func authorized<T>(writing: Bool = false, _ action: () throws -> T) throws -> T {
        if let host {
            return try host.authorized(writing: writing) { try checked(writing, action) }
        }
        return try checked(writing, action)
    }

    private func checked<T>(_ writing: Bool, _ action: () throws -> T) throws -> T {
        try mutex.withLock {
            guard active else { throw FinanceError.locked }
            #if FINANCE_ISOLATED_TESTS
            try isolatedEpoch?.check()
            #endif
            guard !writing || writable else { throw FinanceError.denied }
            return try action()
        }
    }
}

// A single native selection, not a mailbox capability. The host supplies
// metadata and a lazy, local-only reader, and retires it on selection change.
public final class FinanceSelectedMail: @unchecked Sendable {
    let owner, epoch, sessionID, mailbox, sender: String
    let date: Date
    private let mutex = NSLock()
    struct Attachment: Sendable {
        let book, name, mime: String
        let size: Int
        let digest: Data
    }
    let attachment: Attachment?
    private var reader: (@MainActor @Sendable () async throws -> Data)?
    private var active = true
    private var package: FinanceBlob.Package?
    private var reuseID: String?
    private let expires = ContinuousClock.now.advanced(by: .seconds(300))

    public init(owner: String, epoch: String, sessionID: String, mailbox: String, sender: String, date: Date,
                localPlainText: @escaping @MainActor @Sendable () async throws -> String) {
        self.owner = owner
        self.epoch = epoch
        self.sessionID = sessionID
        self.mailbox = mailbox
        self.sender = sender
        self.date = date
        attachment = nil
        reader = {
            let text = try await localPlainText()
            guard (1...(1 << 20)).contains(text.utf8.count),
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw FinanceError.denied }
            return Data(text.utf8)
        }
    }

    // An independent capability for one cached file. No message body, path or downloader.
    public init(owner: String, epoch: String, sessionID: String, mailbox: String, sender: String, date: Date,
                book: String, filename: String, mime: String, size: Int, sha256: Data,
                localAttachment: @escaping @MainActor @Sendable () async throws -> Data) throws {
        guard (1...(16 << 20)).contains(size), sha256.count == 32, !book.isEmpty,
              !filename.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, filename.utf8.count <= 255,
              filename.rangeOfCharacter(from: .controlCharacters.union(CharacterSet(charactersIn: "/\\:"))) == nil,
              ["image/png","image/jpeg","application/pdf","text/plain","text/csv","application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"].contains(mime) else { throw FinanceError.invalid }
        self.owner = owner
        self.epoch = epoch
        self.sessionID = sessionID
        self.mailbox = mailbox
        self.sender = sender
        self.date = date
        attachment = Attachment(book: book, name: filename, mime: mime, size: size, digest: sha256)
        reader = localAttachment
    }

    fileprivate func checkData(_ data: Data) throws {
        guard let file = attachment else { return }
        guard file.size == data.count, Data(SHA256.hash(data: data)) == file.digest else { throw FinanceError.corrupt }
        switch file.mime {
        case "image/jpeg" where data.starts(with: [255,216,255]): break
        case "image/png" where data.starts(with: [137,80,78,71,13,10,26,10]): break
        case "application/pdf" where data.starts(with: Data("%PDF-".utf8)): break
        case "text/csv" where file.name.lowercased().hasSuffix(".csv") && !data.starts(with:[80,75,3,4]):
            _=try ReceiptPair.table(data)
        case "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet" where file.name.lowercased().hasSuffix(".xlsx") && data.starts(with:[80,75,3,4]):
            _=try ReceiptPair.table(data)
        case "text/plain" where !data.contains(0) && String(data: data, encoding: .utf8) != nil: break
        default: throw FinanceError.invalid
        }
    }

    public func revoke() {
        mutex.withLock { active = false; reader = nil; package = nil }
    }

    fileprivate func checked<T>(_ action: () throws -> T) throws -> T {
        try mutex.withLock {
            guard active, ContinuousClock.now < expires else { throw FinanceError.denied }
            return try action()
        }
    }

    fileprivate func takeReader() throws -> @MainActor @Sendable () async throws -> Data {
        try checked {
            guard let reader else { throw FinanceError.denied }
            self.reader = nil
            return reader
        }
    }

    fileprivate func stage(_ value: FinanceBlob.Package, reuse: String?) throws {
        try checked { package = value; reuseID = reuse }
    }

    fileprivate func commit(_ id: String, save: (FinanceBlob.Package, String?) throws -> Void) throws {
        try checked {
            guard let package, package.blobId == id else { throw FinanceError.stale }
            try save(package, reuseID)
            self.package = nil
            active = false
        }
    }
}

// Only a native, already authenticated workspace may hold this actor. Never hand it to Base or an Agent.
actor FinanceService {
    struct Preview: Identifiable, Equatable, Sendable {
        let id: String
        let digest: Data
        let command: Mutation
        var ruleReview: String? = nil
        var claimDocuments: [String: Data] = [:]
        let before, after: Statement
        let expires: ContinuousClock.Instant
    }

    private let file: URL
    // The production account file lock remains authoritative. Also reject a stale
    // in-memory chart after another isolated session or external replacement.
    fileprivate enum FileStamp: Equatable {
        case absent, unavailable
        case present(dev_t, ino_t, off_t, Int, Int)

        static func read(_ file: URL) -> Self {
            var info = stat()
            guard lstat(file.path, &info) == 0 else { return errno == ENOENT ? .absent : .unavailable }
            guard info.st_mode & S_IFMT == S_IFREG else { return .unavailable }
            return .present(info.st_dev, info.st_ino, info.st_size, info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec)
        }
    }
    private var fileStamp: FileStamp
    private static let publication = NSLock()

    private func checkCurrentFile() throws {
        guard fileStamp != .unavailable, FileStamp.read(file) == fileStamp else { throw FinanceError.stale }
    }
    private let binding: Data
    private var lockFD: Int32
    private var key: SymmetricKey?
    private var state: Journal?
    // Only for the active committed state. A draft never populates this cache.
    private var confirmedStatement: (revision: Int, value: Statement)?
    private var sourceKey: SymmetricKey?
    private var walletFile: (WalletSelection, Data)?
    private var incompletePayments:(items:[PaymentStatus],expires:ContinuousClock.Instant)?
    private var walletRefunds:(items:[StatementCSV.RefundCandidate],revision:Int,expires:ContinuousClock.Instant)?
    private var preflight: WalletPreflight?
    private var summaryGrant: SummaryGrant?
    private var cards = [String: SummaryCard]()
    private var backupDraft: BackupDraft?
    private var portableDraft: (id: String, epoch: String, ring: Data, parts: Bool, picked: Bool, expires: ContinuousClock.Instant)?
     private var restoreDraft: (id: String, sealed: Data, expires: ContinuousClock.Instant, inputs: [String: Data])?
     private var restoreCapacity = Int.max
     #if FINANCE_ISOLATED_TESTS
     func limitRestoreSpace(_ bytes: Int) { restoreCapacity = bytes }
     #endif
    enum SelectedSource: Sendable {
        case wallet(file:String,mapping:String,account:String,localAccount:String,channels:WalletMapping,read:@Sendable () throws -> Data)
        case document(file:String,read:@Sendable () throws -> Data)
        case mail(ref:String,item:FinanceSelectedMail)

        func contract(alias:String) throws -> (String,[String:String]) {
            var args=["book_id":alias]
            var tool="finance.document.prepare"
            switch self {
            case let .wallet(file,mapping,account,localAccount,channels,_):
                guard !channels.channels.isEmpty,Set(channels.channels.values)==[localAccount] else { throw FinanceError.denied }
                tool="finance.import.preview"
                args["file_ref"]=file
                args["mapping_id"]=mapping
                args["account_id"]=account
            case let .document(file,_): args["file_ref"]=file
            case let .mail(ref,_): args["mail_selection_ref"]=ref
            }
            guard args.values.allSatisfy(BookingIntent.validID) else { throw FinanceError.invalid }
            return (tool,args)
        }
    }

    enum SelectedReview: Sendable {
        case wallet(WalletReview)
        case original(OriginalPreview)
    }

    final class SelectionGrant: Sendable {
        fileprivate let source:SelectedSource
        fileprivate let book,alias:String
        fileprivate let revision:Int
        fileprivate let expires:ContinuousClock.Instant
        fileprivate init(_ source:SelectedSource,_ book:String,_ alias:String,_ revision:Int,_ expires:ContinuousClock.Instant) {
            self.source=source
            self.book=book
            self.alias=alias
            self.revision=revision
            self.expires=expires
        }
    }
    private var selectedGrant:SelectionGrant?
    private var selectedReference:String?
    private var selectionUsed=false

    private func checkSelection(_ grant:SelectionGrant) throws {
        guard selectedGrant===grant,session.reviewDraftEnabled,grant.expires>now(),
              state?.bookID==grant.book,state?.history.count==grant.revision,!Task.isCancelled
        else { throw FinanceError.stale }
    }
    func authorizeSelection(scope:FinanceSession.Scope,book:String,alias:String,revision:Int,source:SelectedSource) throws -> SelectionGrant {
        try session.authorized(writing:true) {}
        guard session.reviewDraftEnabled,session.scope==scope,state?.bookID==book,state?.history.count==revision
        else { throw FinanceError.denied }
        _=try source.contract(alias:alias)
        if case let .mail(_,mail)=source, !acceptsMail(mail) { throw FinanceError.denied }
        cancel()
        let grant=SelectionGrant(source,book,alias,revision,now().advanced(by:.seconds(300)))
        selectedGrant=grant
        selectionUsed=false
        return grant
    }

    func revokeSelection(_ grant:SelectionGrant) {
        if selectedGrant===grant { cancel() }
    }

    func requestSelection(_ raw:Data,grant:SelectionGrant) -> BookingStatus {
        guard selectedGrant===grant,!selectionUsed else { return BookingStatus() }
        selectionUsed=true
        do {
            try session.authorized(writing:true) {}
            try checkSelection(grant)
            guard (1...32768).contains(raw.count) else { throw FinanceError.invalid }
            try PostingDigests.checkStringObject(raw)
            let (tool,args)=try grant.source.contract(alias:grant.alias)
            guard let root=try JSONSerialization.jsonObject(with:raw) as? [String:Any],
                  Set(root.keys)==["tool","arguments"],root["tool"] as? String==tool,
                  root["arguments"] as? [String:String]==args else { throw FinanceError.invalid }
            let ref=financeID()
            selectedReference=ref
            return BookingStatus(ref:ref,selectedTool:tool)
        } catch { cancel(); return BookingStatus() }
    }

    // Invoked only after the host displays the selected source and obtains one-time read consent.
    func readSelectionOnce(_ ref:String,grant:SelectionGrant) async throws -> SelectedReview {
        try checkSelection(grant)
        guard selectedReference==ref else { throw FinanceError.denied }
        selectedReference=nil
        try session.authorized(writing:true) {}
        do {
            let result:SelectedReview
            switch grant.source {
            case let .wallet(_,_,_,_,map,read):
                var bytes=try read()
                defer { bytes.resetBytes(in:bytes.indices) }
                let file=try selectWallet(bytes)
                let review=try reviewWallet(id:file.id,mapping:map)
                selectedGrant=grant
                result = .wallet(review)
            case let .document(_,read):
                var bytes=try read()
                defer { bytes.resetBytes(in:bytes.indices) }
                result = .original(try prepareOriginal(bytes))
                selectedGrant=grant
            case let .mail(_,mail):
                result = .original(try await authorizeSelectedMail(mail,selection:grant))
            }
            try checkSelection(grant)
            return result
        } catch {
            if selectedGrant===grant || selectedGrant==nil { cancel() }
            throw error
        }
    }

    private var selectedMail: FinanceSelectedMail?
    private var originalExport: OriginalExport?
    private var originalDraft: (preview: OriginalPreview, package: FinanceBlob.Package, evidence: FrozenEntityEvidence?, expires: ContinuousClock.Instant)?
    private var pending: (preview: Preview, projection: Journal.Projection)?
    private var pendingCSV: JournalCSV.Ticket?
    private var bookingGrant: BookingGrant?
    private var planCard: (ref:String,preview:Preview,detail:String,reviewed:Bool)?
    private var statementCard: StatementCard?
    private var bookingCard: (ref: String, preview: Preview, channel: String?, reviewed: Bool)?
    nonisolated let session: FinanceSession
    private let now: @Sendable () -> ContinuousClock.Instant

    #if FINANCE_ISOLATED_TESTS
    private var periodTicket:PeriodTicket?
    private var periodCSV:PeriodCSV?
    private var answerReceipt:AnswerReceipt?
    private var detailAnswerBasis:DetailPreview?
    private var summaryAnswerBasis:ExplanationPreview?
    private var detailAdapter:DetailAdapter?
    private var detailReadGrant:DetailReadGrant?
    private var detailSendGrant:DetailSendGrant?
    private var detailDraft:DetailPreview?
    private var detailFlight:DetailPreview?
    private var explanationAdapter: ExplanationAdapter?
    private var inferenceGrant: InferenceGrant?
    private var explanationDraft: ExplanationPreview?
    private var explanationFlight: ExplanationPreview?
    func localReminderDates(revision:Int) throws -> LocalReminderDates {
        let journal=try snapshot()
        guard !recoveredLocalOnly,journal.history.count==revision,let key else { throw FinanceError.denied }
        let result=try LocalReminderDates(journal:journal,device:session.scope.device,key:key,now:Date())
        try session.authorized {}
        return result
    }

    private var recoveredLocalOnly = false
    private var frozenEvidence: FrozenEntityEvidence?
    init(isolated: Journal, file: URL, session: FinanceSession, sourceKey: SymmetricKey? = nil, testKey: SymmetricKey = SymmetricKey(size: .bits256),
          recoveredLocalOnly: Bool = false, frozen: FrozenEntityEvidence? = nil, explanation: ExplanationAdapter? = nil,
          detail:DetailAdapter? = nil,now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.recoveredLocalOnly = recoveredLocalOnly
        frozenEvidence = frozen
        explanationAdapter = explanation
        detailAdapter=detail
        self.session = session
        self.sourceKey = sourceKey
        self.now = now
        self.file = file
        self.fileStamp = .read(file)
        binding = session.storageBinding
        lockFD = -1
        state = isolated
        key = testKey
    }
    #endif

    init(session: FinanceSession, create: Journal? = nil, sourceKey: SymmetricKey? = nil) throws {
        self.session = session
        self.sourceKey = sourceKey
        self.now = { .now }
        try session.authorized(writing: create != nil) {}
        let binding = session.storageBinding
        let name = binding.map { String(format: "%02x", $0) }.joined()
        let fm = FileManager.default
        let support = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                appropriateFor: nil, create: true)
        var folder = support.appendingPathComponent("ConnorFinance", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try folder.setResourceValues(flags)
        let file = folder.appendingPathComponent(name + ".sealed")
        let fd = Darwin.open(folder.appendingPathComponent(name + ".lck").path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw FinanceError.denied }
        var retainFD = false
        defer { if !retainFD { Darwin.close(fd) } }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw FinanceError.stale }
        let isNew = !fm.fileExists(atPath: file.path)
        guard isNew == (create != nil) else { throw FinanceError.stale }
        let key = try Self.authorizedKey(name, create: isNew)
        let state: Journal
        if let create {
            guard create.history.isEmpty, create.ledger.transactions.isEmpty else { throw FinanceError.invalid }
            _ = try create.summary()
            try session.authorized(writing: true) {
                try Self.persist(create, key: key, binding: binding, file: file)
            }
            state = create
        } else {
            let sealed = try AES.GCM.SealedBox(combined: Data(contentsOf: file))
            let bytes = try AES.GCM.open(sealed, using: key, authenticating: binding)
            struct Header: Decodable { let schemaVersion: String }
            guard try JSONDecoder().decode(Header.self, from: bytes).schemaVersion == "1" else {
                throw FinanceError.unsupported
            }
            state = try JSONDecoder().decode(Journal.self, from: bytes)
            _ = try state.summary()
            _ = try state.currentClaims()
        }
        try session.authorized {}
        self.binding = binding
        self.file = file
        self.fileStamp = .read(file)
        self.key = key
        self.state = state
        self.lockFD = fd
        retainFD = true
    }

    init(book: LocalBooks.Opening) {
        session = book.session
        file = book.file
        binding = book.binding
        key = book.key
        state = book.journal
        fileStamp = .read(book.file)
        lockFD = book.fd
        now = { .now }
    }

    deinit { if lockFD >= 0 { Darwin.close(lockFD) } }

    struct BookProtection {
        let session: FinanceSession
        let root: URL
        let credential: SymmetricKey
        fileprivate let unlocked: Bool
    }

    static func unlockBooks(session: FinanceSession) throws -> LocalBooks {
        try session.authorized {}
        let namespace = try LocalBooks.namespace(session)
        let folder = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: true)
            .appendingPathComponent("ConnorFinanceBooks").appendingPathComponent(namespace)
        let create = !FileManager.default.fileExists(atPath: folder.path)
        try session.authorized(writing: create) {}
        let key = try authorizedKey("books-v1-" + namespace, create: create)
        return try LocalBooks(BookProtection(session: session, root: folder, credential: key, unlocked: true))
    }

    private static func authorizedKey(_ account: String, create: Bool) throws -> SymmetricKey {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecUseDataProtectionKeychain: true,
            kSecAttrService: "ConnorFinance.Local.v1", kSecAttrAccount: account
        ]
        if create {
            guard let access = SecAccessControlCreateWithFlags(nil,
                        kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, .userPresence, nil) else {
                throw FinanceError.denied
            }
            var attributes = query
            attributes[kSecAttrAccessControl] = access
            attributes[kSecValueData] = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
            let status = SecItemAdd(attributes as CFDictionary, nil)
            // Interrupted first open can leave a protected key, but no committed encrypted file.
            guard status == errSecSuccess || status == errSecDuplicateItem else { throw FinanceError.denied }
        }
        var lookup = query
        let context = LAContext()
        defer { context.invalidate() }
        context.localizedReason = "解锁本机财务账本"
        lookup[kSecUseAuthenticationContext] = context
        lookup[kSecReturnData] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(lookup as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data, data.count == 32 else { throw FinanceError.locked }
        return SymmetricKey(data: data)
    }

    private static func persist(_ journal: Journal, key: SymmetricKey, binding: Data, file: URL) throws {
        let raw = try JSONEncoder().encode(journal)
        guard let sealed = try AES.GCM.seal(raw, using: key, authenticating: binding).combined else {
            throw FinanceError.corrupt
        }
        try sealed.write(to: file, options: .atomic)
    }

    func lock() {
        selectedReference=nil
        selectedGrant=nil
        #if FINANCE_ISOLATED_TESTS
        revokeDetailInference()
        inboxReview?.access.revoke()
        inboxReview=nil
        originalGrant=nil
        cancelPartReview()
        #endif
        #if FINANCE_ISOLATED_TESTS
        entityDraft = nil
        entityBatch = nil
        monthDraft = nil
        sourceTicket = nil
        deviceDraft = nil
        #endif
        endCopyReview()
        #if FINANCE_ISOLATED_TESTS
        postingApproval = nil
        sendApproval = nil
        cancellationDraft = nil
        approvedBatch = nil
        #endif
        revokeBookingDraft()
        pendingCSV?.invalidate()
        pendingCSV = nil
        selectedMail?.revoke()
        selectedMail = nil
        originalExport = nil
        originalDraft = nil
        portableDraft = nil
        restoreDraft = nil
        backupDraft = nil
        pending = nil
        session.revoke()
        revokeSummaryAccess()
        sourceKey = nil
        walletRefunds=nil
        incompletePayments=nil
        walletFile = nil
        preflight = nil
        key = nil
        confirmedStatement = nil
        state = nil
        if lockFD >= 0 { Darwin.close(lockFD); lockFD = -1 }
    }

    func snapshot() throws -> Journal {
        try session.authorized {}
        try checkCurrentFile()
        guard let state else { throw FinanceError.locked }
        #if FINANCE_ISOLATED_TESTS
        var visible=state
        let registry=try retirementState()
        let retired=Set(registry.markers.map(\.blob)).union(state.retiredOriginalIDs ?? [])
        let readable=Set(retired.filter{OriginalRetirement.keep(registry.forBlob($0),device:session.scope.device)})
        visible.retiredOriginalIDs=retired
        visible.unavailableOriginalIDs=retired.subtracting(readable)
        return visible
        #else
        return state
        #endif
    }

    func localDraft(_ action: LocalDraft.Action, book: String) throws -> LocalDraft.Saved? {
        let writing: Bool
        if case .load = action { writing = false } else { writing = true }
        return try Self.publication.withLock {
            try session.authorized(writing: writing) {
                try checkCurrentFile()
                try Task.checkCancellation()
                guard let key, state?.bookID == book else { throw FinanceError.denied }
                return try LocalDraft.Store(ledger: file, scope: session.scope, book: book, key: key).apply(action)
            }
        }
    }

    // Serialized by this actor and the account/epoch file lock, independently
    // from any book journal. Never expose transport records to ordinary sync.
    private func inboxTransaction<T>(write: Bool, requireExisting: Bool = false,
                                     _ action: (inout FinanceInbox) throws -> T) throws -> T {
        try session.authorized(writing: write) {}
        let scope = session.scope
        guard let key, let owner = Int64(scope.owner), owner > 0, String(owner) == scope.owner
        else { throw FinanceError.denied }
        let url = file.appendingPathExtension("inbox")
        let aad = try JSONEncoder().encode(["finance_inbox_v1", scope.owner, scope.epoch])
        let inboxKey = HKDF<SHA256>.deriveKey(inputKeyMaterial: key, salt: binding, info: aad, outputByteCount: 32)
        var inbox: FinanceInbox
        do {
            let sealed = try AES.GCM.SealedBox(combined: Data(contentsOf: url))
            let bytes = try AES.GCM.open(sealed, using: inboxKey, authenticating: aad)
            inbox = try JSONDecoder().decode(FinanceInbox.self, from: bytes)
            guard inbox.owner == scope.owner, inbox.epoch == scope.epoch,
                  inbox.received == inbox.items.count, inbox.received <= inbox.highWater,
                  inbox.applied >= 0, inbox.applied <= inbox.received else { throw FinanceError.corrupt }
        } catch CocoaError.fileReadNoSuchFile {
            if requireExisting { throw CocoaError(.fileReadNoSuchFile) }
            inbox = FinanceInbox(owner: scope.owner, epoch: scope.epoch)
        }
        let result = try action(&inbox)
        if write {
            let bytes = try JSONEncoder().encode(inbox)
            guard let sealed = try AES.GCM.seal(bytes, using: inboxKey, authenticating: aad).combined
            else { throw FinanceError.corrupt }
            try session.authorized(writing: true) { try sealed.write(to: url, options: .atomic) }
        } else {
            try session.authorized {}
        }
        return result
    }

    func receivePage(scope: FinanceSession.Scope, after: String, data: Data) throws {
        guard scope == session.scope else { throw FinanceError.denied }
        try inboxTransaction(write: true) { try $0.accept(after: after, data: data) }
        #if FINANCE_ISOLATED_TESTS
        if let access=retirementAccess {try adoptRetirements(access)}
        #endif
    }

    func recoverPostings(scope: FinanceSession.Scope, seed: Journal, keys: [String: SymmetricKey]) throws {
        guard scope == session.scope else { throw FinanceError.denied }
        try inboxTransaction(write: true) { try $0.restore(seed, keys: keys) }
    }

    func inboxSnapshot() throws -> FinanceInbox {
        try inboxTransaction(write: false) { $0 }
    }

    struct SyncProgress: Equatable, Sendable {
        let pendingSeal: Int
        let awaitingReceipt: Int?
        var postingCounts: [String:Int] = [:]
        let account: FinanceInbox.Progress?
    }

    func syncProgress(scope: FinanceSession.Scope, book: String) throws -> SyncProgress {
        let journal = try snapshot()
        guard scope == session.scope, book == journal.bookID else { throw FinanceError.denied }
        let pending = Set(journal.pendingSeal)
        guard pending.count == journal.pendingSeal.count,
              pending.isSubset(of: Set(journal.history.values.map(\.id))) else { throw FinanceError.corrupt }
        let account: FinanceInbox.Progress?
        do {
            account = try inboxTransaction(write: false, requireExisting: true) {
                try $0.progress(owner: scope.owner, epoch: scope.epoch)
            }
        } catch CocoaError.fileReadNoSuchFile { account = nil }
        var stages = [String:Int]()
        #if FINANCE_ISOLATED_TESTS
        if lockFD == -1, let key {
            try Self.publication.withLock {
                try checkCurrentFile()
                for id in pending {
                    try Task.checkCancellation()
                    let store = try PostingOutbox.Store(local: file, master: key, scope: scope, book: book, operation: id)
                    guard FileStamp.read(store.file) != .absent else { continue }
                    let slot = try store.read()
                    stages[slot.stage.rawValue, default: 0] += 1
                }
            }
        }
        #endif
        return try session.authorized {
            SyncProgress(pendingSeal: pending.count - stages.values.reduce(0, +), awaitingReceipt: nil,
                         postingCounts: stages, account: account)
        }
    }

#if FINANCE_ISOLATED_TESTS
    struct EntityPreview: Sendable {
        let ticket: String
        let before, after: EntityStream
    }
    private var entityDraft: (document:String?, preview: EntityPreview, record: FinanceRecord, access: ImportSendAccess,
                              expires: ContinuousClock.Instant)?

    struct MonthPreview: Sendable {
        let ticket: String
        let month: EntityStream.Month
        let version: Int
    }
    private var monthDraft: (preview: MonthPreview, access: ImportSendAccess, expires: ContinuousClock.Instant)?

    func monthHistory(_ period: String, access: ImportSendAccess) throws -> [EntityStream.Month] {
        let book = try snapshot().bookID
        let result = try inboxTransaction(write: false) { inbox in
            try projectEntities(inbox, book: book, access: access)
                .months(period, cuts: inbox.monthCuts?[book]?[period] ?? [], book: book)
        }
        try access.check(session, book: book)
        return result
    }

    func browseSavedMonths(_ period:String,access:ImportSendAccess) throws -> (versions:[EntityStream.Month],catchingUp:Bool) {
        let book=try snapshot().bookID
        let result=try inboxTransaction(write:false) { inbox in
            let partial=inbox.received<inbox.highWater
            let cuts=inbox.monthCuts?[book]?[period] ?? []
            let selected:Set<String>?=partial ? Set(cuts.last ?? []) : nil
            let state=try projectEntities(inbox,book:book,access:access,frozenOnly:selected,allowIncomplete:true)
            return (try state.months(period,cuts:cuts,book:book),partial || state.incompleteImports)
        }
        try access.check(session,book:book)
        return result
    }

    func prepareMonth(_ period: String, access: ImportSendAccess) throws -> MonthPreview {
        monthDraft = nil
        let book = try snapshot().bookID
        let draft = try inboxTransaction(write: false) { inbox in
            let view = try projectEntities(inbox, book: book, access: access)
            let current = try view.month(period)
            let cuts = inbox.monthCuts?[book]?[period] ?? []
            _ = try view.months(period, cuts: cuts, book: book)
            guard cuts.last != current.operations else { throw FinanceError.duplicate }
            return MonthPreview(ticket: financeID(), month: current, version: cuts.count + 1)
        }
        try access.check(session, book: book)
        monthDraft = (draft, access, now().advanced(by: .seconds(300)))
        return draft
    }

    func cancelMonth(_ ticket: String) {
        if monthDraft?.preview.ticket == ticket { monthDraft = nil }
    }

    func confirmMonth(_ ticket: String, access: ImportSendAccess) throws {
        defer { monthDraft = nil }
        guard let draft = monthDraft, draft.preview.ticket == ticket, draft.access === access,
              draft.expires > now() else { throw FinanceError.stale }
        let book = try snapshot().bookID, month = draft.preview.month
        try Self.publication.withLock {
            try inboxTransaction(write: true) { inbox in
                let view = try projectEntities(inbox, book: book, access: access)
                var cuts = inbox.monthCuts?[book]?[month.period] ?? []
                guard try view.month(month.period) == month, cuts.count + 1 == draft.preview.version
                else { throw FinanceError.stale }
                cuts.append(month.operations)
                _ = try view.months(month.period, cuts: cuts, book: book)
                try Task.checkCancellation()
                try checkCurrentFile()
                try access.check(session, book: book)
                guard draft.expires > now() else { throw FinanceError.stale }
                if inbox.monthCuts == nil { inbox.monthCuts = [:] }
                inbox.monthCuts?[book, default: [:]][month.period] = cuts
            }
        }
    }

    private func projectEntities(_ inbox: FinanceInbox, book: String, access: ImportSendAccess,
                                 candidate: FinanceRecord? = nil,frozenOnly:Set<String>?=nil,allowIncomplete:Bool=false) throws -> EntityStream {
        guard lockFD == -1, inbox.deviceSlot == nil,
              inbox.received == inbox.highWater || (candidate==nil && frozenOnly != nil) else { throw FinanceError.denied }
        try access.check(session, book: book)
        var raw = [Data]()
        defer { for i in raw.indices { raw[i].resetBytes(in: raw[i].indices) } }
        func open(_ record: FinanceRecord) throws -> Data {
            try Task.checkCancellation()
            guard let key = access.keys[record.envelope.keyVersion] else { throw FinanceError.denied }
            return try record.open(owner: inbox.owner, epoch: inbox.epoch, key: key)
        }
        var originals=[String:FinanceRecord]()
        var digests=[String:SHA256.Digest]()
        let retiredIDs=Set(try retirementState().markers.map(\.blob))
        var index=[String:Int]()
        var origins=[String:String]()
        func append(_ bytes:Data,id:String,device:String?) throws {
            let origin=device==session.scope.device ? "本机" : (device==nil ? "来源待核对":"其他设备")
            origins[id]=origins[id,default:origin]==origin ? origin:"多处投递"
            if let previous=index[id] {
                guard raw[previous]==bytes else { throw FinanceError.duplicate }
                return
            }
            index[id]=raw.count
            raw.append(bytes)
        }
        var batches = [String:[(ImportBatchEvent,FinanceRecord)]]()
        var opFamily = [String:String](), commandFamily = [String:String]()
        func reserve(_ op:String,_ command:String,_ family:String) throws {
            guard opFamily[op,default:family] == family, commandFamily[command,default:family] == family
            else { throw FinanceError.duplicate }
            opFamily[op] = family
            commandFamily[command] = family
        }
        for item in inbox.items.values {
            var data = try open(item.record)
            defer { data.resetBytes(in: data.indices) }
            if let row=try? JSONSerialization.jsonObject(with:data) as? [String],row.first=="CNFT0001" {
                let marker=try OriginalRetirement.decode(data)
                guard marker.owner==inbox.owner,marker.epoch==inbox.epoch,marker.book==book else {throw FinanceError.denied}
                continue
            }
            if data.first==91 {
                let record=item.record, version=record.envelope.keyVersion
                guard let key=access.keys[version] else { throw FinanceError.denied }
                let scope=try FinanceBlob.Scope(owner:inbox.owner,epoch:inbox.epoch,version:version)
                let file=try FinanceBlob.Receiver(remote:record,scope:scope,book:book,content:key)
                let id=file.transferID
                if retiredIDs.contains(id) {continue}
                let digest=SHA256.hash(data:try file.manifestIdentity(book:book))
                if let known=digests[id], known != digest { throw FinanceError.corrupt }
                digests[id]=digest
                if let old=originals[id],old.recordId<record.recordId { continue }
                originals[id]=record
                continue
            }
            _ = try PostingDigests.entityCanonical(data)
            guard let frame = try JSONSerialization.jsonObject(with: data) as? [String:Any],
                  let target = frame["book_id"] as? String, PostingDigests.validID(target) else { throw FinanceError.corrupt }
            guard target == book else { continue }
            guard let kind = frame["kind"] as? String else { throw FinanceError.corrupt }
            if ["import.part","import.commit","import.cancel"].contains(kind) {
                let event = try ImportBatchEvent(data)
                try reserve(event.header.operation,event.header.command,"import")
                batches[event.header.batch, default: []].append((event, item.record))
                continue
            }
            if ["posting.create","posting.replace","posting.delete"].contains(kind) {
                if let op=frame["op_id"] as? String, let cmd=frame["command_id"] as? String {
                    try reserve(op,cmd,"posting")
                }
                continue
            }
            guard let id=frame["op_id"] as? String, let command=frame["command_id"] as? String else { throw FinanceError.corrupt }
            if let frozenOnly,!frozenOnly.contains(id) { continue }
            try reserve(id,command,"entity")
            try append(data,id:id,device:item.deviceId)
        }
        _ = try inbox.evidence(book, device: session.scope.device)
        for item in inbox.pendingEntities?[book] ?? [] {
            var packet=try open(item)
            defer { packet.resetBytes(in:packet.indices) }
            let edit=try EntityStream.parse(packet,book:book)
            if let frozenOnly,!frozenOnly.contains(edit.op_id) { continue }
            try reserve(edit.op_id,edit.command_id,"entity")
            try append(packet,id:edit.op_id,device:session.scope.device)
        }
        var before = try EntityStream.replay(raw, book: book)
        for choices in before.options.values {
            for id in choices.keys { before.deliveryOrigins[id]=origins[id] }
        }
        before.originalOffers=originals.filter{!retiredIDs.contains($0.key)}
        if !batches.isEmpty {
            let journal = try snapshot()
            let chart = Journal(currency: journal.ledger.currency, timezone: journal.ledger.timezone,
                                accounts: journal.ledger.accounts, liquid: journal.liquid, bookID: book)
            var deliveries = [[FinanceRecord]](), complete = true
            for (id, parts) in batches {
                var projection = try ImportBatchProjection(seed: chart)
                for (event, record) in parts { _ = try projection.consume(event, recordID: record.recordId) }
                switch projection.status(id) {
                case .committed: deliveries.append(parts.map { $0.1 })
                case .cancelled: continue
                default: complete = false
                }
            }
            if !complete {
                guard allowIncomplete,candidate==nil else { throw FinanceError.stale }
                before.incompleteImports=true
            }
            if complete {
                before.verifiedImports = try ImportSourceReview.compare(deliveries, seed: chart, session: session, keys: access.keys)
            }
        }
        guard let candidate else { return before }
        let body = try open(candidate)
        let edit = try EntityStream.parse(body, book: book)
        guard before.waiting.isEmpty, before.conflicts.isEmpty || edit.kind=="entity.resolve" else { throw FinanceError.stale }
        try before.requireReviewedChoice(edit)
        if before.conflicts.isEmpty, before.values.values.contains(where: { $0.kind=="preference" }),
           try !EntityLedger(before,isolatedSubtotal:true).excluded.isEmpty {
            try EntityLedger.requireCorrection(edit,in:before)
        }
        try reserve(edit.op_id,edit.command_id,"entity")
        for row in edit.body.changes {
            guard EntityStream.parents(row) == before.heads[row[0], default: []] else { throw FinanceError.stale }
            if row[1] == "source" {
                let choice = try SourceRevision(row[3], id: row[0])
                guard before.waiting.isEmpty, let group = before.verifiedImports?.groups.first(where: { $0.source == choice.source }),
                      group.disputed == choice.members else { throw FinanceError.stale }
                if choice.selected.isEmpty {
                    guard let prior = before.values[row[0]] else { throw FinanceError.stale }
                    let previous = try SourceRevision(prior.value, id: row[0])
                    guard !previous.selected.isEmpty, previous.members == choice.members else { throw FinanceError.stale }
                }
            }
        }
        for previous in raw {
            let other = try EntityStream.parse(previous, book: book)
            guard other.op_id != edit.op_id, other.command_id != edit.command_id else { throw FinanceError.duplicate }
        }
        raw.append(body)
        var after = try EntityStream.replay(raw, book: book)
        after.verifiedImports = before.verifiedImports
        for choices in after.options.values {
            for id in choices.keys { after.deliveryOrigins[id]=origins[id] }
        }
        after.originalOffers=originals
        guard edit.affected_ids.allSatisfy({ after.values[$0]?.operation == edit.op_id }) else { throw FinanceError.stale }
        return after
    }

    #if FINANCE_ISOLATED_TESTS
    func compareDeliveries(_ frozen:FrozenEntityEvidence,access:ImportSendAccess) throws -> String {
        let book=try snapshot().bookID
        try access.check(session,book:book)
        try frozen.verify(book,owner:session.scope.owner,epoch:session.scope.epoch)
        guard let audit=frozen.audit,!frozen.packets.isEmpty else { throw FinanceError.denied }
        let bodies=Set(try audit.portableHistory().rows)
        let marks=Dictionary(uniqueKeysWithValues:(frozen.receipts ?? []).map { ($0.record,$0) })
        let counts=try inboxTransaction(write:false) { inbox in
            _=try projectEntities(inbox,book:book,access:access)
            var packets=Dictionary(uniqueKeysWithValues:frozen.packets.map { ($0.recordId,$0) })
            var matched=0,found=0,changed=0
            for (cursor,item) in inbox.items {
                guard let original=packets.removeValue(forKey:item.record.recordId) else { continue }
                guard item.record==original else { changed += 1;continue }
                guard let key=access.keys[original.envelope.keyVersion] else { throw FinanceError.denied }
                var body=try original.open(owner:inbox.owner,epoch:inbox.epoch,key:key)
                defer { body.resetBytes(in:body.indices) }
                guard bodies.contains(body) else { changed += 1;continue }
                _=try EntityStream.parse(body,book:book)
                if let mark=marks[original.recordId] {
                    if mark.device==item.deviceId && mark.cursor==cursor { matched += 1 }
                    else { changed += 1 }
                } else { found += 1 }
            }
            return "本机收件截至 \(inbox.received) · 原回执一致 \(matched) · 无旧回执已找到 \(found) · 本次未见 \(packets.count) · 不一致 \(changed)。未见不能判定未提交。仅核对，不发送、不修改回执。"
        }
        try Task.checkCancellation()
        try access.check(session,book:book)
        return counts
    }
    #endif

    func inspectEntities(_ access: ImportSendAccess) throws -> EntityStream {
        try adoptRetirements(access)
        let book = try snapshot().bookID
        let view = try inboxTransaction(write: false) { try projectEntities($0, book: book, access: access,allowIncomplete:true) }
        try access.check(session, book: book)
        return view
    }

    func prepareRefundCorrection(id: String, parent: String, minor: String, access: ImportSendAccess) throws -> EntityPreview {
        let view = try inspectEntities(access)
        let edit = try EntityLedger.correct(view, book: snapshot().bookID, id: id, parent: parent, minor: minor)
        let result = try prepareEntity(JSONEncoder().encode(edit), access: access)
        _ = try EntityLedger(result.after, isolatedSubtotal: true)
        return result
    }

    func verifySharedProof(_ id:String,document:String,access:ImportSendAccess,displayed:EntityStream) throws {
        guard try inspectEntities(access)==displayed,
              try EntityLedger(displayed).proofs[id]?.matches(readOriginal(document))==true else { throw FinanceError.stale }
    }

    func prepareSharedProof(_ target:String,document:String?,access:ImportSendAccess,displayed:EntityStream) throws -> EntityPreview {
        entityDraft=nil
        try access.check(session,book:displayed.bookID)
        let edit=try EntityProof.change(displayed,target,bytes:document.map { try readOriginal($0) })
        let draft=try prepareCheckedEntity(JSONEncoder().encode(edit),access:access,document:document)
        guard draft.before==displayed else { entityDraft=nil; throw FinanceError.stale }
        return draft
    }

    func prepareSharedRepayment(_ fields:[String],correcting:Bool=false,access:ImportSendAccess,displayed:EntityStream) throws -> EntityPreview {
        entityDraft=nil
        let edit=try EntityEntry.repayment(displayed,fields,correcting:correcting)
        let draft=try prepareEntity(JSONEncoder().encode(edit),access:access)
        do {
            guard draft.before==displayed,try EntityLedger(draft.after).ledger.currency==snapshot().ledger.currency
            else { throw FinanceError.stale }
            return draft
        } catch { entityDraft=nil; throw error }
    }
    func prepareSharedSaving(_ fields:[String],access:ImportSendAccess,displayed:EntityStream) throws -> EntityPreview {
        entityDraft=nil
        let edit=try EntitySaving.preview(displayed,fields)
        let draft=try prepareEntity(JSONEncoder().encode(edit),access:access)
        do {
            guard draft.before==displayed,try EntityLedger(draft.after).ledger.currency==snapshot().ledger.currency
            else { throw FinanceError.stale }
            return draft
        } catch { entityDraft=nil; throw error }
    }

    func prepareSharedWatch(_ fields:[String],access:ImportSendAccess,displayed:EntityStream) throws -> EntityPreview {
        entityDraft=nil
        let edit=try EntityWatch.revise(displayed,fields)
        let draft=try prepareEntity(JSONEncoder().encode(edit),access:access)
        do {
            guard draft.before==displayed,try EntityLedger(draft.after).ledger.currency==snapshot().ledger.currency
            else { throw FinanceError.stale }
            return draft
        } catch { entityDraft=nil; throw error }
    }

    func prepareSharedScenario(_ fields:[String],access:ImportSendAccess,displayed:EntityStream) throws -> EntityPreview {
        entityDraft=nil
        let edit=try EntityScenario.revise(displayed,fields)
        let draft=try prepareEntity(JSONEncoder().encode(edit),access:access)
        do {
            guard draft.before==displayed,try EntityLedger(draft.after).ledger.currency==snapshot().ledger.currency
            else { throw FinanceError.stale }
            return draft
        } catch { entityDraft=nil; throw error }
    }

    func prepareSharedPosition(_ fields:[String],access:ImportSendAccess,displayed:EntityStream) throws -> EntityPreview {
        entityDraft=nil
        let edit=try EntityPosition.preview(displayed,fields)
        let draft=try prepareEntity(JSONEncoder().encode(edit),access:access)
        do {
            guard draft.before==displayed,try EntityLedger(draft.after).ledger.currency==snapshot().ledger.currency
            else { throw FinanceError.stale }
            return draft
        } catch { entityDraft=nil; throw error }
    }

    func prepareSharedDue(_ fields:[String],access:ImportSendAccess,displayed:EntityStream) throws -> EntityPreview {
        entityDraft=nil
        let edit=try EntityDue.revise(displayed,fields)
        let draft=try prepareEntity(JSONEncoder().encode(edit),access:access)
        do {
            guard draft.before==displayed,try EntityLedger(draft.after).ledger.currency==snapshot().ledger.currency
            else { throw FinanceError.stale }
            return draft
        } catch { entityDraft=nil; throw error }
    }

    func prepareSharedClaim(_ id:String, payments:[String]?, access:ImportSendAccess, displayed:EntityStream) throws -> EntityPreview {
        entityDraft = nil
        let edit = try EntityLedger.link(displayed,advance:id,repayments:payments)
        let draft = try prepareEntity(JSONEncoder().encode(edit),access:access)
        do {
            guard draft.before == displayed, try EntityLedger(draft.after).ledger.currency == snapshot().ledger.currency
            else { throw FinanceError.stale }
            return draft
        } catch { entityDraft = nil; throw error }
    }

    func prepareSharedBudget(_ fields: [String], cancel:String = "", plans:String?=nil, names:String?=nil, access: ImportSendAccess, displayed: EntityStream) throws -> EntityPreview {
        entityDraft = nil
        let edit:EntityStream.Edit
        if let names {
            guard fields.isEmpty,cancel.isEmpty,plans==nil else { throw FinanceError.invalid }
            edit=try EntityEntry.rename(displayed,book:snapshot().bookID,text:names)
        } else if let plans {
            guard fields.isEmpty,cancel.isEmpty else { throw FinanceError.invalid }
            edit=try EntityEntry.reviseBudgets(displayed,book:snapshot().bookID,plans:EntityEntry.plans(plans))
        } else {
            edit=try EntityEntry.revisedBudget(displayed,journal:snapshot(),fields:fields,cancel:cancel)
        }
        let preview = try prepareEntity(JSONEncoder().encode(edit), access: access)
        do {
            guard preview.before == displayed else { throw FinanceError.stale }
            let ledger = try EntityLedger(preview.after)
            guard try ledger.ledger.currency == snapshot().ledger.currency else { throw FinanceError.invalid }
            return preview
        } catch { entityDraft = nil; throw error }
    }

    func prepareSharedCorrections(_ updates:[EntityEntry],access:ImportSendAccess,displayed:EntityStream) throws -> EntityPreview {
        entityDraft=nil
        guard try inspectEntities(access)==displayed else { throw FinanceError.stale }
        let edit=try EntityEntry.amendTogether(updates,in:displayed,journal:snapshot())
        let preview=try prepareEntity(JSONEncoder().encode(edit),access:access)
        do {
            guard preview.before==displayed else { throw FinanceError.stale }
            _=try EntityLedger(preview.after)
            return preview
        } catch { entityDraft=nil;throw error }
    }

    func prepareSharedEntry(_ input: EntityEntry, access: ImportSendAccess, displayed: EntityStream? = nil) throws -> EntityPreview {
        let state = try inspectEntities(access)
        if let displayed, displayed != state { throw FinanceError.stale }
        let edit = try input.edit(state, journal: snapshot())
        let preview = try prepareEntity(JSONEncoder().encode(edit), access: access)
        do {
            guard preview.before == state else { throw FinanceError.stale }
            _ = try EntityLedger(preview.after)
            return preview
        } catch { entityDraft = nil; throw error }
    }

    func cancelEntity(_ ticket: String) {
        if entityDraft?.preview.ticket == ticket { entityDraft = nil }
    }

    func prepareSharedSource(_ group: ImportSourceReview.Group, selected: String, access: ImportSendAccess) throws -> EntityPreview {
        let view = try inspectEntities(access)
        guard view.verifiedImports?.groups.contains(group) == true, !group.disputed.isEmpty else { throw FinanceError.stale }
        let id = try SourceRevision.entity(group.source)
        let parents = view.heads[id] ?? []
        let rows = group.disputed.map { [$0.operation,$0.transaction,$0.day,$0.expense,$0.funding,String($0.amount)] }
        let value = try PostingDigests.entityCanonical(JSONSerialization.data(withJSONObject: [group.source,rows,selected] as [Any]))
        let edit = EntityStream.Edit(schema_version: "1", rules_version: "1", book_id: try snapshot().bookID,
            op_id: financeID(), command_id: financeID(), kind: parents.count > 1 ? "entity.resolve" : "entity.write",
            affected_ids: [id], parents: parents, dependencies: [], body: .init(changes: [[id,"source",parents.joined(separator: ","),value]]))
        return try prepareEntity(JSONEncoder().encode(edit), access: access)
    }

    func prepareEntityChoice(_ operation: String, access: ImportSendAccess) throws -> EntityPreview {
        let view = try inspectEntities(access)
        let choices = view.heads.filter { view.conflicts.contains($0.key) && $0.value.contains(operation) }
        return try prepareCombined(choices.mapValues { _ in operation }, displayed: view, access: access)
    }

    func prepareCombined(_ choices: [String:String], displayed: EntityStream, access: ImportSendAccess) throws -> EntityPreview {
        entityDraft = nil
        let edit = try displayed.combine(choices, book: snapshot().bookID)
        let preview = try prepareEntity(JSONEncoder().encode(edit), access: access)
        do {
            guard preview.before == displayed else { throw FinanceError.stale }
            if choices.count > 1 || edit.body.changes.first?[1] == "budget", preview.after.conflicts.isEmpty, preview.after.waiting.isEmpty,
               preview.after.values.values.contains(where: { $0.kind == "preference" }) {
                _ = try EntityLedger(preview.after, isolatedSubtotal: true)
            }
            return preview
        } catch { entityDraft = nil; throw error }
    }

    func prepareEntity(_ body: Data, access: ImportSendAccess) throws -> EntityPreview {
        try prepareCheckedEntity(body,access:access,document:nil)
    }

    private func prepareCheckedEntity(_ body:Data,access:ImportSendAccess,document:String?) throws -> EntityPreview {
        guard !recoveredLocalOnly else { throw FinanceError.denied }
        entityDraft = nil
        let book = try snapshot().bookID
        let version = String(access.version)
        try access.check(session, book: book)
        guard let key = access.keys[version] else { throw FinanceError.denied }
        let record = try FinanceRecord.seal(body, owner: session.scope.owner, epoch: session.scope.epoch,
                                            version: version, key: key)
        let preview = try inboxTransaction(write: false) { inbox in
            try EntityPreview(ticket: financeID(), before: projectEntities(inbox, book: book, access: access),
                              after: projectEntities(inbox, book: book, access: access, candidate: record))
        }
        try session.authorized(writing: true) {
            let edit=try EntityStream.parse(body,book:book)
            if edit.kind=="entity.write",let row=edit.body.changes.first(where:{$0[1]=="proof"}),
               try EntityProof(book,row[0],row[3]).version != nil,document==nil { throw FinanceError.denied }
            entityDraft = (document, preview, record, access, now().advanced(by: .seconds(300)))
        }
        return preview
    }

    func confirmEntity(_ ticket: String, access: ImportSendAccess) throws -> FinanceRecord {
        defer { entityDraft = nil }
        guard let draft = entityDraft, draft.preview.ticket == ticket, draft.access === access,
              draft.expires > now() else { throw FinanceError.stale }
        if let document=draft.document {
            try access.check(session,book:draft.preview.before.bookID)
            let proofs=try EntityLedger(draft.preview.after).proofs
            let changed=proofs.filter { draft.preview.before.values[$0.key] != draft.preview.after.values[$0.key] }
            guard changed.count==1,try changed.first?.value.matches(readOriginal(document))==true else { throw FinanceError.stale }
        }
        let book = try snapshot().bookID
        try Self.publication.withLock {
            try inboxTransaction(write: true) { inbox in
                guard try projectEntities(inbox, book: book, access: access) == draft.preview.before,
                      try projectEntities(inbox, book: book, access: access, candidate: draft.record) == draft.preview.after
                else { throw FinanceError.stale }
                try Task.checkCancellation()
                try checkCurrentFile()
                try access.check(session, book: book)
                guard draft.expires > now() else { throw FinanceError.stale }
                if inbox.pendingEntities == nil { inbox.pendingEntities = [:] }
                inbox.pendingEntities?[book, default: []].append(draft.record)
                if inbox.neverOffered == nil { inbox.neverOffered = [] }
                inbox.neverOffered?.insert(draft.record.recordId)
            }
        }
        return draft.record
    }

    struct EntityDeliveryReview:Sendable {
        let ticket:String
        let records:[String]
        let remaining:Int
    }
    private var entityBatch:(ticket:String,packets:[FinanceRecord],received:Int64,expires:ContinuousClock.Instant,grant:ImportSendAccess)?
    private var deliveringEntities = false

    private func canOfferEntities(_ state: EntityStream) -> Bool {
        guard state.waiting.isEmpty, state.conflicts.isEmpty, !state.incompleteImports else { return false }
        // Generic entity streams can precede the account chart. Four-field
        // postings reference a purchase and require a checked refund total.
        for cell in state.values.values where cell.kind == "posting" {
            guard let row = try? JSONSerialization.jsonObject(with: Data(cell.value.utf8)) as? [Any] else { return false }
            if row.count == 4 { return (try? EntityLedger(state)) != nil }
        }
        return true
    }

    func cancelEntityDelivery(_ ticket:String) {
        if entityBatch?.ticket==ticket { entityBatch=nil }
    }

    func reviewEntityDelivery(limit:Int,access:ImportSendAccess) throws -> EntityDeliveryReview {
        entityBatch = nil
        guard !recoveredLocalOnly, !deliveringEntities, !sendingImport, (1...100).contains(limit) else { throw FinanceError.denied }
        try session.authorized(writing:true) {}
        let book = try snapshot().bookID
        try access.check(session,book:book)
        let box = try inboxSnapshot()
        let pending = box.pendingEntities?[book] ?? []
        guard !pending.isEmpty, box.received == box.highWater,
              canOfferEntities(try projectEntities(box,book:book,access:access)) else { throw FinanceError.stale }
        let head = Array(pending.prefix(limit))
        let ticket = financeID()
        entityBatch = (ticket,head,box.received,now().advanced(by:.seconds(300)),access)
        return EntityDeliveryReview(ticket:ticket,records:head.map { $0.recordId },remaining:pending.count-head.count)
    }

    func deliverReviewed(_ id:String,access:ImportSendAccess,transport:SyntheticFinancePull) async throws -> Int {
        let batch = entityBatch
        entityBatch = nil
        guard let batch, batch.ticket == id, access === batch.grant, !deliveringEntities else { throw FinanceError.stale }
        deliveringEntities = true
        defer { deliveringEntities = false }
        let book = try snapshot().bookID
        var cursor = batch.received, verified = 0
        for (offset,packet) in batch.packets.enumerated() {
            try Task.checkCancellation()
            try session.authorized(writing:true) {}
            try access.check(session,book:book,transport:transport)
            let inbox = try inboxSnapshot()
            guard now() < batch.expires, inbox.received == cursor, inbox.highWater == cursor,
                  (inbox.pendingEntities?[book] ?? []).starts(with:batch.packets.dropFirst(offset)) else { throw FinanceError.stale }
            let status = try await sendEntity(access:access,transport:transport,reviewed:packet)
            if status == .verified { verified += 1; continue }
            guard status == .receipt else { break }
            try access.check(session,book:book,transport:transport)
            guard now() < batch.expires else { throw FinanceError.stale }
            let progress = try await pullSynthetic(scope:session.scope,transport:transport,pageBudget:1)
            guard progress.received == progress.highWater, now() < batch.expires else { break }
            let current = try inboxSnapshot()
            guard let mark = current.entityReceipts?[book]?[packet.recordId],mark.cursor <= progress.received,
                  try await sendEntity(access:access,transport:transport,reviewed:packet) == .verified else { break }
            verified += 1
            guard progress.received == cursor+1 else { break }
            cursor = progress.received
        }
        return verified
    }

    private var backupRetirementStamp:Data?
    private func retirementStamp() throws -> Data {
        Data(SHA256.hash(data:try JSONEncoder().encode(retirementState().markers)))
    }
    private weak var retirementAccess:ImportSendAccess?
    func bindRetirementAccess(_ access:ImportSendAccess) throws {
        let book=try snapshot().bookID
        try access.check(session,book:book)
        retirementAccess=access
        try adoptRetirements(access)
    }
    private func retirementStore() throws -> OriginalRetirement.Store {
        guard let state,let sourceKey else {throw FinanceError.denied}
        return try OriginalRetirement.Store(scope:session.scope,book:state.bookID,source:sourceKey)
    }
    private func retirementState() throws -> OriginalRetirement.State {
        guard sourceKey != nil else {return .init()}
        return try retirementStore().read()
    }
    private var originalRetirementReview:(ticket:String,blob:String,action:String,references:[String],stamp:FileStamp,received:Int64,expires:ContinuousClock.Instant,access:ImportSendAccess)?
    struct RetirementReview:Sendable {let ticket,blob,action:String;let references:[String]}
    private func originalReferences(_ blob:String,access:ImportSendAccess) throws -> [String] {
        let local=try snapshot()
        let quoted="\""+blob+"\""
        var result=try local.history.values.compactMap {operation -> String? in
            let text=String(decoding:try JSONEncoder().encode(operation.command),as:UTF8.self)
            return text.contains(quoted) ? "本机操作 "+operation.id:nil
        }
        let shared=try inspectEntities(access)
        for (id,value) in shared.values where value.value.contains(blob) {result.append("共享引用 "+id+" · "+value.operation)}
        return result.sorted()
    }
    func reviewOriginalRetirement(_ blob:String,action:String,access:ImportSendAccess) throws -> RetirementReview {
        originalRetirementReview=nil
        guard ["delete","local"].contains(action),UUID(uuidString:blob)?.uuidString.lowercased()==blob else {throw FinanceError.invalid}
        let local=try snapshot(),inbox=try inboxSnapshot()
        try access.check(session,book:local.bookID)
        let known=try retirementState().forBlob(blob)
        guard inbox.received==inbox.highWater,!known.contains(where:{$0.action=="delete"}),
              action=="delete" || known.isEmpty else {throw FinanceError.stale}
        if action=="local" {_ = try readOriginal(blob)}
        let references=try originalReferences(blob,access:access)
        let ticket=financeID()
        originalRetirementReview=(ticket,blob,action,references,fileStamp,inbox.received,now().advanced(by:.seconds(300)),access)
        return RetirementReview(ticket:ticket,blob:blob,action:action,references:references)
    }
    func cancelOriginalRetirement(_ ticket:String) {if originalRetirementReview?.ticket==ticket {originalRetirementReview=nil}}
    func confirmOriginalRetirement(_ ticket:String,access:ImportSendAccess) throws {
        guard let review=originalRetirementReview,review.ticket==ticket,review.access === access else {throw FinanceError.stale}
        originalRetirementReview=nil
        let local=try snapshot(),inbox=try inboxSnapshot()
        try session.authorized(writing:true) {}
        try access.check(session,book:local.bookID)
        guard now()<review.expires,fileStamp==review.stamp,inbox.received==review.received,inbox.highWater==review.received,
              try originalReferences(review.blob,access:access)==review.references else {throw FinanceError.stale}
        if review.action=="local" {_ = try readOriginal(review.blob)}
        let marker=OriginalRetirement(owner:session.scope.owner,epoch:session.scope.epoch,book:local.bookID,
            blob:review.blob,action:review.action,device:session.scope.device,command:financeID())
        _ = try OriginalRetirement.decode(marker.raw)
        guard let key=access.keys[String(access.version)] else {throw FinanceError.denied}
        let packet=try FinanceRecord.seal(marker.raw,owner:marker.owner,epoch:marker.epoch,version:String(access.version),key:key)
        try Self.publication.withLock {
            try session.authorized(writing:true) {
                try access.whileEnabled {
                    try checkCurrentFile()
                    try retirementStore().update {registry in
                        let known=registry.forBlob(marker.blob)
                        guard !known.contains(where:{$0.action=="delete"}),marker.action=="delete" || known.isEmpty else {throw FinanceError.stale}
                        try registry.add(marker)
                        registry.pending.append(.init(marker:marker,packet:packet,references:review.references))
                    }
                }
            }
        }
        try cleanRetiredOriginals()
    }
    private func cleanRetiredOriginals() throws {
        cancelPartReview()
        let store=try originals(),registry=try retirementState()
        let roots=Set(registry.originalRoots ?? []).union([store.root.path])
        for path in roots {
            let root=URL(fileURLWithPath:path,isDirectory:true)
            guard FileManager.default.fileExists(atPath:root.path) else {continue}
            let flags=try root.resourceValues(forKeys:[.isSymbolicLinkKey,.isDirectoryKey])
            guard flags.isDirectory==true,flags.isSymbolicLink != true else {throw FinanceError.corrupt}
            for id in Set(registry.markers.map(\.blob)) where !OriginalRetirement.keep(registry.forBlob(id),device:session.scope.device) {
                let target=root.appendingPathComponent(id,isDirectory:true)
                if FileManager.default.fileExists(atPath:target.path) {try FileManager.default.removeItem(at:target)}
            }
            for name in try FileManager.default.contentsOfDirectory(atPath:root.path) where name.hasPrefix(".partial-") {
                try FileManager.default.removeItem(at:root.appendingPathComponent(name))
            }
        }
        NotificationCenter.default.post(name:.connorOriginalRetired,object:nil)
    }
    private func adoptRetirements(_ access:ImportSendAccess) throws {
        let book=try snapshot().bookID,inbox=try inboxSnapshot()
        try access.check(session,book:book)
        retirementAccess=access
        var incoming=[OriginalRetirement]()
        var cursors=[Int64]()
        for (cursor,item) in inbox.items {
            // Independently authenticated retirement controls take priority even
            // if an unrelated old business record awaits a missing key/repair.
            guard let key=access.keys[item.record.envelope.keyVersion],
                  var raw=try? item.record.open(owner:inbox.owner,epoch:inbox.epoch,key:key) else {continue}
            defer{raw.resetBytes(in:raw.indices)}
            guard let row=try? JSONSerialization.jsonObject(with:raw) as? [String],row.first=="CNFT0001" else {continue}
            let marker=try OriginalRetirement.decode(raw)
            guard marker.owner==inbox.owner,marker.epoch==inbox.epoch,item.deviceId==marker.device else {throw FinanceError.denied}
            if marker.book==book {incoming.append(marker);cursors.append(cursor)}
        }
        guard !incoming.isEmpty else {return}
        let known=try retirementState().markers
        let changed=incoming.contains(where:{!known.contains($0)})
        if changed {try Self.publication.withLock {
            try session.authorized(writing:true) {
                try access.check(session,book:book)
                try retirementStore().update {registry in
                    for marker in incoming {try registry.add(marker)}
                }
            }
        }}
        // If a crash occurred after registry publication, replay still finishes
        // the local processing cursor without issuing a second deletion intent.
        let unprocessed=cursors.filter{inbox.states[$0] != .applied}
        if !unprocessed.isEmpty {try inboxTransaction(write:true) {current in
            for cursor in unprocessed {
                guard current.items[cursor]?.record==inbox.items[cursor]?.record else {throw FinanceError.stale}
                try current.mark(cursor,as:.applied)
            }
        }}
        if changed {try cleanRetiredOriginals()}
    }
    func retryOriginalRetirements(access:ImportSendAccess,transport:SyntheticFinancePull) async throws {
        let book=try snapshot().bookID
        try access.check(session,book:book,transport:transport)
        let pending=try retirementState().pending.filter{!$0.remoteDeleted && $0.marker.device==session.scope.device}
        for original in pending {
            let packet=original.packet
            guard let key=access.keys[packet.envelope.keyVersion] else {throw FinanceError.denied}
            let grant=session
            let receipt=try await uploadSynthetic(packet,key:key,currentVersion:access.version,scope:session.scope,
                transport:transport,uncertain:true) {
                    try access.check(grant,book:book,transport:transport)
                    try grant.authorized(writing:true) {}
                }
            guard case .received(let cursor)=receipt else {throw FinanceError.stale}
            let page=try await pullSynthetic(scope:session.scope,transport:transport,pageBudget:10)
            let inbox=try inboxSnapshot()
            guard page.complete else {throw SyntheticFinancePull.Failure.transient}
            guard let echo=inbox.items[cursor],echo.record==packet,echo.deviceId==session.scope.device else {throw FinanceError.stale}
            try await transport.deleteOriginal(original.marker.blob) {
                try access.check(grant,book:book,transport:transport)
                try grant.authorized(writing:true) {}
            }
            try Self.publication.withLock {
                try access.check(session,book:book,transport:transport)
                try retirementStore().update {registry in
                    guard let index=registry.pending.firstIndex(where:{$0.packet==packet}) else {throw FinanceError.stale}
                    registry.pending[index].cursor=cursor;registry.pending[index].remoteDeleted=true
                }
            }
        }
    }

    /// Existing encrypted slots only. This pass never stages new operations or
    /// creates business operations, and never treats a missing slot as permission.
    /// An already approved import may persist its terminal manifest after all
    /// original parts have receipts, under the existing batch binding.
    func dispatchPrepared(access:ImportSendAccess,transport:SyntheticFinancePull) async throws {
        let local=try snapshot()
        try access.check(session,book:local.bookID,transport:transport)
        try await retryOriginalRetirements(access:access,transport:transport)
        guard let key,!recoveredLocalOnly else {throw FinanceError.denied}
        if !(try inboxSnapshot().pendingEntities?[local.bookID] ?? []).isEmpty {
            _ = try await sendEntity(access:access,transport:transport)
        }
        for id in local.history.keys.sorted() {
            try Task.checkCancellation()
            try session.authorized(writing:true) {}
            try access.check(session,book:local.bookID,transport:transport)
            let store=try PostingOutbox.Store(local:file,master:key,scope:session.scope,book:local.bookID,operation:id)
            if FileManager.default.fileExists(atPath:store.file.path) {
                let slot=try store.read()
                if slot.stage != .verified {_ = try await sendPosting(id,access:access,transport:transport)}
            }
        }
        for operation in local.importBatches {
            guard let binding=operation.command.walletImport?.sendBinding else {continue}
            let store=try ImportBatchOutbox.Store(local:file,master:key,binding:binding,operation:operation.id)
            guard let queue=try store.read(),!queue.complete else {continue}
            _ = try await sendImport(operation.id,access:access,transport:transport,budget:1)
        }
    }

    func sendEntity(access: ImportSendAccess, transport: SyntheticFinancePull) async throws -> PostingOutbox.Stage? {
        guard !deliveringEntities else { throw FinanceError.stale }
        return try await sendEntity(access:access,transport:transport,reviewed:nil)
    }

    private func sendEntity(access: ImportSendAccess, transport: SyntheticFinancePull, reviewed:FinanceRecord?) async throws -> PostingOutbox.Stage? {
        guard !recoveredLocalOnly else { throw FinanceError.denied }
        guard lockFD == -1, !sendingImport, !uploading else { throw FinanceError.denied }
        sendingImport = true
        defer { sendingImport = false }
        let book = try snapshot().bookID, grant = session, scope = session.scope
        try grant.authorized(writing: true) {}
        try access.check(grant, book: book, transport: transport)
        let inbox = try inboxSnapshot()
        let state = try projectEntities(inbox, book: book, access: access)
        guard let packet = inbox.pendingEntities?[book]?.first else { return nil }
        let matches = inbox.items.filter { $0.value.record.recordId == packet.recordId }
        guard matches.count <= 1 else { throw FinanceError.corrupt }
        let echo = matches.first
        if let echo {
            guard echo.value.record == packet, echo.value.deviceId == scope.device else { throw FinanceError.corrupt }
        }
        let canOffer = echo == nil && inbox.entityReceipts?[book]?[packet.recordId] == nil && canOfferEntities(state)
        if let reviewed, reviewed != packet { throw FinanceError.stale }
        guard let content = access.keys[packet.envelope.keyVersion] else { throw FinanceError.denied }
        let ledger = file, stamp = fileStamp
        let current = String(access.version)
        // Persist before any push. A crash or canceled request must keep the original ID.
        if canOffer && packet.envelope.keyVersion == current && inbox.neverOffered?.contains(packet.recordId) == true {
            try Self.publication.withLock {
                try inboxTransaction(write: true) { latest in
                    try access.check(grant, book: book, transport: transport)
                    try checkCurrentFile()
                    guard latest.pendingEntities?[book]?.first == packet,
                          latest.neverOffered?.remove(packet.recordId) != nil else { throw FinanceError.stale }
                }
            }
        }
        let sentFrom=inboxStamp
        guard case .present=sentFrom else { throw FinanceError.stale }
        let result = try await uploadSynthetic(packet, key: content, currentVersion: access.version,
                                               scope: scope, transport: transport, uncertain: true, allowPush: canOffer) {
            try access.check(grant, book: book, transport: transport)
            guard FileStamp.read(ledger) == stamp,
                  FileStamp.read(ledger.appendingPathExtension("inbox")) == sentFrom else { throw FinanceError.stale }
        }
        switch result {
        case .conflict: return .conflict
        case .needsRotation:
            // A newer grant performs lookup only. Require both authenticated absence
            // and a durable unspent first-offer marker before changing the envelope.
            guard canOffer, packet.envelope.keyVersion != current, inbox.neverOffered?.contains(packet.recordId) == true,
                  let next = access.keys[current], next != content else { return .attempted }
            var body = try packet.open(owner: scope.owner, epoch: scope.epoch, key: content)
            defer { body.resetBytes(in: body.indices) }
            let replacement = try FinanceRecord.seal(body, owner: scope.owner, epoch: scope.epoch, version: current, key: next)
            return try Self.publication.withLock {
                try inboxTransaction(write: true) { latest -> PostingOutbox.Stage in
                    try checkCurrentFile()
                    try Task.checkCancellation()
                    try access.check(grant, book: book, transport: transport)
                    guard latest.pendingEntities?[book]?.first == packet,
                          latest.entityReceipts?[book]?[packet.recordId] == nil,
                          !latest.items.values.contains(where: { $0.record.recordId == packet.recordId }),
                          latest.neverOffered?.remove(packet.recordId) != nil else { throw FinanceError.stale }
                    let before = try projectEntities(latest, book: book, access: access)
                    latest.pendingEntities?[book]?[0] = replacement
                    latest.neverOffered?.insert(replacement.recordId)
                    guard try projectEntities(latest, book: book, access: access) == before else { throw FinanceError.stale }
                    return .sealed
                }
            }
        case .received(let cursor):
            if let echo, echo.key != cursor { throw FinanceError.corrupt }
            return try Self.publication.withLock {
                try inboxTransaction(write: true) { latest -> PostingOutbox.Stage in
                    try checkCurrentFile()
                    try Task.checkCancellation()
                    try access.check(grant, book: book, transport: transport)
                    guard latest.pendingEntities?[book]?.first == packet else { throw FinanceError.stale }
                    latest.neverOffered?.remove(packet.recordId)
                    let verified = latest.received >= cursor
                    if let old = latest.entityReceipts?[book]?[packet.recordId] {
                        guard old.cursor == cursor, old.device == scope.device, !old.verified else { throw FinanceError.corrupt }
                    }
                    if latest.entityReceipts == nil { latest.entityReceipts = [:] }
                    if !verified {
                        latest.entityReceipts?[book, default: [:]][packet.recordId] =
                            .init(device: scope.device, record: packet.recordId, cursor: cursor, verified: false)
                        return .receipt
                    }
                    guard let echo = latest.items[cursor], echo.deviceId == scope.device,
                          echo.record == packet else { throw FinanceError.corrupt }
                    _ = try projectEntities(latest, book: book, access: access)
                    latest.pendingEntities?[book]?.removeFirst()
                    latest.entityReceipts?[book, default: [:]][packet.recordId] =
                        .init(device: scope.device, record: packet.recordId, cursor: cursor, verified: true)
                    return .verified
                }
            }
        default: return .attempted
        }
    }

    private var sourceTicket: ImportSourceReview.Ticket?
    private weak var backupAccess: ImportSendAccess?

    private func mixedEvidence(_ access: ImportSendAccess) throws -> FrozenEntityEvidence? {
        try adoptRetirements(access)
        let journal = try snapshot(), book = journal.bookID
        let inbox = try inboxSnapshot()
        let view = try projectEntities(inbox, book: book, access: access,allowIncomplete:true)
        let marks = try inbox.evidence(book, device: session.scope.device)
        var records = [String:FinanceRecord]()
        for item in inbox.items.values { records[item.record.recordId] = item.record }
        for packet in inbox.pendingEntities?[book] ?? [] { records[packet.recordId] = packet }
        var inputs = [FrozenEntityEvidence.Audit.Input]()
        for record in records.values.sorted(by: { $0.recordId < $1.recordId }) {
            try Task.checkCancellation()
            guard let key = access.keys[record.envelope.keyVersion] else { throw FinanceError.denied }
            let body = try record.open(owner: inbox.owner, epoch: inbox.epoch, key: key)
            guard let root = try JSONSerialization.jsonObject(with: body) as? [String:Any],
                  root["book_id"] as? String == book, let kind = root["kind"] as? String,
                  kind.hasPrefix("entity.") || kind.hasPrefix("import.") else { continue }
            inputs.append(.init(record: record.recordId, body: body))
        }
        if inputs.isEmpty { return marks }
        let reviewed = try view.waiting.isEmpty ? view.verifiedImports?.reviewedTotal(view) : nil
        let audit = FrozenEntityEvidence.Audit(inputs: inputs, reviewed: reviewed, monthCuts: inbox.monthCuts?[book])
        try audit.verify(journal)
        try access.check(session, book: book)
        return try FrozenEntityEvidence(book: book, packets: marks?.packets ?? [], receipts: marks?.receipts, audit: audit)
    }

    func confirmSharedHistory(id:String,reentered:String,includeFrozen:Bool) throws -> Data {
        try session.authorized(writing:true) {}
        let requested=backupDraft
        let access=backupAccess
        backupDraft=nil
        backupAccess=nil
        guard let draft=requested,let access,!recoveredLocalOnly,draft.id==id,draft.material==reentered,
              draft.preview.originalIDs==nil,draft.expires>now(),let evidence=draft.frozen,
              let audit=evidence.audit,try mixedEvidence(access)==evidence else { throw FinanceError.stale }
        let journal=try snapshot()
        guard journal.history.count==draft.preview.operationCount else { throw FinanceError.stale }
        _=try audit.projection(journal)
        let codec=EntityArchive(owner:session.scope.owner,epoch:session.scope.epoch,book:journal.bookID)
        let history=try audit.portableHistory()
        let file:Data
        if includeFrozen {
            file=try codec.sealFrozen(.init(history:history,packets:evidence.packets,receipts:evidence.receipts),material:reentered)
        } else {
            file=try codec.seal(history,material:reentered)
        }
        try Task.checkCancellation()
        try access.check(session,book:journal.bookID)
        try session.authorized(writing:true) { guard draft.expires>now() else { throw FinanceError.stale } }
        return file
    }

    private func accountEvidence(_ access:ImportSendAccess,includeDispatch:Bool) throws -> FrozenEntityEvidence? {
        let base=try mixedEvidence(access)
        guard includeDispatch else { return base }
        let journal=try snapshot(),scope=session.scope
        try access.check(session,book:journal.bookID)
        guard !sendingImport,!uploading,!recoveredLocalOnly,lockFD == -1,let key else { throw FinanceError.denied }
        var rows=[FrozenEntityEvidence.Dispatch]()
        let pending=Set(journal.pendingSeal)
        for op in journal.history.values.sorted(by:{ $0.id<$1.id }) {
            try Task.checkCancellation()
            if let binding=op.command.walletImport?.sendBinding {
                let store=try ImportBatchOutbox.Store(local:file,master:key,binding:binding,operation:op.id)
                guard let queue=try store.read() else { throw FinanceError.corrupt }
                try queue.verifyHistory(op,scope:scope,journal:journal,access:access)
                for (index,record) in queue.records.enumerated() {
                    let cursor=index<queue.cursors.count ? queue.cursors[index]:nil
                    let stage=cursor != nil ? "receipt":(queue.uncertain && index==queue.cursors.count ? "attempted":"sealed")
                    rows.append(.init(operation:op.id,device:binding.device,kind:queue.cancelling && index==queue.records.count-1 ? "cancel":"import",
                                      stage:stage,index:index,record:record,cursor:cursor))
                }
            } else if pending.contains(op.id) {
                let store=try PostingOutbox.Store(local:file,master:key,scope:scope,book:journal.bookID,operation:op.id)
                if FileStamp.read(store.file) == .absent { continue }
                let slot=try store.read()
                guard let content=access.keys[slot.record.envelope.keyVersion],
                      try slot.record.open(owner:scope.owner,epoch:scope.epoch,key:content)==PostingOutbox.packet(op.command,operation:op.id)
                else { throw FinanceError.corrupt }
                rows.append(.init(operation:op.id,device:scope.device,kind:"posting",stage:slot.stage.rawValue,
                                  index:0,record:slot.record,cursor:slot.cursor))
            }
        }
        guard !rows.isEmpty else { throw FinanceError.invalid }
        let result=try FrozenEntityEvidence(book:journal.bookID,packets:base?.packets ?? [],receipts:base?.receipts,
                                            audit:base?.audit,dispatch:rows)
        try result.verify(journal.bookID,owner:scope.owner,epoch:scope.epoch)
        try access.check(session,book:journal.bookID)
        return result
    }

    func beginReviewedBackup(includingOriginals: Bool, access: ImportSendAccess?,includeDispatch:Bool=false) throws -> BackupDraft {
        guard !includeDispatch || access != nil else { throw FinanceError.denied }
        let base = try beginLocalBackup(includingOriginals: includingOriginals)
        guard let access else { return base }
        backupDraft = nil
        guard !recoveredLocalOnly else { throw FinanceError.denied }
        let evidence = try accountEvidence(access,includeDispatch:includeDispatch)
        var summary = base.preview
        summary.include(evidence)
        let draft = BackupDraft(frozen: evidence, id: base.id, material: base.material, preview: summary, expires: base.expires)
        backupAccess = access
        backupDraft = draft
        return draft
    }

    private func sourceAudit(_ input: ImportSourceReview.Inputs, journal: Journal,
                             inbox: FinanceInbox) throws -> ImportSourceReview.Audit {
        guard lockFD == -1, inbox.deviceSlot?.retired != true else { throw FinanceError.denied }
        let chart = Journal(currency: journal.ledger.currency, timezone: journal.ledger.timezone,
                            accounts: journal.ledger.accounts, liquid: journal.liquid, bookID: journal.bookID)
        var keys = input.keys
        if let slot = inbox.deviceSlot {
            guard let device = input.device, device.scope == session.scope, keys.isEmpty else { throw FinanceError.denied }
            let payload = try device.unlock(slot)
            guard payload.source == sourceKey else { throw FinanceError.denied }
            for (index, key) in payload.keys.enumerated() { keys[String(index + 1)] = key }
        } else if input.device != nil { throw FinanceError.denied }
        let view = try ImportSourceReview.compare(input.deliveries, seed: chart, session: session, keys: keys)
        if let slot = inbox.deviceSlot { try input.device?.check(slot) }
        return try ImportSourceReview.Audit(review: view, history: inbox.sourceChoices?[journal.bookID] ?? [])
    }

    func inspectSources(_ input: ImportSourceReview.Inputs) throws -> ImportSourceReview.Audit {
        let journal = try snapshot()
        return try inboxTransaction(write: false) { try sourceAudit(input, journal: journal, inbox: $0) }
    }

    func previewSource(_ input: ImportSourceReview.Inputs, source: String, selected: String?) throws -> ImportSourceReview.Ticket {
        entityDraft = nil
        sourceTicket = nil
        let current = try inspectSources(input)
        guard let group = current.review.groups.first(where: { $0.source == source }), !group.disputed.isEmpty
        else { throw FinanceError.invalid }
        let parent = current.history.last { $0.source == source }?.id
        let choice = ImportSourceReview.Choice(id: financeID(), source: source, candidates: group.disputed,
                                               selected: selected, parent: parent)
        let next = try current.adding(choice)
        let ticket = ImportSourceReview.Ticket(choice: choice, before: current.total, after: next.total,
                                               expires: now().advanced(by: .seconds(300)))
        return try session.authorized(writing: true) { sourceTicket = ticket; return ticket }
    }

    func cancelSource(_ ticket: ImportSourceReview.Ticket) {
        if sourceTicket == ticket { sourceTicket = nil }
    }

    // The protected host supplies the current authenticated candidate set again on confirmation.
    func confirmSource(_ ticket: ImportSourceReview.Ticket, input: ImportSourceReview.Inputs) throws {
        defer { sourceTicket = nil }
        guard sourceTicket == ticket, ticket.expires > now() else { throw FinanceError.stale }
        let journal = try snapshot()
        try Self.publication.withLock {
            try inboxTransaction(write: true) { inbox in
                let current = try sourceAudit(input, journal: journal, inbox: inbox)
                let next = try current.adding(ticket.choice)
                guard current.total == ticket.before, next.total == ticket.after else { throw FinanceError.stale }
                try Task.checkCancellation()
                if inbox.sourceChoices == nil { inbox.sourceChoices = [:] }
                inbox.sourceChoices?[journal.bookID] = next.history
            }
        }
    }

    private var deviceDraft: DeviceSlot.Draft?

    func previewDevice(_ next: DeviceSlot, access: DeviceSlot.Access) throws -> DeviceSlot.Preview {
        deviceDraft = nil
        guard lockFD == -1, session.scope == access.scope else { throw FinanceError.denied }
        let previous = try inboxTransaction(write: false) { $0.deviceSlot }
        try access.verify(next, after: previous, source: sourceKey)
        let preview = DeviceSlot.Preview(id: financeID(), address: next.address, previous: previous?.address.version)
        return try session.authorized(writing: true) {
            deviceDraft = DeviceSlot.Draft(preview: preview, previous: previous, next: next,
                                           expires: now().advanced(by: .seconds(300)))
            return preview
        }
    }

    func confirmDevice(_ preview: DeviceSlot.Preview, access: DeviceSlot.Access) throws {
        let draft = deviceDraft
        deviceDraft = nil
        guard lockFD == -1, session.scope == access.scope, let draft, preview == draft.preview, draft.expires > now()
        else { throw FinanceError.stale }
        try Self.publication.withLock {
            try inboxTransaction(write: true) { inbox in
                guard inbox.deviceSlot == draft.previous else { throw FinanceError.stale }
                try access.verify(draft.next, after: inbox.deviceSlot, source: sourceKey)
                try Task.checkCancellation()
                inbox.deviceSlot = draft.next
            }
        }
    }

    // A trusted retirement callback disables this generation without inheriting any approval.
    func retireDevice(scope: FinanceSession.Scope) throws {
        guard lockFD == -1, session.scope == scope else { throw FinanceError.denied }
        cancel()
        try Self.publication.withLock {
            try inboxTransaction(write: true, requireExisting: true) { inbox in
                guard let slot = inbox.deviceSlot, slot.address.recipient == scope.device else { throw FinanceError.denied }
                inbox.deviceSlot = DeviceSlot(address: slot.address, package: Data(), retired: true)
            }
        }
        lock()
    }

    // The batch profile is deliberately separate from live sync. Persist the
    // book projection, pending manifest and cursor states in one inbox write.
    func stageImportRecord(scope: FinanceSession.Scope, cursor: Int64,
                           keys: [String: SymmetricKey] = [:], device: DeviceSlot.Access? = nil) throws -> ImportBatchProjection.Status {
        let seed = try snapshot()
        guard lockFD == -1, scope == session.scope, let key, cursor > 0 else { throw FinanceError.denied }
        let codec = try ImportBatchInbox.Codec(scope: scope, seed: seed, key: key)
        return try Self.publication.withLock {
            try inboxTransaction(write: true, requireExisting: true) { inbox in
                try Task.checkCancellation()
                try checkCurrentFile()
                _ = try inbox.progress(owner: scope.owner, epoch: scope.epoch)
                guard !inbox.hasPostingProjection, let record = inbox.items[cursor]?.record else { throw FinanceError.denied }
                let contentKey: SymmetricKey
                if let slot = inbox.deviceSlot {
                    guard let device, device.scope == scope, keys.isEmpty,
                          let version = Int(record.envelope.keyVersion), version > 0 else { throw FinanceError.denied }
                    let content = try device.unlock(slot)
                    guard content.source == sourceKey, version <= content.keys.count else { throw FinanceError.denied }
                    contentKey = content.keys[version - 1]
                } else {
                    guard device == nil, let supplied = keys[record.envelope.keyVersion] else { throw FinanceError.denied }
                    contentKey = supplied
                }
                var raw = try record.open(owner: scope.owner, epoch: scope.epoch, key: contentKey)
                defer { raw.resetBytes(in: raw.indices) }
                let event = try ImportBatchEvent(raw)
                guard event.header.book == seed.bookID else { throw FinanceError.denied }
                var staged = try codec.open(inbox.isolatedBatches?[seed.bookID], seed: seed)
                let status = try staged.accept(event, cursor: cursor, inbox: &inbox)
                if inbox.isolatedBatches == nil { inbox.isolatedBatches = [:] }
                inbox.isolatedBatches?[seed.bookID] = try codec.seal(staged)
                if let slot = inbox.deviceSlot { try device?.check(slot) }
                try Task.checkCancellation()
                try checkCurrentFile()
                return status
            }
        }
    }

    func importProjection(scope: FinanceSession.Scope) throws -> ImportBatchProjection {
        let seed = try snapshot()
        guard lockFD == -1, scope == session.scope, let key else { throw FinanceError.denied }
        let codec = try ImportBatchInbox.Codec(scope: scope, seed: seed, key: key)
        return try inboxTransaction(write: false, requireExisting: true) { inbox in
            guard inbox.deviceSlot?.retired != true else { throw FinanceError.denied }
            guard let bytes = inbox.isolatedBatches?[seed.bookID] else { throw FinanceError.stale }
            let projection = try codec.open(bytes, seed: seed).projection
            _ = try projection.journal.verifiedReplay()
            return projection
        }
    }

    private var approvedBatch: (preview: String, stamp: FileStamp, operation: String)?
    private var enablingPosting: ImportSendAccess?
    private var postingApproval: (id: String, access: ImportSendAccess)?
    private var enablingSend: ImportSendAccess?

    func preparePostingForSending(_ command: Mutation, access: ImportSendAccess) throws -> Preview {
        guard !recoveredLocalOnly else { throw FinanceError.denied }
        let local = try snapshot()
        guard lockFD == -1, local.history[command.requestID] == nil else { throw FinanceError.denied }
        try access.check(session, book: local.bookID)
        _ = try PostingOutbox.packet(command, operation: financeID())
        enablingPosting = access
        defer { enablingPosting = nil }
        return try prepare(command)
    }

    func sendPosting(_ id: String, access: ImportSendAccess, transport: SyntheticFinancePull) async throws -> PostingOutbox.Stage {
        guard !recoveredLocalOnly else { throw FinanceError.denied }
        guard lockFD == -1, !sendingImport, !uploading, let key else { throw FinanceError.denied }
        sendingImport = true
        defer { sendingImport = false }
        let local = try snapshot(), scope = session.scope
        try session.authorized(writing: true) {}
        try access.check(session, book: local.bookID, transport: transport)
        guard local.pendingSeal.contains(id), let operation = local.history.values.first(where: { $0.id == id }),
              let change = operation.command.changes.first, local.heads[change.txID] == id else { throw FinanceError.stale }
        let store = try PostingOutbox.Store(local: file, master: key, scope: scope, book: local.bookID, operation: id)
        var stamp = FileStamp.read(store.file)
        var slot = try store.read()
        guard case .present = stamp, stamp == FileStamp.read(store.file),
              let content = access.keys[slot.record.envelope.keyVersion] else { throw FinanceError.denied }
        var clear = try slot.record.open(owner: scope.owner, epoch: scope.epoch, key: content)
        defer { clear.resetBytes(in: clear.indices) }
        guard try clear == PostingOutbox.packet(operation.command, operation: id) else { throw FinanceError.corrupt }
        let feedStamp=inboxStamp
        if slot.stage != .verified && slot.stage != .conflict {
            try slot.checkIdentities(inboxSnapshot(),scope:scope,keys:access.keys,command:operation.command,operation:id)
            guard inboxStamp==feedStamp else { throw FinanceError.stale }
        }
        func persist(_ value: PostingOutbox) throws {
            try Self.publication.withLock {
                try session.authorized(writing: true) {
                    try access.whileEnabled {
                        try checkCurrentFile()
                        try Task.checkCancellation()
                        guard FileStamp.read(store.file) == stamp,inboxStamp==feedStamp else { throw FinanceError.stale }
                        try store.write(value)
                        stamp = FileStamp.read(store.file)
                    }
                }
            }
        }
        if slot.stage == .receipt, let cursor = slot.cursor {
            let inbox = try inboxSnapshot()
            try inbox.validateReceipt(cursor, record:slot.record, device:scope.device)
            if inbox.received >= cursor {
                guard let echo = inbox.items[cursor], echo.deviceId == scope.device,
                      echo.record == slot.record else { throw FinanceError.corrupt }
                slot.stage = .verified
                try persist(slot)
            }
            return slot.stage
        }
        if slot.stage == .conflict || slot.stage == .verified { return slot.stage }
        let attempted = slot.stage == .attempted
        if !attempted {
            slot.stage = .attempted
            try persist(slot)
        }
        let expected = stamp, ledger = file, current = fileStamp, grant = session
        let receipt = try await uploadSynthetic(slot.record, key: content, currentVersion: access.version,
                                               scope: scope, transport: transport, uncertain: attempted) {
            try access.check(grant, book: local.bookID, transport: transport)
            guard FileStamp.read(ledger) == current, FileStamp.read(store.file) == expected,
                  FileStamp.read(ledger.appendingPathExtension("inbox"))==feedStamp else { throw FinanceError.stale }
        }
        switch receipt {
        case .received(let cursor):
            try inboxSnapshot().validateReceipt(cursor, record:slot.record, device:scope.device)
            slot.stage = .receipt
            slot.cursor = cursor
        case .conflict: slot.stage = .conflict
        case .needsRotation where !attempted:
            guard let fresh = access.keys[String(access.version)], fresh != content,
                  let old = Int64(slot.record.envelope.keyVersion), old < access.version else { throw FinanceError.denied }
            slot = PostingOutbox(record: try FinanceRecord.seal(clear, owner: scope.owner, epoch: scope.epoch,
                                                                version: String(access.version), key: fresh))
        default: return slot.stage
        }
        try persist(slot)
        return slot.stage
    }
    private var sendApproval: (preview: String, access: ImportSendAccess)?

    func reviewWalletForSending(id: String, mapping: WalletMapping, access: ImportSendAccess) throws -> WalletReview {
        guard !recoveredLocalOnly else { throw FinanceError.denied }
        let local = try snapshot()
        guard lockFD == -1, local.pendingSeal.isEmpty else { throw FinanceError.denied }
        try access.check(session, book: local.bookID)
        let review = try reviewWallet(id: id, mapping: mapping)
        guard let approval = review.approval else { return review }
        cancel()
        var command = approval.command
        let scope = session.scope
        command.walletImport?.sendBinding = .init(owner: scope.owner, epoch: scope.epoch, device: scope.device,
                                                   book: local.bookID, batch: financeID(), minimumVersion: access.version)
        enablingSend = access
        defer { enablingSend = nil }
        return try WalletReview(rows: review.rows, approval: prepare(command), previous: review.previous)
    }

    private func sendSource(_ operation: String, access: ImportSendAccess)
        throws -> (ImportBatchOutbox.Store, ImportBatchOutbox) {
        let local = try snapshot()
        try access.check(session, book: local.bookID)
        guard lockFD == -1, canImportWallet(), let key, local.pendingSeal.isEmpty,
              case .present = fileStamp,
              let op = local.importBatches.first(where: { $0.id == operation }),
              let binding = op.command.walletImport?.sendBinding else { throw FinanceError.denied }
        let store = try ImportBatchOutbox.Store(local: file, master: key, binding: binding, operation: operation)
        guard let saved = try store.read() else { throw FinanceError.stale }
        let queue = try ImportBatchOutbox.prepare(op, scope: session.scope, journal: local, access: access, existing: saved)
        try checkCurrentFile()
        try session.authorized(writing: true) { try access.check(session, book: local.bookID) }
        return (store, queue)
    }

    func stagedUpload(_ operation: String, access: ImportSendAccess) throws -> ImportBatchOutbox {
        try sendSource(operation, access: access).1
    }

    private var cancellationDraft: (id: String, queue: ImportBatchOutbox, access: ImportSendAccess,
                                    expires: ContinuousClock.Instant)?

    func reviewImportCancellation(_ operation: String, access: ImportSendAccess) throws -> (id: String, received: Int) {
        cancel()
        let (_, queue) = try sendSource(operation, access: access)
        guard !sendingImport, !uploading, queue.canCancel else { throw FinanceError.stale }
        let id = financeID()
        cancellationDraft = (id, queue, access, now().advanced(by: .seconds(300)))
        return (id, queue.cursors.count)
    }

    func confirmImportCancellation(_ id: String, access: ImportSendAccess) throws {
        let draft = cancellationDraft
        cancellationDraft = nil
        guard let draft, draft.id == id, draft.access === access, !sendingImport, !uploading,
              now() < draft.expires else { throw FinanceError.stale }
        let (store, queue) = try sendSource(draft.queue.operation, access: access)
        guard queue == draft.queue else { throw FinanceError.stale }
        let feedStamp=inboxStamp
        let snapshot=try inboxSnapshot()
        try queue.validateFeed(snapshot,keys:access.keys)
        var updated = queue
        try updated.cancelUnsent(access: access)
        try updated.validateFeed(snapshot,keys:access.keys)
        try Self.publication.withLock {
            try session.authorized(writing: true) {
                try access.whileEnabled {
                    try Task.checkCancellation()
                    try checkCurrentFile()
                    guard inboxStamp==feedStamp,try store.read() == queue, now() < draft.expires else { throw FinanceError.stale }
                    try store.write(updated)
                }
            }
        }
    }

    private var sendingImport = false
    private var importChallenges = Set<String>()

    func sendImport(_ operation: String, access: ImportSendAccess, transport: SyntheticFinancePull,
                    budget: Int = 21) async throws -> ImportBatchOutbox {
        guard !recoveredLocalOnly else { throw FinanceError.denied }
        guard !sendingImport, !uploading, (1...21).contains(budget) else { throw FinanceError.denied }
        sendingImport = true
        defer { sendingImport = false }
        let local = try snapshot()
        let scope = session.scope
        try access.check(session, book: local.bookID, transport: transport)
        let (store, saved) = try sendSource(operation, access: access)
        let feedStamp=inboxStamp
        let feed=try inboxSnapshot()
        try saved.validateFeed(feed,keys:access.keys)
        guard inboxStamp==feedStamp else { throw FinanceError.stale }
        var queue = saved
        var stamp = FileStamp.read(store.file)
        guard case .present = stamp, try store.read() == saved, FileStamp.read(store.file) == stamp
        else { throw FinanceError.stale }
        func write(_ updated: ImportBatchOutbox) throws {
            try Self.publication.withLock {
                try session.authorized(writing: true) {
                    try access.whileEnabled {
                        try Task.checkCancellation()
                        try checkCurrentFile()
                        guard inboxStamp==feedStamp,FileStamp.read(store.file) == stamp else { throw FinanceError.stale }
                        try store.write(updated)
                        stamp = FileStamp.read(store.file)
                    }
                }
            }
        }
        var delivered = 0
        while !queue.complete, delivered < budget {
            if queue.cursors.count == queue.records.count {
                try queue.addManifest(scope: scope, journal: local, access: access)
                try write(queue)
            }
            let record = queue.records[queue.cursors.count]
            guard let key = access.keys[record.envelope.keyVersion], let version = Int64(record.envelope.keyVersion),
                  version <= access.version else { throw FinanceError.denied }
            let probe = queue.uncertain
            // A previous-version envelope can only be looked up. Preserve the first-offer
            // state until we actually permit an attempt under the matching version.
            if !probe && version == access.version {
                queue.markUncertain()
                try write(queue)
            }
            let expected = stamp, ledger = file, current = fileStamp, grant = session
            let receipt = try await uploadSynthetic(record, key: key, currentVersion: access.version,
                                                   scope: scope, transport: transport, uncertain: probe) {
                try access.check(grant, book: local.bookID, transport: transport)
                guard FileStamp.read(ledger) == current, FileStamp.read(store.file) == expected,
                      FileStamp.read(ledger.appendingPathExtension("inbox"))==feedStamp else { throw FinanceError.stale }
            }
            switch receipt {
            case .received(let cursor):
                try feed.validateReceipt(cursor, record:record, device:scope.device)
                try queue.acknowledge(cursor)
                delivered += 1
            case .needsRotation where !probe && version < access.version:
                // uploadSynthetic only reaches this case after lookup proved
                // the old ID absent. Keep all earlier accepted records intact.
                try queue.rotateMissing(scope: scope, access: access)
            case .conflict: throw FinanceError.corrupt
            case .needsRotation, .rejected: throw FinanceError.denied
            case .missing: throw FinanceError.stale
            }
            try write(queue)
        }
        return try session.authorized(writing: true) {
            try access.whileEnabled {
                try Task.checkCancellation()
                try checkCurrentFile()
                guard inboxStamp==feedStamp,FileStamp.read(store.file) == stamp else { throw FinanceError.stale }
                return queue
            }
        }
    }
    private var inboxStamp: FileStamp { FileStamp.read(file.appendingPathExtension("inbox")) }

    struct ImportReview: Sendable {
        let approval: Preview?
        let previous: String?
    }

    private func batchCandidate(_ batch: String, scope: FinanceSession.Scope) throws -> (Mutation, String) {
        try Task.checkCancellation()
        guard canImportWallet(), let sourceKey else { throw FinanceError.denied }
        let projected = try importProjection(scope: scope)
        return try projected.candidate(batch, local: snapshot(), sourceKey: sourceKey)
    }

    func reviewImportBatch(_ batch: String, scope: FinanceSession.Scope) throws -> ImportReview {
        cancel()
        let (command, _) = try batchCandidate(batch, scope: scope)
        if let previous = try receipt(for: command) { return ImportReview(approval: nil, previous: previous) }
        return try ImportReview(approval: prepare(command), previous: nil)
    }

    func markSyntheticInbox(_ cursor: Int64, as state: FinanceInbox.State) throws {
        try inboxTransaction(write: true) { try $0.mark(cursor, as: state) }
    }

    struct InboxReview: Sendable {
        let ticket:String
        let detail:String
    }
    private var inboxReview:(ticket:String, access:SyntheticInboxAccess, cursor:Int64?, stamp:FileStamp, expiry:ContinuousClock.Instant)?

    func reviewInbox(_ access:SyntheticInboxAccess,repair cursor:Int64?=nil) throws -> InboxReview {
        inboxReview=nil
        try session.authorized(writing:true) {}
        try access.authorized(session) {}
        guard !pulling,!repairing else { throw FinanceError.denied }
        let url=file.appendingPathExtension("inbox")
        let stamp=FileStamp.read(url)
        let box=try inboxSnapshot()
        _=try box.progress(owner:session.scope.owner,epoch:session.scope.epoch)
        let text:String
        if let cursor {
            guard let repair=access.repair,cursor>0,cursor<=box.received,let item=box.items[cursor],
                  item.deviceId != nil,access.keys[item.record.envelope.keyVersion] != nil else { throw FinanceError.denied }
            try repair.check(session,transport:access.transport)
            text="仅补送游标 \(cursor) 对应的原密文并读回核对。记录 "+item.record.recordId
        } else {
            text="从已接收游标 \(box.received) 继续，当前高水位 \(box.highWater)。仅接收一页，最多 \(access.limit) 件，不自动入账。"
        }
        guard FileStamp.read(url)==stamp,stamp != .unavailable else { throw FinanceError.stale }
        let ticket=financeID()
        inboxReview=(ticket,access,cursor,stamp,now().advanced(by:.seconds(300)))
        return InboxReview(ticket:ticket,detail:text)
    }

    func cancelInbox(_ ticket:String) {
        if inboxReview?.ticket==ticket { inboxReview=nil }
    }

    func confirmInbox(_ ticket:String,access:SyntheticInboxAccess) async throws -> String {
        guard let draft=inboxReview,draft.ticket==ticket else { throw FinanceError.stale }
        inboxReview=nil
        guard draft.access === access,now()<draft.expiry,
              draft.stamp==FileStamp.read(file.appendingPathExtension("inbox")) else { throw FinanceError.stale }
        try access.authorized(session) {}
        if let cursor=draft.cursor {
            guard let repair=access.repair else { throw FinanceError.denied }
            try await repairSynthetic(cursor:cursor,keys:access.keys,access:repair,transport:access.transport)
            return try access.authorized(session) { "补件已按原游标读回核验。" }
        }
        let page=try await pullSynthetic(scope:session.scope,transport:access.transport,limit:access.limit,pageBudget:1,grant:access)
        return try access.authorized(session) { "已接收至 \(page.received) / \(page.highWater)，请另行核对入账状态。" }
    }

    private var pulling = false
    private var uploading = false
    private var repairing = false
    private var repairTokens = Set<String>()

    // Only authenticated persisted ciphertext can be submitted to this test transport.
    func repairSynthetic(cursor: Int64, keys: [String: SymmetricKey], access: SyntheticRepairAccess,
                         transport: SyntheticFinancePull) async throws {
        guard !repairing, cursor > 0 else { throw FinanceError.denied }
        repairing = true
        defer { repairing = false }
        let url = file.appendingPathExtension("inbox")
        let stamp = FileStamp.read(url)
        func check() throws {
            try Task.checkCancellation()
            try session.authorized(writing: true) { try access.check(session, transport: transport) }
            guard case .present = stamp, FileStamp.read(url) == stamp else { throw FinanceError.stale }
        }
        try check()
        let scope = session.scope
        func original(_ inbox: FinanceInbox) throws -> FinanceInbox.Item {
            _ = try inbox.progress(owner: scope.owner, epoch: scope.epoch)
            guard cursor <= inbox.received, let item = inbox.items[cursor], item.deviceId != nil
            else { throw FinanceError.corrupt }
            return item
        }
        let item = try inboxTransaction(write: false, requireExisting: true) { try original($0) }
        guard let key = keys[item.record.envelope.keyVersion] else { throw FinanceError.denied }
        let payload = try SyntheticFinanceUpload(record: item.record, scope: scope, key: key).repair
        func challenge(_ purpose: SyntheticFinancePull.Purpose, on actor: isolated FinanceService) async throws -> String {
            try check()
            let start = now()
            let token = try await transport.challenge(purpose)
            try check()
            guard repairTokens.insert(token).inserted, now() < start.advanced(by: .seconds(120))
            else { throw FinanceError.stale }
            return token
        }
        let token = try await challenge(.repair, on: self)
        try check()
        let response = try await transport.post(.repair, token: token, body: payload)
        try check()
        let receipt = try JSONDecoder().decode([String: String].self, from: response)
        guard receipt.count == 3, receipt["recordId"] == item.record.recordId,
              receipt["cursor"] == item.cursor, receipt["status"] == "repaired" || receipt["status"] == "intact"
        else { throw FinanceError.corrupt }
        let verification = try await challenge(.pull, on: self)
        try check()
        let data = try await transport.request(verification, after: cursor - 1, through: cursor, limit: 1)
        try check()
        let page = try JSONDecoder().decode(FinanceInbox.Page.self, from: data)
        guard page.records.count == 1, !page.hasMore, page.nextCursor == item.cursor, page.highWater == item.cursor
        else { throw FinanceError.corrupt }
        try inboxTransaction(write: false, requireExisting: true) { snapshot in
            guard try original(snapshot) == item else { throw FinanceError.stale }
            // Duplicate-cursor validation checks the entire row, including
            // original sender. This temporary copy is never saved.
            try snapshot.accept(after: String(cursor - 1), data: data)
            var clear = try item.record.open(owner: scope.owner, epoch: scope.epoch, key: key)
            clear.resetBytes(in: clear.indices)
        }
        try check()
    }

    func uploadSynthetic(_ record: FinanceRecord, key: SymmetricKey, currentVersion: Int64,
                         scope: FinanceSession.Scope, transport: SyntheticFinancePull,
                         uncertain: Bool = false, allowPush: Bool = true, validate: @Sendable () throws -> Void = {}) async throws -> SyntheticFinanceUpload.Result {
        guard !recoveredLocalOnly else { throw FinanceError.denied }
        guard scope == session.scope, scope == transport.scope, !uploading,
              let version = Int64(record.envelope.keyVersion), currentVersion >= version else { throw FinanceError.denied }
        uploading = true
        defer { uploading = false }
        func check() throws {
            try Task.checkCancellation()
            try session.authorized(writing: true) {}
            try validate()
        }
        try check()
        let delivery = try SyntheticFinanceUpload(record: record, scope: scope, key: key)
        var used = Set<String>()
        func send(_ purpose: SyntheticFinancePull.Purpose, on actor: isolated FinanceService) async throws -> Data {
            try check()
            let start = now()
            let token = try await transport.challenge(purpose)
            try check()
            guard used.insert(token).inserted, now() < start.advanced(by: .seconds(120)) else { throw FinanceError.stale }
            if sendingImport, !importChallenges.insert(token).inserted { throw FinanceError.stale }
            let result = try await transport.post(purpose, token: token, body: purpose == .push ? delivery.push : delivery.lookup)
            try check()
            return result
        }
        var rotate = version != currentVersion
        var needsLookup = uncertain || rotate
        var attempts = 0
        while true {
            if needsLookup {
                // A failed or malformed lookup is never interpreted as absence.
                let receipt = try delivery.receipt(await send(.lookup, on: self))
                guard receipt == .missing else { return receipt }
                if rotate { return .needsRotation }
                if attempts == 2 { return .missing }
            }
            guard allowPush else { throw FinanceError.stale }
            attempts += 1
            do {
                let result = try delivery.result(await send(.push, on: self))
                if result != .needsRotation { return result }
                rotate = true
            } catch SyntheticFinancePull.Failure.transient {
                try check()
                try await Self.transportBackoff(attempts - 1)
                // A timeout does not prove rejection. Probe the original ID
                // before retrying these exact bytes with another challenge.
            }
            needsLookup = true
        }
    }

    private static func transportBackoff(_ attempt: Int) async throws {
        let minimum = 200 << min(max(0, attempt), 2)
        try await Task.sleep(for: .milliseconds(Int.random(in: minimum..<(2 * minimum))))
    }

    struct PullProgress: Equatable, Sendable {
        let received: Int64
        let highWater: Int64
        var complete: Bool { received == highWater }
    }

    // Integration harness only. No URLSession, account credentials, device
    // enrollment or background scheduling are available from this code path.
    func pullSynthetic(scope: FinanceSession.Scope, transport: SyntheticFinancePull,
                       limit: Int = 100, pageBudget: Int = 100, grant:SyntheticInboxAccess?=nil) async throws -> PullProgress {
        let reviewedStamp=grant.map { _ in FileStamp.read(file.appendingPathExtension("inbox")) }
        guard scope == session.scope, scope == transport.scope, !pulling,
              (1...100).contains(limit), (1...1000).contains(pageBudget) else { throw FinanceError.denied }
        pulling = true
        defer { pulling = false }
        func check() throws {
            try Task.checkCancellation()
            try session.authorized(writing: true) {}
            try grant?.authorized(session) {}
            if let reviewedStamp,FileStamp.read(file.appendingPathExtension("inbox")) != reviewedStamp { throw FinanceError.stale }
        }
        var used = Set<String>()
        for _ in 0..<pageBudget {
            try check()
            let (after, high) = try inboxTransaction(write: false) { ($0.received, $0.highWater) }
            let through = after < high ? high : nil
            var retries = 0
            while true {
                do {
                    try check()
                    let started = now()
                    let token = try await transport.challenge()
                    try check()
                    guard used.insert(token).inserted, now() < started.advanced(by: .seconds(120))
                    else { throw FinanceError.stale }
                    let data = try await transport.request(token, after: after, through: through, limit: limit)
                    try check()
                    func accept() throws -> (Int64,Int64) {
                        try inboxTransaction(write: true) { inbox in
                            guard inbox.received == after, inbox.highWater == high else { throw FinanceError.stale }
                            try inbox.accept(after: String(after), data: data)
                            guard inbox.received - after <= Int64(limit),
                                  through == nil || (inbox.highWater == through && inbox.received > after)
                            else { throw FinanceError.stale }
                            return (inbox.received, inbox.highWater)
                        }
                    }
                    let (received, barrier) = try grant?.authorized(session,accept) ?? accept()
                    if let access=retirementAccess {try adoptRetirements(access)}
                    if grant != nil || received == barrier { return PullProgress(received: received, highWater: barrier) }
                    break
                } catch SyntheticFinancePull.Failure.transient where retries < 2 {
                    try check()
                    try await Self.transportBackoff(retries)
                    retries += 1
                    // A timed-out request may already have consumed its challenge.
                }
            }
        }
        try check()
        return try inboxTransaction(write: false) {
            PullProgress(received: $0.received, highWater: $0.highWater)
        }
    }
#endif

    // Only a native host with explicit read consent may obtain this local
    // capability. Neither grants nor cards are Codable or transportable.
    final class SummaryGrant: Sendable {
        fileprivate let book: String
        fileprivate init(book: String) { self.book = book }
    }

    final class NativeReadGrant:Sendable {
        fileprivate let source:NativeRead
        fileprivate let summary:SummaryGrant
        fileprivate let revision:Int
        fileprivate let expiry:ContinuousClock.Instant
        fileprivate init(_ source:NativeRead,_ summary:SummaryGrant,_ revision:Int,_ expiry:ContinuousClock.Instant) {
            self.source=source
            self.summary=summary
            self.revision=revision
            self.expiry=expiry
        }
    }
    private struct ReadState {
        var grant:NativeReadGrant
        var consumed=false
        var card:String?
        var result:NativeRead.Result?
        var cursor:String?
        var offset=0
        var filter:Data?
    }
    private var nativeRead:ReadState?

    func authorizeReadFromNativeView(_ source:NativeRead,grant:SummaryGrant,revision:Int) throws -> NativeReadGrant {
        let journal=try snapshot()
        guard grant===summaryGrant,grant.book==journal.bookID,revision==journal.history.count else { throw FinanceError.stale }
        try source.validate(journal)
        let token=NativeReadGrant(source,grant,revision,now().advanced(by:.seconds(300)))
        nativeRead=ReadState(grant:token)
        return token
    }
    private func checkRead(_ grant:NativeReadGrant) throws {
        try session.authorized {
            guard !Task.isCancelled,nativeRead?.grant===grant,grant.summary===summaryGrant,grant.expiry>now(),
                  grant.summary.book==state?.bookID,grant.revision==state?.history.count else { throw FinanceError.stale }
        }
    }
    func requestNativeRead(_ raw:Data,grant:NativeReadGrant) -> BookingStatus {
        guard var item=nativeRead,item.grant===grant,!item.consumed else { return BookingStatus() }
        do {
            try checkRead(grant)
            item.consumed=true
            item.result=try grant.source.render(raw,snapshot(),cursor:item.cursor,offset:item.offset,filter:&item.filter)
            try checkRead(grant)
            item.card=financeID()
            nativeRead=item
            return BookingStatus(ref:item.card,selectedTool:grant.source.tool)
        } catch { nativeRead=nil;return BookingStatus() }
    }
    func openNativeRead(_ ref:String,grant:NativeReadGrant) throws -> NativeRead.Result {
        try checkRead(grant)
        guard var item=nativeRead,item.card==ref,let result=item.result else { throw FinanceError.denied }
        _=try snapshot()
        try checkRead(grant)
        item.card=nil
        item.result=nil
        item.cursor=result.next
        item.offset+=max(0,result.lines.count-1)
        nativeRead=result.next==nil ? nil:item
        return result
    }
    func authorizeNextRead(_ cursor:String,grant:NativeReadGrant) throws {
        try checkRead(grant)
        guard nativeRead?.cursor==cursor,nativeRead?.card==nil,nativeRead?.consumed==true else { throw FinanceError.denied }
        nativeRead?.consumed=false
    }

    func checkMonthGrant(_ grant:SummaryGrant) throws {
        try session.authorized {
            guard grant===summaryGrant,grant.book==state?.bookID else { throw FinanceError.denied }
        }
    }
    func selectedReport(_ id:String,grant:SummaryGrant) throws -> MonthReport {
        try checkMonthGrant(grant)
        guard let report=try snapshot().reports.first(where:{ $0.id==id }),report.bookID==grant.book else { throw FinanceError.stale }
        try checkMonthGrant(grant)
        return report
    }

    private struct SummaryCard {
        let revision: Int
        let expires: ContinuousClock.Instant
        let report: Statement
    }

    // This is the only ordinary-channel payload. No dynamic text, raw errors,
    // account identifiers or data-derived values can be encoded into it.
    struct SummaryStatus: Encodable, Sendable {
        enum Status: String, Encodable, Sendable { case READY, LOCKED, SCOPE_DENIED, UNAVAILABLE }
        let status: Status
        let action: String?
        let card_ref: String?

        fileprivate init(_ status: Status) {
            self.status = status
            action = status == .READY ? "finance.summary" : nil
            card_ref = status == .READY ? financeID() : nil
        }
    }

    func authorizeSummaryFromNativeView(scope: FinanceSession.Scope, book: String) throws -> SummaryGrant {
        try session.authorized {
            guard scope == session.scope, state?.bookID == book else { throw FinanceError.denied }
            revokeSummaryAccess()
            let grant = SummaryGrant(book: book)
            summaryGrant = grant
            return grant
        }
    }

    func revokeSummaryAccess() {
        nativeRead=nil
        #if FINANCE_ISOLATED_TESTS
        revokeInference()
        #endif
        cards.removeAll()
        summaryGrant = nil
        fxQuestion = nil
        localQuestion = nil
    }

    #if FINANCE_ISOLATED_TESTS
    private(set) var summaryReads = 0
    private var injectedError: String?
    func failSummaryForTesting(_ text: String) { injectedError = text }
    #endif

    private var fxQuestion: (ticket:String, report:String, metric:MonthReport.FXMetric, book:String, revision:Int, expires:ContinuousClock.Instant)?

    func authorizeFXFromNativeView(_ report:MonthReport, revision:Int, metric:MonthReport.FXMetric = .difference) throws -> String {
        fxQuestion = nil
        localQuestion = nil
        let journal = try snapshot()
        guard journal.bookID == report.bookID, journal.history.count == revision,
              journal.history[report.id]?.command.report == report,
              report.explain(metric) != nil,
              !Task.isCancelled else { throw FinanceError.stale }
        return try session.authorized {
            let ticket = financeID()
            fxQuestion = (ticket,report.id,metric,journal.bookID,revision,now().advanced(by:.seconds(60)))
            return ticket
        }
    }

    func oneTimeFXAnswer(_ ticket:String) throws -> String {
        guard let grant = fxQuestion, grant.ticket == ticket else { throw FinanceError.denied }
        fxQuestion = nil
        let journal = try snapshot()
        guard journal.bookID == grant.book, journal.history.count == grant.revision,
              let snapshot = journal.history[grant.report]?.command.report,
              let result = snapshot.explain(grant.metric) else { throw FinanceError.stale }
        return try session.authorized {
            try checkCurrentFile()
            guard !Task.isCancelled, now() < grant.expires else { throw FinanceError.stale }
            return result
        }
    }

    private var localQuestion: (ticket: String, metric: LocalMetric, month: String, book: String,
                                revision: Int, expires: ContinuousClock.Instant)?

    func authorizeLocalQuestionFromNativeView(_ metric: LocalMetric, month: String, book: String, revision: Int) throws -> String {
        localQuestion = nil
        fxQuestion = nil
        let journal = try snapshot()
        guard journal.bookID == book, journal.history.count == revision, !Task.isCancelled,
              validDate(month + "-01") else { throw FinanceError.stale }
        return try session.authorized {
            let ticket = financeID()
            localQuestion = (ticket,metric,month,book,revision,now().advanced(by: .seconds(60)))
            return ticket
        }
    }

    func oneTimeLocalAnswer(_ ticket: String) throws -> LocalMetric.Answer {
        guard let request = localQuestion, request.ticket == ticket else { throw FinanceError.denied }
        localQuestion = nil
        let journal = try snapshot()
        guard journal.bookID == request.book, journal.history.count == request.revision,
              request.expires > now(), !Task.isCancelled else { throw FinanceError.stale }
        let value = try request.metric.answer(journal, month: request.month)
        return try session.authorized {
            guard request.expires > now(), state?.history.count == request.revision, !Task.isCancelled else { throw FinanceError.stale }
            try checkCurrentFile()
            return value
        }
    }

    func requestSummary(scope: FinanceSession.Scope, book: String, grant: SummaryGrant?) -> SummaryStatus {
        do {
            try session.authorized {}
            guard let grant, grant === summaryGrant, scope == session.scope, grant.book == book,
                  let state, state.bookID == book else { return SummaryStatus(.SCOPE_DENIED) }
            let start = now()
            cards = cards.filter { $0.value.expires > start }
            guard !Task.isCancelled, cards.count < 128 else { return SummaryStatus(.UNAVAILABLE) }
            #if FINANCE_ISOLATED_TESTS
            summaryReads += 1
            if let injectedError {
                throw NSError(domain: injectedError, code: 1, userInfo: [NSLocalizedDescriptionKey: injectedError])
            }
            #endif
            let result = try report()
            return try session.authorized {
                let expires = start.advanced(by: .seconds(300))
                guard !Task.isCancelled, now() < expires else { return SummaryStatus(.UNAVAILABLE) }
                let reply = SummaryStatus(.READY)
                guard let ref = reply.card_ref else { return SummaryStatus(.UNAVAILABLE) }
                cards[ref] = SummaryCard(revision: state.history.count, expires: expires, report: result)
                return reply
            }
        } catch FinanceError.locked { return SummaryStatus(.LOCKED) }
        catch { return SummaryStatus(.UNAVAILABLE) }
    }

    func summaryForNativeView(_ ref: String, scope: FinanceSession.Scope, book: String,
                              grant: SummaryGrant) throws -> Statement {
        try session.authorized {
            guard grant === summaryGrant, grant.book == book, scope == session.scope,
                  let state, state.bookID == book, let card = cards[ref], card.revision == state.history.count,
                  card.expires > now() else { throw FinanceError.denied }
            return card.report
        }
    }

    func report() throws -> Statement {
        // snapshot always verifies the current session and the encrypted file identity.
        let current = try snapshot()
        let revision = current.history.count
        if let cached = confirmedStatement, cached.revision == revision {
            return try session.authorized { cached.value }
        }
        let value = try current.summary()
        return try session.authorized {
            try checkCurrentFile()
            confirmedStatement = (revision, value)
            return value
        }
    }

    final class ExportGrant:@unchecked Sendable {
        fileprivate let alias:String
        fileprivate let ticket:JournalCSV.Ticket
        fileprivate let target:CSVSaveTarget
        fileprivate var used=false
        fileprivate var reference:String?
        fileprivate var reviewed=false
        fileprivate init(_ alias:String,_ ticket:JournalCSV.Ticket,_ target:CSVSaveTarget) {
            self.alias=alias
            self.ticket=ticket
            self.target=target
        }
    }

    struct ExportStatus:Encodable,Sendable {
        let status:String
        let card_ref:String?
        let action:String?
        fileprivate init(_ ref:String?=nil) {
            status=ref==nil ? "DENIED":"READY"
            card_ref=ref
            action=ref==nil ? nil:"finance.export.prepare"
        }
    }

    func authorizeExportFromNativeView(alias:String,options:JournalCSV,book:String,revision:Int,target:CSVSaveTarget) throws -> ExportGrant {
        let allowed:Set<JournalCSV.Column>=[.date,.category,.account,.amount,.currency]
        guard session.csvExportEnabled,BookingIntent.validID(alias),Set(options.columns).isSubset(of:allowed)
        else { throw FinanceError.denied }
        return try ExportGrant(alias,previewCSV(options,book:book,revision:revision),target)
    }

    func requestExport(_ data:Data,grant:ExportGrant) -> ExportStatus {
        guard grant.ticket === pendingCSV,!grant.used else { return ExportStatus() }
        grant.used=true
        do {
            try PostingDigests.checkStringObject(data)
            let options=grant.ticket.options
            let current=try snapshot()
            guard session.csvExportEnabled,grant.ticket.expires>now(),current.bookID==grant.ticket.book,
                  current.history.count==grant.ticket.revision,!Task.isCancelled,
                  let root=try JSONSerialization.jsonObject(with:data) as? [String:Any],root.count==2,
                  root["tool"] as? String=="finance.export.prepare",let args=root["arguments"] as? [String:Any],
                  args.count==4,args["book_id"] as? String==grant.alias,args["masking"] as? String==options.mode.rawValue,
                  args["range"] as? [String:String]==["from":options.from,"to_exclusive":options.until],
                  args["columns"] as? [String]==options.columns.map(\.rawValue)
            else { throw FinanceError.denied }
            return try session.authorized {
                let ref=financeID()
                grant.reference=ref
                return ExportStatus(ref)
            }
        } catch { cancelCSV(grant.ticket);return ExportStatus() }
    }

    func reviewExportFromNativeView(_ ref:String,grant:ExportGrant) throws -> String {
        let current=try snapshot()
        let ticket=grant.ticket
        guard ticket === pendingCSV,grant.reference==ref,ticket.expires>now(),current.bookID==ticket.book,
              current.history.count==ticket.revision,session.csvExportEnabled,!Task.isCancelled else { throw FinanceError.stale }
        let options=ticket.options
        let risk=options.mode == .masked ? "部分脱敏，日期仅保留月份，分类和账户替换为 ***。":"完整明文。"
        let columns=options.columns.map(\.rawValue).joined(separator:"、")
        return try session.authorized {
            grant.reviewed=true
            return "\(options.from)（含）至 \(options.until)（不含） · \(ticket.rows) 行分录 · \(columns)\n"+risk+"所选金额、币种仍是明文。仅保存到已选目标。"
        }
    }

    func confirmExportFromNativeView(_ ref:String,grant:ExportGrant) throws {
        guard grant.ticket === pendingCSV,grant.reference==ref,grant.reviewed else { throw FinanceError.denied }
        grant.reference=nil
        try confirmCSVFromNativeView(grant.ticket,target:grant.target)
    }

    func previewCSV(_ options: JournalCSV, book: String, revision: Int) throws -> JournalCSV.Ticket {
        pendingCSV?.invalidate()
        pendingCSV = nil
        let journal = try snapshot()
        guard journal.bookID == book, journal.history.count == revision else { throw FinanceError.stale }
        var report = try options.generate(in: journal)
        defer { report.bytes.resetBytes(in: report.bytes.indices) }
        return try session.authorized {
            guard !Task.isCancelled else { throw FinanceError.stale }
            let ticket = JournalCSV.Ticket(options: options, rows: report.rows, book: book, revision: revision,
                                           expires: now().advanced(by: .seconds(300)))
            pendingCSV = ticket
            return ticket
        }
    }

    func cancelCSV(_ ticket: JournalCSV.Ticket) {
        ticket.invalidate()
        if ticket === pendingCSV { pendingCSV = nil }
    }

    func confirmCSVFromNativeView(_ ticket: JournalCSV.Ticket, target: CSVSaveTarget) throws {
        guard ticket === pendingCSV else { throw FinanceError.stale }
        pendingCSV = nil
        defer { ticket.invalidate() }
        let journal = try snapshot()
        guard session.csvExportEnabled else { throw FinanceError.denied }
        guard ticket.expires > now(), ticket.book == journal.bookID, ticket.revision == journal.history.count
        else { throw FinanceError.stale }
        var output = try ticket.options.generate(in: journal)
        defer { output.bytes.resetBytes(in: output.bytes.indices) }
        try session.authorized {
            guard !Task.isCancelled, output.rows == ticket.rows, ticket.expires > now() else { throw FinanceError.stale }
            try ticket.consume()
            try target.write(output.bytes)
        }
    }

    func cancel() {
        #if FINANCE_ISOLATED_TESTS
        cancelPeriodReport()
        #endif
        walletRefunds=nil
        incompletePayments=nil
        nativeRead=nil
        selectedReference=nil
        selectedGrant=nil
        #if FINANCE_ISOLATED_TESTS
        inboxReview=nil
        cancelPartReview()
        originalGrant=nil
        #endif
        fxQuestion = nil
        localQuestion = nil
        #if FINANCE_ISOLATED_TESTS
        entityDraft = nil
        entityBatch = nil
        backupAccess = nil
        sourceTicket = nil
        deviceDraft = nil
        #endif
        switchDraft = nil
        #if FINANCE_ISOLATED_TESTS
        postingApproval = nil
        sendApproval = nil
        cancellationDraft = nil
        approvedBatch = nil
        #endif
        revokeBookingDraft()
        pendingCSV?.invalidate()
        pendingCSV = nil
        #if FINANCE_ISOLATED_TESTS
        revokeInference()
        #endif
        selectedMail?.revoke()
        selectedMail = nil
        originalExport = nil
        originalDraft = nil
        portableDraft = nil
        restoreDraft = nil
        backupDraft = nil
        pending = nil
        walletFile = nil
        preflight = nil
    }

    struct OriginalPreview: Sendable {
        let id: String
        let byteCount: Int
        let partCount: Int
        var reuseID: String?
        var independentCopy = false
    }

    private struct OriginalStore {
        let root: URL
        let scope: FinanceBlob.Scope
        let contentKey: SymmetricKey
        #if FINANCE_ISOLATED_TESTS
        var retired:[OriginalRetirement]=[]
        var device=""
        #endif

        func directory(_ id: String) throws -> URL {
            guard UUID(uuidString: id)?.uuidString.lowercased() == id else { throw FinanceError.invalid }
            #if FINANCE_ISOLATED_TESTS
            let marks=retired.filter{$0.blob==id}
            guard OriginalRetirement.permits(marks,device:device,network:false) else {throw FinanceError.denied}
            #endif
            return root.appendingPathComponent(id, isDirectory: true)
        }

        func readFile(_ url: URL, limit: Int) throws -> Data {
            let info = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey])
            guard info.isRegularFile == true, info.isSymbolicLink != true,
                  let size = info.fileSize, size <= limit else { throw FinanceError.corrupt }
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            guard let bytes = try handle.read(upToCount: limit + 1), bytes.count == size else {
                throw FinanceError.corrupt
            }
            return bytes
        }

        func receiver(_ folder: URL, id: String, metadataOnly: Bool = false) throws -> FinanceBlob.Receiver {
            #if FINANCE_ISOLATED_TESTS
            let marks=retired.filter{$0.blob==id}
            guard OriginalRetirement.permits(marks,device:device,network:false) else {throw FinanceError.denied}
            #endif
            guard try folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
                throw FinanceError.corrupt
            }
            let header = try readFile(folder.appendingPathComponent("metadata"), limit: 1 << 20)
            let label=folder.appendingPathComponent("version")
            let version=FileManager.default.fileExists(atPath:label.path)
                ? String(decoding:try readFile(label,limit:20),as:UTF8.self) : "1"
            let actual=try FinanceBlob.Scope(owner:scope.owner,epoch:scope.epoch,version:version)
            var receiver = try FinanceBlob.Receiver(blobId: id, sealedMetadata: header, scope: actual, contentKey: contentKey)
            guard receiver.missing.count <= 64 else { throw FinanceError.invalid }
            if metadataOnly { return receiver }
            for i in receiver.missing {
                guard let raw = try? readFile(folder.appendingPathComponent(String(i)), limit: 1 << 20),
                      let part = try? JSONDecoder().decode(FinanceBlob.Part.self, from: raw),
                      part.index == String(i) else { continue }
                try? receiver.receive(part)
            }
            return receiver
        }

        func match(_ bytes: Data) throws -> String? {
            let manager = FileManager.default
            guard manager.fileExists(atPath: root.path) else { return nil }
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            for id in try manager.contentsOfDirectory(atPath: root.path).sorted()
                where UUID(uuidString: id)?.uuidString.lowercased() == id {
                try Task.checkCancellation()
                #if FINANCE_ISOLATED_TESTS
                if retired.contains(where:{$0.blob==id}) {continue}
                #endif
                let folder = try directory(id)
                let header = try receiver(folder, id: id, metadataOnly: true)
                if header.matches(bytes, digest: digest) {
                    guard try receiver(folder, id: id).read() == bytes else { throw FinanceError.corrupt }
                    return id
                }
            }
            return nil
        }

        func commit(_ package: FinanceBlob.Package, reuse: String?, independent: Bool = false) throws {
            #if FINANCE_ISOLATED_TESTS
            guard !retired.contains(where:{$0.blob==package.blobId}) else {throw FinanceError.denied}
            #endif
            if !independent {
                var candidate = try FinanceBlob.Receiver(blobId: package.blobId, sealedMetadata: package.sealedMetadata,
                                                         scope: scope, contentKey: contentKey)
                for part in package.parts { try candidate.receive(part) }
                var bytes = try candidate.read()
                defer { bytes.resetBytes(in: bytes.indices) }
                guard try match(bytes) == reuse else { throw FinanceError.stale }
                if reuse != nil { return }
            }
            try save(package)
        }

        func save(_ package: FinanceBlob.Package) throws {
            let manager = FileManager.default
            let target = try directory(package.blobId)
            let stage = root.appendingPathComponent(".stage-" + financeID(), isDirectory: true)
            try manager.createDirectory(at: stage, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
            defer { try? manager.removeItem(at: stage) }
            try package.sealedMetadata.write(to: stage.appendingPathComponent("metadata"), options: .atomic)
            if let version=package.parts.first?.envelope.keyVersion,version != "1" {
                try Data(version.utf8).write(to:stage.appendingPathComponent("version"),options:.atomic)
            }
            for part in package.parts {
                try JSONEncoder().encode(part).write(to: stage.appendingPathComponent(part.index), options: .atomic)
            }
            _ = try receiver(stage, id: package.blobId).read()
            try manager.moveItem(at: stage, to: target)
        }
    }

    #if FINANCE_ISOLATED_TESTS
    static func publishBranch(_ session: FinanceSession, _ body: () throws -> Void) throws {
        try publication.withLock { try session.authorized(writing: true, body) }
    }

    func installBranch(_ documents: [String: Data]) throws {
        let store = try originals()
        for (id, data) in documents {
            if try !retirementState().forBlob(id).isEmpty {continue}
            let package = try FinanceBlob.seal(data, scope: store.scope, contentKey: store.contentKey, originalID: id)
            try session.authorized(writing: true) { try store.commit(package, reuse: nil, independent: true) }
            guard try readOriginal(id) == data else { throw FinanceError.corrupt }
        }
    }

    func verifyBranch(_ expected: [String]) throws -> BackupSummary {
        try verifiedBranchSnapshot(expected).summary
    }

    // Only reuse the authenticated projection inside this single read. Never cache it across edits.
    func verifiedBranchSnapshot(_ expected: [String]) throws -> (summary:BackupSummary,journal:Journal,view:EntityStream?) {
        let ids = try originalIDs()
        guard Set(expected).isSubset(of: ids) else { throw FinanceError.corrupt }
        for id in ids { _ = try readOriginal(id) }
        let journal=try snapshot().verifiedReplay()
        var summary = try BackupSummary(journal: journal, sourceAvailable: sourceKey?.bitCount == 256,
                                        epoch: session.scope.epoch, olderEpoch: false, originalIDs: ids)
        let view=try frozenEvidence?.audit?.projection(journal)
        summary.include(frozenEvidence)
        guard summary.missingDocuments.isEmpty, summary.historicalMissing.isEmpty, !summary.missingMappings,
              !summary.missingSourceKey else { throw FinanceError.denied }
        try session.authorized {}
        return (summary,journal,view)
    }
    #endif

    private func originals() throws -> OriginalStore {
        guard let state, let key else { throw FinanceError.locked }
        let context = try JSONEncoder().encode(["finance_original_local_v1", session.scope.owner,
                                                session.scope.epoch, state.bookID])
        let name = SHA256.hash(data: context).map { String(format: "%02x", $0) }.joined()
        let scope = try FinanceBlob.Scope(owner: session.scope.owner, epoch: session.scope.epoch, version: "1")
        let derived = HKDF<SHA256>.deriveKey(inputKeyMaterial: key, salt: binding, info: context, outputByteCount: 32)
        let root = file.deletingLastPathComponent().appendingPathComponent("originals-" + name, isDirectory: true)
        if FileManager.default.fileExists(atPath: root.path),
           try root.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true { throw FinanceError.corrupt }
        #if FINANCE_ISOLATED_TESTS
        if sourceKey != nil {
            let registry=try retirementStore()
            if !(try registry.read().originalRoots ?? []).contains(root.path) {
                try registry.update {state in state.originalRoots=Array(Set(state.originalRoots ?? []).union([root.path])).sorted()}
            }
        }
        let retired=try retirementState()
        if FileManager.default.fileExists(atPath:root.path) {
            for id in Set(retired.markers.map(\.blob)) where !OriginalRetirement.keep(retired.forBlob(id),device:session.scope.device) {
                let target=root.appendingPathComponent(id,isDirectory:true)
                if FileManager.default.fileExists(atPath:target.path) {try FileManager.default.removeItem(at:target)}
            }
        }
        return OriginalStore(root:root,scope:scope,contentKey:derived,retired:retired.markers,device:session.scope.device)
        #else
        return OriginalStore(root: root, scope: scope, contentKey: derived)
        #endif
    }

    func cancelOriginal(_ id: String) {
        #if FINANCE_ISOLATED_TESTS
        if originalGrant?.0==id { originalGrant=nil }
        #endif
        if originalDraft?.preview.id == id { originalDraft = nil }
    }

    func acceptsMail(_ mail: FinanceSelectedMail) -> Bool {
        let scope = session.scope
        return (mail.attachment == nil || mail.attachment?.book == state?.bookID) && scope.owner == mail.owner && scope.epoch == mail.epoch && scope.session == mail.sessionID &&
            [mail.sender, mail.mailbox].allSatisfy { !$0.isEmpty && $0.utf8.count <= 320 &&
                $0.rangeOfCharacter(from: .controlCharacters) == nil } &&
            (try? session.authorized(writing: true) { try mail.checked { true } }) == true
    }

    func authorizeSelectedMail(_ mail: FinanceSelectedMail) async throws -> OriginalPreview {
        try await authorizeSelectedMail(mail,selection:nil)
    }

    private func authorizeSelectedMail(_ mail:FinanceSelectedMail,selection:SelectionGrant?) async throws -> OriginalPreview {
        guard acceptsMail(mail), selectedMail == nil else { throw FinanceError.denied }
        cancel()
        selectedGrant=selection
        selectedMail = mail
        do {
            let read = try mail.takeReader()
            let current = session
            var bytes = try await Task { @MainActor in
                try current.authorized(writing: true) { try mail.checked {} }
                return try await read()
            }.value
            try Task.checkCancellation()
            defer { bytes.resetBytes(in: bytes.indices) }
            guard selectedMail === mail, acceptsMail(mail) else { throw FinanceError.denied }
            try mail.checkData(bytes)
            let store = try originals()
            let package = try FinanceBlob.seal(bytes, scope: store.scope, contentKey: store.contentKey)
            let reuse = try store.match(bytes)
            try session.authorized(writing: true) { try mail.stage(package, reuse: reuse) }
            return OriginalPreview(id: package.blobId, byteCount: bytes.count, partCount: package.parts.count, reuseID: reuse)
        } catch {
            revokeSelectedMail(mail)
            throw error
        }
    }

    func revokeSelectedMail(_ mail: FinanceSelectedMail) {
        mail.revoke()
        if selectedMail === mail { selectedMail = nil }
    }

    func confirmSelectedMail(_ mail: FinanceSelectedMail, id: String) throws {
        guard selectedMail === mail else { throw FinanceError.denied }
        defer { revokeSelectedMail(mail) }
        try session.authorized(writing: true) {
            if let selectedGrant { try checkSelection(selectedGrant) }
            try mail.commit(id) { try originals().commit($0, reuse: $1) }
        }
    }

    func preparePickedOriginal(_ url: URL) throws -> OriginalPreview {
        try session.authorized(writing: true) {}
        guard url.isFileURL, url.startAccessingSecurityScopedResource() else { throw FinanceError.denied }
        defer { url.stopAccessingSecurityScopedResource() }
        let data = try originals().readFile(url, limit: 16 << 20)
        return try prepareOriginal(data)
    }

    func prepareOriginal(_ bytes: Data, independentCopy: Bool = false) throws -> OriginalPreview {
        cancel()
        try session.authorized(writing: true) {}
        guard (1...(16 << 20)).contains(bytes.count) else { throw FinanceError.invalid }
        let store = try originals()
        let package = try FinanceBlob.seal(bytes, scope: store.scope, contentKey: store.contentKey)
        let preview = OriginalPreview(id: package.blobId, byteCount: bytes.count, partCount: package.parts.count,
                                      reuseID: independentCopy ? nil : try store.match(bytes), independentCopy: independentCopy)
        try session.authorized(writing: true) {
            originalDraft = (preview, package, nil, now().advanced(by: .seconds(300)))
        }
        return preview
    }

    #if FINANCE_ISOLATED_TESTS
    private var originalGrant:(String,ImportSendAccess)?
    func prepareVersionedOriginal(_ bytes:Data,access:ImportSendAccess) throws -> OriginalPreview {
        cancel()
        guard !recoveredLocalOnly,(1...(16<<20)).contains(bytes.count) else { throw FinanceError.denied }
        let book=try snapshot().bookID
        try access.check(session,book:book)
        let store=try originals()
        let identity=try FinanceBlob.Scope(owner:store.scope.owner,epoch:store.scope.epoch,version:String(access.version))
        let package=try FinanceBlob.seal(bytes,scope:identity,contentKey:store.contentKey)
        let preview=OriginalPreview(id:package.blobId,byteCount:bytes.count,partCount:package.parts.count,reuseID:nil,independentCopy:true)
        try session.authorized(writing:true) {
            try access.check(session,book:book)
            originalGrant=(preview.id,access)
            originalDraft=(preview,package,nil,now().advanced(by:.seconds(300)))
        }
        return preview
    }
    #endif

    func confirmOriginal(_ id: String) throws {
        try commitOriginal(id,proofRestore:false)
    }

    private func commitOriginal(_ id:String,proofRestore:Bool) throws {
        try session.authorized(writing: true) {
            if let selectedGrant { try checkSelection(selectedGrant) }
            guard let draft = originalDraft, draft.preview.id == id, draft.expires > now(),
                  (draft.evidence != nil) == proofRestore else {
                throw FinanceError.stale
            }
            #if FINANCE_ISOLATED_TESTS
            guard !proofRestore || frozenEvidence == draft.evidence else { throw FinanceError.stale }
            if let grant=originalGrant,grant.0==id {
                originalGrant=nil
                originalDraft=nil
                guard let book=state?.bookID else { throw FinanceError.locked }
                try grant.1.check(session,book:book)
                try grant.1.whileEnabled {
                    try originals().commit(draft.package,reuse:nil,independent:true)
                }
                return
            }
            #endif
            try originals().commit(draft.package, reuse: draft.preview.reuseID, independent: draft.preview.independentCopy)
            originalDraft = nil
        }
    }

    struct OriginalExport: Sendable {
        let id: String
        let originalID: String
        let claim: ClaimDocument?
        let material: String
        fileprivate let expires: ContinuousClock.Instant
    }

    private func originalPrefix() throws -> Data {
        guard let book = state?.bookID, UUID(uuidString: book)?.uuidString.lowercased() == book else {
            throw FinanceError.invalid
        }
        let scope = try originals().scope
        return Data("CNFO0001\n\(scope.owner)\n\(scope.epoch)\n\(book)\n".utf8)
    }

    struct ClaimDocument: Sendable, Equatable {
        let revision, claim, blob: String
    }

    private func validateClaimDocument(_ item: ClaimDocument?, id: String) throws {
        guard let item else { return }
        let journal = try snapshot()
        guard item.blob == id, journal.claimRevisionID == item.revision,
              try journal.currentClaims().staleTransactions.isEmpty,
              journal.history[item.revision]?.command.claims?.claims.contains(where: {
                  $0.id == item.claim && $0.documents.contains(id)
              }) == true else { throw FinanceError.stale }
    }

    func beginOriginalExport(_ id: String, claim: ClaimDocument? = nil) throws -> OriginalExport {
        cancel()
        try session.authorized(writing: true) {}
        try validateClaimDocument(claim, id: id)
        let header = try originalPrefix()
        let data = try readOriginal(id)
        guard data.count + header.count <= 16 << 20 else { throw FinanceError.invalid }
        let draft = OriginalExport(id: financeID(), originalID: id, claim: claim, material: BackupContainer.newRecoveryMaterial(),
                                   expires: now().advanced(by: .seconds(300)))
        try session.authorized(writing: true) { originalExport = draft }
        return draft
    }

    func confirmOriginalExport(_ id: String, reentered: String) throws -> Data {
        try session.authorized(writing: true) {}
        guard let draft = originalExport, draft.id == id, draft.expires > now(),
              draft.material == reentered else { throw FinanceError.stale }
        originalExport = nil
        try validateClaimDocument(draft.claim, id: draft.originalID)
        let payload = try originalPrefix() + readOriginal(draft.originalID)
        let encrypted = try BackupContainer.seal(payload, material: draft.material)
        try session.authorized(writing: true) {
            guard draft.expires > now() else { throw FinanceError.stale }
        }
        return encrypted
    }

    #if FINANCE_ISOLATED_TESTS
    func prepareProofOriginal(_ archive:Data,material:String,proof id:String) throws -> OriginalPreview {
        cancel()
        try session.authorized(writing:true) {}
        guard recoveredLocalOnly,let audit=frozenEvidence?.audit else { throw FinanceError.denied }
        let view=try audit.projection(snapshot())
        guard let proof=try EntityLedger(view).proofs[id] else { throw FinanceError.invalid }
        let header=try originalPrefix()
        var payload=try BackupContainer.open(archive,material:material)
        defer { payload.resetBytes(in:payload.indices) }
        guard payload.starts(with:header),proof.matches(payload.dropFirst(header.count)) else { throw FinanceError.invalid }
        let preview=try prepareOriginal(Data(payload.dropFirst(header.count)),independentCopy:true)
        originalDraft?.evidence=frozenEvidence
        return preview
    }

    func confirmProofOriginal(_ id:String) throws {
        try checkCurrentFile()
        try commitOriginal(id,proofRestore:true)
    }
    #endif

    func prepareOriginalRestore(_ archive: Data, material: String) throws -> OriginalPreview {
        cancel()
        try session.authorized(writing: true) {}
        let header = try originalPrefix()
        let payload = try BackupContainer.open(archive, material: material)
        guard payload.count > header.count, payload.starts(with: header) else { throw FinanceError.denied }
        return try prepareOriginal(Data(payload.dropFirst(header.count)), independentCopy: true)
    }

    func originalIDs() throws -> [String] {
        try session.authorized {
            let store = try originals()
            guard FileManager.default.fileExists(atPath: store.root.path) else { return [] }
            return try FileManager.default.contentsOfDirectory(atPath: store.root.path)
                .filter { UUID(uuidString: $0)?.uuidString.lowercased() == $0 }.sorted()
        }
    }

    #if FINANCE_ISOLATED_TESTS
    struct PartReview: Sendable {
        let ticket, document:String
        let upload:Bool
        let total:Int
        let missing:[Int]
    }
    private var partReview:(PartReview,SyntheticPartAccess,ContinuousClock.Instant,ImportSendAccess,FinanceRecord?)?
    private var partTransfer:SyntheticPartAccess?
    private struct NoticeStamp:Sendable {
        let file:URL
        let value:FileStamp
        func check() throws {
            guard case .present=value,FileStamp.read(file)==value else { throw FinanceError.stale }
        }
    }
    private var noticeStamp:NoticeStamp?

    func cancelPartReview(ticket:String) {
        guard partReview?.0.ticket==ticket || transferTicket==ticket else { return }
        cancelPartReview()
    }

    private var transferTicket:String?
    func cancelPartReview() {
        noticeStamp=nil
        partReview?.1.revoke()
        partReview=nil
        partTransfer?.revoke()
    }

    func preparePartTransfer(_ id:String,upload:Bool,activeDeviceKey:Data,access:ImportSendAccess) throws -> PartReview {
        try adoptRetirements(access)
        guard try OriginalRetirement.permits(retirementState().forBlob(id),device:session.scope.device,network:true) else {throw FinanceError.denied}
        try access.check(session,book:snapshot().bookID)
        guard !recoveredLocalOnly,partTransfer==nil,activeDeviceKey.count==32 else { throw FinanceError.denied }
        cancelPartReview()
        return try session.authorized(writing:true) {
            let store=try originals()
            let file=try store.receiver(store.directory(id),id:id)
            if upload {
                guard !file.downloadOnly else { throw FinanceError.denied }
                _=try file.read()
            }
            else if file.missing.isEmpty { throw FinanceError.stale }
            let review=PartReview(ticket:financeID(),document:id,upload:upload,total:file.transferCount,missing:file.missing)
            let grant=SyntheticPartAccess(session,activeDeviceKey:activeDeviceKey,blobID:id,upload:upload)
            partReview=(review,grant,now().advanced(by:.seconds(300)),access,nil)
            return review
        }
    }

    private func partialSlot(_ record:FinanceRecord,_ index:String,store:OriginalStore) throws -> URL {
        let fields=["finance-original-slot-v1",record.recordId,record.envelope.keyVersion,record.envelope.nonce,record.envelope.ciphertext,index]
        let digest=HMAC<SHA256>.authenticationCode(for:try JSONEncoder().encode(fields),using:store.contentKey)
        let name=digest.map { String(format:"%02x",$0) }.joined()
        return store.root.appendingPathComponent(".partial-"+name)
    }

    private func checkpointPart(_ part:FinanceBlob.Part,record:FinanceRecord,permission:SyntheticPartAccess,
                                access:ImportSendAccess,expiry:ContinuousClock.Instant) throws {
        guard permission===partTransfer,expiry>now(),let book=state?.bookID else { throw FinanceError.stale }
        try access.check(session,book:book)
        try session.authorized(writing:true) {
            try access.whileEnabled {
                try Task.checkCancellation()
                let store=try originals()
                try FileManager.default.createDirectory(at:store.root,withIntermediateDirectories:true,
                                                        attributes:[.posixPermissions:0o700])
                let url=try partialSlot(record,part.index,store:store)
                try JSONEncoder().encode(part).write(to:url,options:.atomic)
            }
        }
    }

    private func remoteOriginal(_ record:FinanceRecord,_ access:ImportSendAccess) throws -> FinanceBlob.Receiver {
        guard let book=state?.bookID,let key=access.keys[record.envelope.keyVersion] else { throw FinanceError.denied }
        try access.check(session,book:book)
        let scope=try FinanceBlob.Scope(owner:session.scope.owner,epoch:session.scope.epoch,version:record.envelope.keyVersion)
        var remote=try FinanceBlob.Receiver(remote:record,scope:scope,book:book,content:key)
        guard try OriginalRetirement.permits(retirementState().forBlob(remote.transferID),device:session.scope.device,network:true) else {throw FinanceError.denied}
        let folder=try originals().directory(remote.transferID)
        guard !FileManager.default.fileExists(atPath:folder.path) else { throw FinanceError.duplicate }
        let store=try originals()
        for i in remote.missing {
            let url=try partialSlot(record,String(i),store:store)
            guard let raw=try? store.readFile(url,limit:1<<20),
                  let part=try? JSONDecoder().decode(FinanceBlob.Part.self,from:raw),part.index==String(i) else { continue }
            try? remote.receive(part)
        }
        return remote
    }

    func prepareNotice(_ packet:FinanceRecord,displayed:EntityStream,access:ImportSendAccess) throws -> PartReview {
        cancelPartReview()
        let url=file.appendingPathExtension("inbox")
        let stamp=NoticeStamp(file:url,value:.read(url))
        let current=try inspectEntities(access)
        guard displayed==current,current.originalOffers.values.contains(packet) else { throw FinanceError.stale }
        try stamp.check()
        let draft=try prepareManifestDownload(packet,activeDeviceKey:access.noticeSigner(session,book:current.bookID),access:access)
        do { try stamp.check() } catch { cancelPartReview(); throw error }
        noticeStamp=stamp
        return draft
    }

    func prepareManifestDownload(_ packet:FinanceRecord,activeDeviceKey:Data,access:ImportSendAccess) throws -> PartReview {
        guard !recoveredLocalOnly,partTransfer==nil,activeDeviceKey.count==32 else { throw FinanceError.denied }
        cancelPartReview()
        return try session.authorized(writing:true) {
            let remote=try remoteOriginal(packet,access)
            let id=remote.transferID
            let review=PartReview(ticket:financeID(),document:id,upload:false,total:remote.transferCount,missing:remote.missing)
            let grant=SyntheticPartAccess(session,activeDeviceKey:activeDeviceKey,blobID:id,upload:false)
            partReview=(review,grant,now().advanced(by:.seconds(300)),access,packet)
            return review
        }
    }

    func confirmPartTransfer(_ ticket:String,transport:SyntheticFinancePull) async throws {
        guard let (review,grant,expiry,access,remote)=partReview else { throw FinanceError.stale }
        partReview=nil
        let origin=noticeStamp
        noticeStamp=nil
        defer { grant.revoke(); partTransfer=nil; transferTicket=nil }
        try origin?.check()
        guard review.ticket==ticket,expiry>now(),partTransfer==nil,!recoveredLocalOnly else { throw FinanceError.stale }
        partTransfer=grant
        transferTicket=ticket
        let id=review.document
        var file=try session.authorized(writing:true) {
            if let remote { return try remoteOriginal(remote,access) }
            let store=try originals()
            return try store.receiver(store.directory(id),id:id)
        }
        guard file.missing==review.missing,file.transferCount==review.total else { throw FinanceError.stale }
        let book=try snapshot().bookID, owner=session, clock=now
        try await transport.transfer(&file,upload:review.upload,permission:grant,activeVersion:{
            try access.check(owner,book:book,transport:transport)
            try origin?.check()
            guard clock()<expiry else { throw FinanceError.stale }
            return String(access.version)
        },checkpoint:{ part in
            try origin?.check()
            if let remote { try await self.checkpointPart(part,record:remote,permission:grant,access:access,expiry:expiry) }
        })
        try Task.checkCancellation()
        try grant.check(transport,id,review.upload)
        guard expiry>now() else { throw FinanceError.stale }
        let store=try originals()
        if let remote {
            let package=try file.localCopy(store.contentKey)
            try session.authorized(writing:true) {
                try access.whileEnabled {
                    try Task.checkCancellation()
                    guard expiry>now() else { throw FinanceError.stale }
                    try origin?.check()
                    try store.save(package)
                    for part in package.parts {
                        if let url=try? partialSlot(remote,part.index,store:store) { try? FileManager.default.removeItem(at:url) }
                    }
                }
            }
            return
        }
        var current=try store.receiver(store.directory(id),id:id)
        guard current.missing==review.missing,current.transferCount==review.total else { throw FinanceError.stale }
        for index in review.missing { try current.receive(file.verifiedPart(index)) }
        for index in 0..<review.total {
            guard try current.verifiedPart(index)==file.verifiedPart(index) else { throw FinanceError.stale }
        }
        _=try current.read()
        for index in review.missing {
            try Task.checkCancellation()
            try access.check(session,book:book,transport:transport)
            try grant.check(transport,id,false)
            guard now()<expiry else { throw FinanceError.stale }
            try repairOriginal(id,part:file.verifiedPart(index))
        }
        try session.authorized(writing:true) {}
    }
    #endif

    func missingOriginalParts(_ id: String) throws -> [Int] {
        try session.authorized {
            let store = try originals()
            return try store.receiver(store.directory(id), id: id).missing
        }
    }

    func readOriginal(_ id: String) throws -> Data {
        try session.authorized {
            let store = try originals()
            return try store.receiver(store.directory(id), id: id).read()
        }
    }

    func repairOriginal(_ id: String, part: FinanceBlob.Part) throws {
        try session.authorized(writing: true) {
            let store = try originals()
            let folder = try store.directory(id)
            var receiver = try store.receiver(folder, id: id)
            guard let i = Int(part.index), receiver.missing.contains(i) else { throw FinanceError.denied }
            try receiver.receive(part)
            if receiver.missing.isEmpty { _ = try receiver.read() }
            try JSONEncoder().encode(part).write(to: folder.appendingPathComponent(part.index), options: .atomic)
        }
    }

    func canImportWallet() -> Bool {
        (try? session.authorized(writing: true) { sourceKey?.bitCount == 256 }) == true
    }

    func pickWallet(_ url: URL) throws -> WalletSelection {
        cancel()
        guard canImportWallet() else { throw FinanceError.denied }
        return try selectWallet(StatementCSV.readPickedWallet(url))
    }

    #if FINANCE_ISOLATED_TESTS
    func syntheticWallet(_ data: Data) throws -> WalletSelection { try selectWallet(data) }
    #endif

    private func selectWallet(_ bytes: Data) throws -> WalletSelection {
        cancel()
        guard canImportWallet() else { throw FinanceError.denied }
        let selection = try StatementCSV.inspectWallet(bytes)
        try session.authorized(writing: true) { walletFile = (selection, bytes) }
        return selection
    }

    private func checkpoint<T>(_ action: (WalletPreflight.Store) throws -> T) throws -> T {
        try Self.publication.withLock {
            try session.authorized(writing: true) {
                try checkCurrentFile()
                guard let key, let state, sourceKey?.bitCount == 256 else { throw FinanceError.denied }
                let store = try WalletPreflight.Store(ledger: file, scope: session.scope, book: state.bookID, key: key)
                return try action(store)
            }
        }
    }

    func pausedWallet() throws -> WalletPreflight.Progress? {
        try checkpoint { try $0.read()?.progress }
    }

    func beginWalletCheck(id: String, mapping: WalletMapping) throws -> WalletPreflight.Progress {
        guard canImportWallet(), let sourceKey, let (selection, bytes) = walletFile,
              selection.id == id, selection.wallet == .wechat, preflight == nil,
              Set(mapping.channels.keys).isSubset(of: selection.channels) else { throw FinanceError.denied }
        let saved = try checkpoint { try $0.read() }
        let work = try WalletPreflight(selection: id, bytes: bytes, mapping: mapping, key: sourceKey, saved: saved)
        try checkpoint {
            try Task.checkCancellation()
            try $0.write(work.checkpoint, replacing: saved)
        }
        preflight = work
        return work.checkpoint.progress
    }

    func checkWalletPage(_ current: WalletPreflight.Progress) throws -> WalletPreflight.Progress {
        guard var work = preflight, work.checkpoint.progress == current, let sourceKey,
              let (selection, bytes) = walletFile, selection.id == work.selection else { throw FinanceError.stale }
        try Task.checkCancellation()
        let next = try work.next(bytes: bytes, journal: snapshot(), key: sourceKey)
        try checkpoint {
            try Task.checkCancellation()
            try $0.write(next, replacing: work.checkpoint)
        }
        work.checkpoint = next
        preflight = work
        return next.progress
    }

    func pauseWalletCheck(_ id: String) throws {
        guard preflight?.checkpoint.progress.id == id else { throw FinanceError.stale }
        preflight = nil
        walletFile = nil
    }

    func cancelWalletCheck(_ id: String) throws {
        try checkpoint { store in
            guard let saved = try store.read(), saved.progress.id == id else { throw FinanceError.stale }
            try store.write(nil, replacing: saved)
        }
        if preflight?.checkpoint.progress.id == id { preflight = nil; walletFile = nil }
    }

    func finishWalletCheck(_ current: WalletPreflight.Progress) throws -> WalletReview {
        guard let work = preflight, work.checkpoint.progress == current, current.complete,
              try pausedWallet() == current else { throw FinanceError.stale }
        preflight = nil
        do {
            try Task.checkCancellation()
            // Full preview sees the latest journal and duplicates spanning pages.
            let result = try reviewWallet(id: work.selection, mapping: work.mapping)
            try checkpoint {
                try Task.checkCancellation()
                try $0.write(nil, replacing: work.checkpoint)
            }
            return result
        } catch { cancel(); throw error }
    }

    func reviewPaymentStatus(_ item:PaymentStatus) throws -> Preview {
        let list=incompletePayments
        cancel()
        guard canImportWallet(),let list,ContinuousClock.now<list.expires,list.items.contains(item),
              let sourceKey,item.proof==PaymentStatus.proof(item.key,source:sourceKey)
        else { throw FinanceError.stale }
        return try prepare(Mutation(requestID:financeID(),bookID:snapshot().bookID,currency:.CNY,changes:[],paymentStatus:item))
    }

    func reviewWalletRefund(_ key:String,asset:String,liability:String) throws -> Preview {
        let list=walletRefunds
        cancel()
        guard canImportWallet(),let sourceKey,let list,ContinuousClock.now<list.expires,
              let item=list.items.first(where:{ $0.key==key }) else { throw FinanceError.stale }
        let journal=try snapshot()
        guard list.revision==journal.history.count,journal.ledger.currency == .CNY else { throw FinanceError.stale }
        let proof=StatementCSV.RefundCandidate.proof(key,source:sourceKey)
        let row=try Posting(id:financeID(),business_date:item.day,
                            entries:[Entry(asset,item.amount),Entry(liability,-item.amount)],strong_key:key,
                            refundHold:RefundHold(liability,sourceProof:proof))
        return try prepare(Mutation(requestID:financeID(),bookID:journal.bookID,currency:.CNY,
                                    changes:[Revision(txID:row.id,parent:nil,replacement:row)]))
    }

    func reviewWallet(id: String, mapping: WalletMapping) throws -> WalletReview {
        guard preflight == nil else { throw FinanceError.stale }
        guard canImportWallet(), let sourceKey, let (selection, bytes) = walletFile,
              selection.id == id, Set(mapping.channels.keys).isSubset(of: selection.channels)
        else { throw FinanceError.denied }
        let journal = try snapshot()
        let rows = try StatementCSV.walletPreview(bytes, sourceAccount: mapping.sourceAccount, channels: mapping.channels,
                                                  expense: mapping.expense, journal: journal, sourceKey: sourceKey)
        guard mapping.valid(in: journal) else { throw FinanceError.invalid }
        let digest = try mapping.digest(using: sourceKey)
        let previous = journal.history.values.first {
            $0.command.walletImport?.fileHash == rows.preview.fileHash && $0.command.walletImport?.mapping == digest
        }?.id
        var command = rows.preview.command
        command.bankEvidence = rows.evidence.isEmpty ? nil : rows.evidence
        command.walletImport = WalletReceipt(fileHash: rows.preview.fileHash, version: selection.wallet.version,
                                            mapping: digest, revision: journal.history.count, added: rows.added, savedMapping: mapping)
        let approval = try rows.added.isEmpty && command.bankEvidence == nil ? nil : prepare(command)
        try session.authorized(writing: true) {}
        walletFile = nil
        incompletePayments=rows.incomplete.isEmpty ? nil : (rows.incomplete,ContinuousClock.now.advanced(by:.seconds(300)))
        walletRefunds=rows.refunds.isEmpty ? nil : (rows.refunds,journal.history.count,ContinuousClock.now.advanced(by:.seconds(300)))
        return WalletReview(rows: rows, approval: approval, previous: previous)
    }

    private func entityEvidence(_ book: String) throws -> FrozenEntityEvidence? {
        #if FINANCE_ISOLATED_TESTS
        if recoveredLocalOnly { return frozenEvidence }
        guard FileManager.default.fileExists(atPath: file.appendingPathExtension("inbox").path) else { return nil }
        return try inboxSnapshot().evidence(book, device: session.scope.device)
        #else
        return nil
        #endif
    }

    struct BackupDraft: Sendable {
        fileprivate let frozen: FrozenEntityEvidence?
        let id, material: String
        let preview: BackupSummary
        fileprivate let expires: ContinuousClock.Instant
    }

    func beginLocalBackup(includingOriginals: Bool = false) throws -> BackupDraft {
        cancel()
        try session.authorized(writing: true) {}
        let journal = try snapshot().verifiedReplay()
        var ids = try includingOriginals ? originalIDs() : nil
        #if FINANCE_ISOLATED_TESTS
        let retired=Set(try retirementState().markers.map(\.blob))
        ids=ids?.filter{!retired.contains($0)}
        #endif
        guard (ids?.count ?? 0) <= 4096 else { throw FinanceError.invalid }
        var info = try BackupSummary(journal: journal, sourceAvailable: sourceKey?.bitCount == 256,
                                     epoch: session.scope.epoch, olderEpoch: false, originalIDs: ids)
        let evidence = try entityEvidence(journal.bookID)
        info.include(evidence)
        let draft = BackupDraft(frozen: evidence, id: financeID(), material: BackupContainer.newRecoveryMaterial(),
                                preview: info, expires: now().advanced(by: .seconds(300)))
        #if FINANCE_ISOLATED_TESTS
        backupRetirementStamp=try retirementStamp()
        #endif
        try session.authorized(writing: true) { backupDraft = draft }
        return draft
    }

    func confirmLocalBackup(id: String, reentered: String) throws -> Data {
        try session.authorized(writing: true) {}
        guard let draft = backupDraft, draft.id == id, draft.expires > now(), draft.material == reentered,
              let state, state.history.count == draft.preview.operationCount else { throw FinanceError.stale }
        portableDraft = nil
        restoreDraft = nil
        backupDraft = nil
        #if FINANCE_ISOLATED_TESTS
        defer { backupAccess = nil;backupRetirementStamp=nil }
        guard try backupRetirementStamp==retirementStamp() else {throw FinanceError.stale}
        if (draft.frozen?.audit != nil || draft.frozen?.dispatch != nil) && !recoveredLocalOnly {
            guard let backupAccess, try accountEvidence(backupAccess,includeDispatch:draft.frozen?.dispatch != nil) == draft.frozen else { throw FinanceError.stale }
        } else {
            guard try entityEvidence(state.bookID) == draft.frozen else { throw FinanceError.stale }
        }
        #else
        guard try entityEvidence(state.bookID) == draft.frozen else { throw FinanceError.stale }
        #endif
        #if FINANCE_ISOLATED_TESTS
        let markers=try retirementState().markers.map {try JSONDecoder().decode([String].self,from:$0.raw)}
        let payload = try AppleBackup(scope:session.scope,journal:snapshot(),sourceKey:sourceKey,frozen:draft.frozen,retirements:markers)
        #else
        let payload = try AppleBackup(scope: session.scope, journal: state, sourceKey: sourceKey, frozen: draft.frozen)
        #endif
        var archive = try BackupContainer.seal(JSONEncoder().encode(payload), material: draft.material)
        if let ids = draft.preview.originalIDs {
            #if FINANCE_ISOLATED_TESTS
            let retired=Set(try retirementState().markers.map(\.blob))
            guard try ids == originalIDs().filter({!retired.contains($0)}) else {throw FinanceError.stale}
            #else
            guard try ids == originalIDs() else { throw FinanceError.stale }
            #endif
            let body = try OriginalBundle.encode(archive: archive, ids: ids) { try readOriginal($0) }
            let outer = try BackupContainer.seal(body, material: draft.material)
            guard !archive[8..<20].elementsEqual(outer[8..<20]) else { throw FinanceError.corrupt }
            archive = outer
        }
        try session.authorized(writing: true) {
            guard now() < draft.expires else { throw FinanceError.stale }
        }
        return archive
    }

    struct RestoreDraft: Sendable {
        let id: String
        let preview: BackupSummary
    }

    private var restores: RestoreStore { RestoreStore(local: file, binding: binding) }

    private func portableStore(writing: Bool = false) throws -> PortableRestore {
        try session.authorized(writing: writing) {}
        try checkCurrentFile()
        guard let key, let state else { throw FinanceError.locked }
        return PortableRestore(local: file, session: session, book: state.bookID, key: key)
    }

    func preparePortable(epoch: String, ring: Data, ledger: Data, material: String) throws -> PortableReview {
        cancel()
        let id = financeID()
        let preview = try portableStore(writing: true).preview(id, epoch: epoch, ring: ring, ledger: ledger, material: material)
        try session.authorized(writing: true) {
            portableDraft = (id, epoch, Data(SHA256.hash(data: ring)), false, false, now().advanced(by: .seconds(300)))
        }
        return preview
    }

    func confirmPortable(_ id: String, ring: Data, ledger: Data, material: String,
                         originals: [String: URL]) throws -> PortableReview {
        try publishPortable(id, ring: ring, ledger: ledger, material: material, source: .files(originals))
    }

    func preparePortableParts(epoch: String, ring: Data, ledger: Data, material: String,
                              directory: URL) throws -> PortableInspection {
        try prepareGroup(epoch: epoch, ring: ring, ledger: ledger, material: material, source: .parts(directory), picked: false)
    }

    func inspectFolder(_ folder: PortableFolder, epoch: String, material: String) throws -> PortableInspection {
        cancel()
        let store = try portableStore(writing: true)
        return try folder.access { url in
            let (ring, ledger, source) = try store.folderInput(url, format: folder.format)
            return try prepareGroup(epoch: epoch, ring: ring, ledger: ledger, material: material, source: source, picked: true)
        }
    }

    func cancelPortable(_ id: String) {
        if portableDraft?.id == id { portableDraft = nil }
    }

    func confirmFolder(_ id: String, folder: PortableFolder, material: String) throws -> PortableReview {
        guard portableDraft?.id == id, portableDraft?.picked == true else { throw FinanceError.stale }
        defer { portableDraft = nil }
        let store = try portableStore(writing: true)
        return try folder.access { url in
            let (ring, ledger, source) = try store.folderInput(url, format: folder.format)
            return try publishPortable(id, ring: ring, ledger: ledger, material: material, source: source, picked: true)
        }
    }

    private func prepareGroup(epoch: String, ring: Data, ledger: Data, material: String,
                              source: PortableRestore.Source, picked: Bool) throws -> PortableInspection {
        cancel()
        let id = financeID()
        let result = try portableStore(writing: true).previewGroup(id, epoch: epoch, ring: ring, ledger: ledger,
                                                                  material: material, source: source) {
            try Task.checkCancellation()
            try session.authorized(writing: true) {}
            try checkCurrentFile()
        }
        return try session.authorized(writing: true) {
            if result.ready {
                let parts: Bool
                if case .parts = source { parts = true } else { parts = false }
                portableDraft = (id, epoch, Data(SHA256.hash(data: ring)), parts, picked, now().advanced(by: .seconds(300)))
            }
            return result
        }
    }

    func confirmPortableParts(_ id: String, ring: Data, ledger: Data, material: String,
                              directory: URL) throws -> PortableReview {
        try publishPortable(id, ring: ring, ledger: ledger, material: material, source: .parts(directory))
    }

    private func publishPortable(_ id: String, ring: Data, ledger: Data, material: String,
                                 source: PortableRestore.Source, picked: Bool = false) throws -> PortableReview {
        let draft = portableDraft
        portableDraft = nil
        let parts: Bool
        if case .parts = source { parts = true } else { parts = false }
        guard let draft, draft.parts == parts, draft.picked == picked, draft.id == id, now() < draft.expires,
              draft.ring.elementsEqual(SHA256.hash(data: ring))
        else { throw FinanceError.stale }
        return try portableStore(writing: true).commit(id, epoch: draft.epoch, ring: ring, ledger: ledger,
                                                       material: material, source: source, capacity: restoreCapacity) {
            try checkCurrentFile()
            guard !Task.isCancelled, now() < draft.expires else { throw FinanceError.stale }
        }
    }

    func portableIDs() throws -> [String] {
        let ids = try portableStore().ids()
        return try session.authorized { ids }
    }

    func portableSlots() throws -> [PortableSlot] {
        let slots = try portableStore().slots()
        return try session.authorized { slots }
    }

    func openPortable(_ id: String, epoch: String, material: String) throws -> PortableReview {
        try portableStore().open(id, epoch: epoch, material: material)
    }

    func previewLocalBackup(_ archive: Data, material: String) throws -> BackupSummary {
        try prepareReadOnlyRestore(archive, material: material).preview
    }

    func prepareReadOnlyRestore(_ archive: Data, material: String) throws -> RestoreDraft {
        cancel()
        try session.authorized {}
        var bytes = try BackupContainer.open(archive, material: material)
        var originals: [String: Data]?
        if bytes.starts(with: OriginalBundle.magic) {
            let bundle = try OriginalBundle.decode(bytes)
            guard !archive.dropFirst(8).prefix(12).elementsEqual(bundle.archive[8..<20]) else {
                throw FinanceError.corrupt
            }
            bytes = try BackupContainer.open(bundle.archive, material: material)
            originals = bundle.documents
        }
        let payload = try JSONDecoder().decode(AppleBackup.self, from: bytes)
        var preview = try payload.inspect(scope: session.scope)
        if let originals {
            guard payload.journal.bookID == state?.bookID else { throw FinanceError.denied }
            preview = try BackupSummary(journal: payload.journal, sourceAvailable: !preview.missingSourceKey,
                                        epoch: preview.epoch, olderEpoch: preview.olderEpoch,
                                        originalIDs: originals.keys.sorted())
            preview.include(payload.frozen)
        }
        let id = financeID()
        let sealed = try restores.seal(payload.journal, epoch: preview.epoch, material: material, id: id, originals: originals, frozen: payload.frozen, archiveDigest: Data(SHA256.hash(data:archive)))
        try session.authorized { restoreDraft = (id, sealed, now().advanced(by: .seconds(300)), [:]) }
        return RestoreDraft(id: id, preview: preview)
    }

    func prepareSupplement(target: String, material: String, donor: String, donorMaterial: String) throws -> RestoreDraft {
        cancel()
        try session.authorized(writing: true) {}
        let id = financeID()
        let result = try restores.supplement(target: target, material: material, donor: donor, donorMaterial: donorMaterial,
                                            scope: session.scope, book: snapshot().bookID, id: id)
        try session.authorized(writing: true) {
            restoreDraft = (id, result.sealed, now().advanced(by: .seconds(300)), result.inputs)
        }
        return RestoreDraft(id: id, preview: result.preview)
    }

    func confirmReadOnlyRestore(id: String) throws {
        try session.authorized(writing: true) {}
        guard let draft = restoreDraft, draft.id == id, now() < draft.expires else { throw FinanceError.stale }
        portableDraft = nil
        restoreDraft = nil
        try restores.commit(id: id, sealed: draft.sealed, capacity: restoreCapacity) { publish in
            try restores.verifyInputs(draft.inputs)
            try session.authorized(writing: true) {
                guard now() < draft.expires else { throw FinanceError.stale }
                try publish()
            }
        }
    }

    #if FINANCE_ISOLATED_TESTS
    func assembleStored(_ id:String, original:Data, material:String) throws -> Data {
        try session.authorized(writing:true) {}
        let bundle = try restores.assemble(id,original:original,scope:session.scope,book:snapshot().bookID,material:material)
        try session.authorized(writing:true) {}
        return bundle
    }
    #endif

    func readOnlyCopies() throws -> [String] {
        try session.authorized { try restores.ids() }
    }

    // A session-only inspection selection. Never replace the live journal or retain recovery material.
    private struct Selection: Equatable {
        let id: String
        let digest: Data
    }
    private var selectedCopy: Selection?
    private var previousCopy: Selection?
    private var switchDraft: (id: String, next: Selection, rollback: Bool, expires: ContinuousClock.Instant)?

    func endCopyReview() {
        selectedCopy = nil
        previousCopy = nil
        switchDraft = nil
    }

    func previewCopySwitch(id: String, material: String, rollback: Bool = false) throws -> RestoreDraft {
        cancel()
        try session.authorized(writing: true) {}
        guard id != selectedCopy?.id else { throw FinanceError.stale }
        let (view, digest) = try restores.selection(id, material: material, scope: session.scope, book: snapshot().bookID)
        let next = Selection(id: id, digest: digest)
        guard !rollback || next == previousCopy else { throw FinanceError.stale }
        let ticket = financeID()
        try session.authorized(writing: true) {
            switchDraft = (ticket, next, rollback, now().advanced(by: .seconds(300)))
        }
        return RestoreDraft(id: ticket, preview: view.summary)
    }

    func confirmCopySwitch(_ ticket: String, material: String) throws -> (view: ReadOnlyRestore, previous: String?) {
        let pending = switchDraft
        switchDraft = nil
        try session.authorized(writing: true) {}
        guard let pending, pending.id == ticket, now() < pending.expires else { throw FinanceError.stale }
        let (view, digest) = try restores.selection(pending.next.id, material: material, scope: session.scope,
                                                  book: snapshot().bookID)
        guard pending.next.digest == digest else { throw FinanceError.stale }
        return try session.authorized(writing: true) {
            try Task.checkCancellation()
            guard now() < pending.expires else { throw FinanceError.stale }
            previousCopy = pending.rollback ? nil : selectedCopy
            selectedCopy = pending.next
            return (view, previousCopy?.id)
        }
    }

    func openReadOnlyCopy(id: String, material: String) throws -> ReadOnlyRestore {
        try session.authorized {}
        let result = try restores.open(id, scope: session.scope, material: material, book: state?.bookID)
        try session.authorized {}
        return result
    }

    func prepareMonthReport(_ inputs: MonthReport.Inputs) throws -> Preview {
        cancel()
        try session.authorized(writing: true) {}
        let journal = try snapshot()
        var inputs = inputs
        if inputs.dailyRates == nil { inputs.dailyRates = [] }
        let report = try journal.monthReport(inputs)
        return try prepare(Mutation(requestID: report.id, bookID: journal.bookID,
                                    currency: journal.ledger.currency, changes: [], report: report))
    }

    func prepareSchedule(_ schedule: PaymentSchedule) throws -> Preview {
        cancel()
        try session.authorized(writing: true) {}
        let journal = try snapshot()
        let revision = try journal.scheduleRevision(schedule)
        return try prepare(Mutation(requestID: financeID(), bookID: journal.bookID,
                                    currency: journal.ledger.currency, changes: [], schedule: revision))
    }

    func prepareBudget(_ budget: MonthlyBudget) throws -> Preview {
        guard budget.plan == nil else { throw FinanceError.denied }
        cancel()
        try session.authorized(writing: true) {}
        let journal = try snapshot()
        return try prepare(Mutation(requestID: financeID(), bookID: journal.bookID,
                                    currency: journal.ledger.currency, changes: [], budget: journal.budgetRevision(budget)))
    }

    func bankTransfer(_ outgoing:String,from:String,left:String,incoming:String,to:String,right:String) throws -> Mutation {
        guard canImportWallet(),let sourceKey else { throw FinanceError.denied }
        let debit=try StatementCSV.transferSide(readOriginal(outgoing),original:outgoing,account:from,source:left,debit:true,secret:sourceKey)
        let credit=try StatementCSV.transferSide(readOriginal(incoming),original:incoming,account:to,source:right,debit:false,secret:sourceKey)
        return try snapshot().transferCommand(BankPair(debit,credit),request:financeID())
    }

    private func verifyTransfer(_ command:Mutation) throws {
        guard let pair=command.bankPair else { return }
        guard canImportWallet(),let sourceKey else { throw FinanceError.denied }
        for (side,debit) in [(pair.debit,true),(pair.credit,false)] {
            try side.verify(sourceKey)
            let verified=try StatementCSV.transferSide(readOriginal(side.original),original:side.original,account:side.account,
                                                        source:side.source,debit:debit,secret:sourceKey)
            guard verified==side else { throw FinanceError.stale }
        }
    }

    func selectedTrade(_ id:String,line:Int,account:String,cash:String,income:String) throws -> Mutation {
        try session.authorized(writing:true) {}
        var data=try readOriginal(id)
        defer { data.resetBytes(in:data.indices) }
        return try FillSource.command(data,original:id,line:line,journal:snapshot(),account:account,cash:cash,income:income,request:financeID())
    }

    private func verifyTradeSource(_ command:Mutation) throws {
        guard let item=command.investment,let proof=item.source else { return }
        var data=try readOriginal(proof.original)
        defer { data.resetBytes(in:data.indices) }
        guard try FillSource.command(data,original:proof.original,line:proof.line,journal:snapshot(),
                                     account:item.key.account,cash:item.cash,income:item.income,request:command.requestID)==command
        else { throw FinanceError.stale }
    }

    private func claimEvidence(_ revision: ClaimRevision?) throws -> [String: Data] {
        guard let revision else { return [:] }
        let ids = Set(revision.claims.flatMap(\.documents))
        guard !ids.isEmpty else { return [:] }
        var evidence = [String: Data]()
        for id in ids.intersection(try originalIDs()) {
            try Task.checkCancellation()
            var data = try readOriginal(id)
            defer { data.resetBytes(in: data.indices) }
            evidence[id] = Data(SHA256.hash(data: data))
        }
        return evidence
    }

    func verifiedClaimDocuments() throws -> Set<String> {
        var verified = Set<String>()
        for id in try originalIDs() {
            try Task.checkCancellation()
            if var data = try? readOriginal(id) {
                data.resetBytes(in: data.indices)
                verified.insert(id)
            }
        }
        return try session.authorized { verified }
    }

    func prepareClaims(_ claims: [ExpenseClaim]) throws -> Preview {
        cancel()
        try session.authorized(writing: true) {}
        let journal = try snapshot()
        let revision = try journal.claimRevision(claims)
        return try prepare(Mutation(requestID: financeID(), bookID: journal.bookID,
                                    currency: journal.ledger.currency, changes: [], claims: revision))
    }

    func prepareOriginalLink(_ document: String, transaction: String, attaching: Bool, expected: String? = nil,revision:Int?=nil) throws -> Preview {
        let journal = try snapshot()
        if let revision,journal.history.count != revision { throw FinanceError.stale }
        if let expected, journal.heads[transaction] != expected { throw FinanceError.stale }
        let link = try journal.originalChange(document, transaction: transaction, attaching: attaching)
        return try prepare(Mutation(requestID: financeID(), bookID: journal.bookID,
                                    currency: journal.ledger.currency, changes: [], originalLink: link))
    }

    func prepareRuleReview(_ match:PostingSearch.Match,revision:Int) throws -> Preview {
        cancel()
        let journal=try snapshot()
        guard journal.history.count == revision else { throw FinanceError.stale }
        let (command,detail)=try journal.ruleCorrection(match)
        return try prepareWithReview(command,review:detail)
    }

    func prepare(_ mutation: Mutation) throws -> Preview {
        #if FINANCE_ISOLATED_TESTS
        if let link=mutation.originalLink,link.attaching {
            let marks=try retirementState().forBlob(link.document)
            guard marks.isEmpty || OriginalRetirement.keep(marks,device:session.scope.device) else {throw FinanceError.denied}
        }
        #endif
        return try prepareWithReview(mutation,review:nil)
    }

    private func prepareWithReview(_ mutation: Mutation,review:String?) throws -> Preview {
        walletRefunds=nil
        incompletePayments=nil
        bookingCard = nil
        statementCard = nil
        planCard = nil
        portableDraft = nil
        restoreDraft = nil
        backupDraft = nil
        pending = nil
        try session.authorized(writing: true) {}
        #if FINANCE_ISOLATED_TESTS
        if recoveredLocalOnly, let audit=frozenEvidence?.audit {
            let graph=try audit.projection(snapshot())
            guard graph.waiting.isEmpty, graph.conflicts.isEmpty else { throw FinanceError.stale }
            if graph.values.values.contains(where:{ $0.kind=="preference" }) { _=try EntityLedger(graph) }
        }
        #endif
        if mutation.withdrawal != nil, !canImportWallet() { throw FinanceError.denied }
        if let link = mutation.originalLink, link.attaching { _ = try readOriginal(link.document) }
        guard let key else { throw FinanceError.locked }
        var projected = try snapshot()
        let revision = projected.history.count
        let before: Statement
        if let cached = confirmedStatement, cached.revision == revision {
            before = cached.value
        } else {
            before = try projected.summary()
        }
        var after = before
        let id = financeID()
        var operation = mutation.schedule?.paid?.operation ?? financeID()
        #if FINANCE_ISOLATED_TESTS
        approvedBatch = nil
        postingApproval = nil
        sendApproval = nil
        cancellationDraft = nil
        if mutation.walletImport?.sendBinding != nil {
            guard let enablingSend, mutation.walletImport?.importBatch == nil else { throw FinanceError.denied }
            try enablingSend.check(session, book: projected.bookID)
            _ = try ImportBatchOutbox.payloads(mutation, operation: operation, scope: session.scope, journal: projected)
            sendApproval = (id, enablingSend)
        }
        if let batch = mutation.walletImport?.importBatch {
            let stamp = inboxStamp
            let (expected, sourceOperation) = try batchCandidate(batch, scope: session.scope)
            guard case .present = stamp, stamp == inboxStamp, expected == mutation else { throw FinanceError.stale }
            operation = sourceOperation
            approvedBatch = (id, stamp, operation)
        }
        #endif
        var queuePosting = false
        #if FINANCE_ISOLATED_TESTS
        postingApproval = nil
        if let enablingPosting {
            postingApproval = (id, enablingPosting)
            queuePosting = true
        }
        #endif
        _ = try projected.apply(mutation, sync: queuePosting, operationID: operation) { after = $0 }
        let digest = try fingerprint(mutation, revision: id)
        try verifyTransfer(mutation)
        try verifyTradeSource(mutation)
        let evidence = try claimEvidence(mutation.claims)
        // An already committed request has a durable receipt and needs no candidate.
        let projection = try projected.history.count == revision ? nil :
            Journal.Projection(projected, request: mutation.requestID, revision: revision,
                               key: key, digest: projectionAAD(digest, revision: revision))
        return try session.authorized(writing: true) {
            let preview = Preview(id: id, digest: digest, command: mutation, ruleReview: review, claimDocuments: evidence, before: before,
                                  after: after, expires: now().advanced(by: .seconds(300)))
            if let projection { pending = (preview, projection) }
            return preview
        }
    }

    private func projectionAAD(_ digest: Data, revision: Int) -> Data {
        Data("finance_preview_v1/\(revision)/".utf8) + binding + digest
    }

    private func fingerprint(_ mutation: Mutation, revision: String) throws -> Data {
        struct Draft: Encodable {
            let scope: FinanceSession.Scope
            let revision: String
            let command: Mutation
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let draft = Draft(scope: session.scope, revision: revision, command: mutation)
        return Data(SHA256.hash(data: try encoder.encode(draft)))
    }

    // The encrypted journal is also the durable receipt index. A lookup never
    // resumes an approval or replays a command after the process restarts.
    func receipt(for command: Mutation) throws -> String? {
        try session.authorized(writing: true) {
            guard let state, command.bookID == state.bookID else { throw FinanceError.denied }
            guard let op = state.history[command.requestID] else { return nil }
            guard op.command == command else { throw FinanceError.duplicate }
            return op.id
        }
    }

    func confirmFromNativeView(_ preview: Preview,rechecked:Bool=false) throws -> String {
        #if FINANCE_ISOLATED_TESTS
        guard !sendingImport else { throw FinanceError.stale }
        #endif
        try session.authorized(writing: true) {}
        guard let key, let current = state else { throw FinanceError.locked }
        guard try fingerprint(preview.command, revision: preview.id) == preview.digest
        else { throw FinanceError.stale }
        if let result = try receipt(for: preview.command) { return result }
        try checkCurrentFile()
        guard let (draft, projection) = pending, draft == preview, draft.expires > now(),
              current.history.count == projection.revision else { throw FinanceError.stale }
        try verifyTransfer(draft.command)
        try verifyTradeSource(draft.command)
        guard try claimEvidence(draft.command.claims) == draft.claimDocuments else { throw FinanceError.stale }
        if let withdrawal = draft.command.withdrawal {
            guard canImportWallet(), withdrawal.revision == current.history.count else { throw FinanceError.stale }
        }
        if let observation=draft.command.paymentStatus {
            guard canImportWallet(),let sourceKey,observation.proof==PaymentStatus.proof(observation.key,source:sourceKey)
            else { throw FinanceError.stale }
        }
        if let receipt = draft.command.walletImport {
            if !rechecked {
                let prior=current.recordedPayments
                for revision in draft.command.changes {
                    if let key=revision.replacement?.strong_key,prior[key] != nil { throw FinanceError.denied }
                }
            }
            guard canImportWallet(), receipt.revision == current.history.count else { throw FinanceError.stale }
            if let mapped = receipt.savedMapping {
                guard let sourceKey, mapped.valid(in: current), try mapped.digest(using: sourceKey) == receipt.mapping
                else { throw FinanceError.corrupt }
            }
            #if FINANCE_ISOLATED_TESTS
            if let batch = receipt.importBatch {
                guard let approvedBatch, approvedBatch.preview == preview.id, approvedBatch.stamp == inboxStamp
                else { throw FinanceError.stale }
                let (expected, operation) = try batchCandidate(batch, scope: session.scope)
                guard expected == draft.command, operation == approvedBatch.operation else { throw FinanceError.stale }
            }
            #endif
        }
        if let link = draft.command.originalLink, link.attaching { _ = try readOriginal(link.document) }
        let result = try projection.finalize(draft.command, at: Date(), key: key,
                                             digest: projectionAAD(draft.digest, revision: current.history.count),
                                             binding: binding)
        #if FINANCE_ISOLATED_TESTS
        var single: (PostingOutbox.Store, PostingOutbox, ImportSendAccess)?
        if result.journal.pendingSeal.contains(result.id) {
            guard let approval = postingApproval, approval.id == draft.id, lockFD == -1,
                  let content = approval.access.keys[String(approval.access.version)] else { throw FinanceError.denied }
            try approval.access.check(session, book: current.bookID)
            let scope = session.scope
            let store = try PostingOutbox.Store(local: file, master: key, scope: scope, book: current.bookID, operation: result.id)
            var packet = try PostingOutbox.packet(draft.command, operation: result.id)
            defer { packet.resetBytes(in: packet.indices) }
            let record = try FinanceRecord.seal(packet, owner: scope.owner, epoch: scope.epoch,
                                                version: String(approval.access.version), key: content)
            single = (store, PostingOutbox(record: record), approval.access)
        }
        var outgoing: (ImportBatchOutbox.Store, ImportBatchOutbox, ImportSendAccess)?
        if let binding = draft.command.walletImport?.sendBinding {
            guard let sendApproval, sendApproval.preview == draft.id, lockFD == -1,
                  let op = result.journal.history[draft.command.requestID] else { throw FinanceError.denied }
            let access = sendApproval.access
            try access.check(session, book: current.bookID)
            let store = try ImportBatchOutbox.Store(local: file, master: key, binding: binding, operation: result.id)
            let queue = try ImportBatchOutbox.prepare(op, scope: session.scope, journal: result.journal,
                                                       access: access, existing: nil)
            outgoing = (store, queue, access)
        }
        #endif
        try Self.publication.withLock {
            try session.authorized(writing: true) {
                try checkCurrentFile()
                guard draft.expires > now() else { throw FinanceError.stale }
                if draft.command.walletImport != nil, let selectedGrant { try checkSelection(selectedGrant) }
                #if FINANCE_ISOLATED_TESTS
                if draft.command.walletImport?.importBatch != nil {
                    try Task.checkCancellation()
                    guard approvedBatch?.stamp == inboxStamp, approvedBatch?.operation == result.id else { throw FinanceError.stale }
                }
                if let (store, slot, access) = single {
                    try access.whileEnabled {
                        try Task.checkCancellation()
                        guard !FileManager.default.fileExists(atPath: store.file.path) else { throw FinanceError.stale }
                        try store.write(slot)
                        do {
                            try Task.checkCancellation()
                            guard now() < draft.expires else { throw FinanceError.stale }
                            try result.bytes.write(to: file, options: .atomic)
                        } catch {
                            try? FileManager.default.removeItem(at: store.file)
                            throw error
                        }
                        fileStamp = .read(file)
                    }
                    return
                }
                if let (store, queue, access) = outgoing {
                    try access.whileEnabled {
                        try Task.checkCancellation()
                        guard now() < draft.expires, try store.read() == nil else { throw FinanceError.stale }
                        try store.write(queue)
                        do {
                            try Task.checkCancellation()
                            guard now() < draft.expires else { throw FinanceError.stale }
                            try result.bytes.write(to: file, options: .atomic)
                        } catch {
                            try? FileManager.default.removeItem(at: store.file)
                            throw error
                        }
                        fileStamp = .read(file)
                    }
                    return
                }
                #endif
                try result.bytes.write(to: file, options: .atomic)
                fileStamp = .read(file)
            }
        }
        state = result.journal
        #if FINANCE_ISOLATED_TESTS
        postingApproval = nil
        sendApproval = nil
        cancellationDraft = nil
        approvedBatch = nil
        #endif
        revokeBookingDraft()
        pendingCSV?.invalidate()
        pendingCSV = nil
        confirmedStatement = (result.journal.history.count, draft.after)
        #if FINANCE_ISOLATED_TESTS
        revokeInference()
        #endif
        cards.removeAll()
        portableDraft = nil
        restoreDraft = nil
        backupDraft = nil
        pending = nil
        return result.id
    }
}

extension FinanceService {
    final class BookingGrant: Sendable {
        fileprivate let aliases: BookingIntent.Aliases
        fileprivate let book: String
        fileprivate let revision: Int
        fileprivate let plans: PlanAuthority?
        fileprivate let investment:PortfolioPermission?
        fileprivate let review:LocalReviewPermission?
        fileprivate init(_ aliases: BookingIntent.Aliases, book: String, revision: Int, plans: PlanAuthority? = nil,investment:PortfolioPermission? = nil,review:LocalReviewPermission? = nil) {
            self.review=review
            self.investment=investment
            self.plans = plans
            self.aliases = aliases
            self.book = book
            self.revision = revision
        }
    }

    struct BookingStatus: Encodable, Sendable {
        let status: String
        let action, card_ref: String?
        fileprivate init(ref: String? = nil, plan:Bool=false,investment:Bool=false,review:LocalReviewPermission?=nil,selectedTool:String?=nil) {
            status = ref == nil ? "DENIED" : "READY"
            action = ref == nil ? nil : selectedTool ?? review?.tool ?? (investment ? "finance.portfolio.prepare" : plan ? "finance.plan.prepare" : "finance.prepare")
            card_ref = ref
        }
    }

    struct StatementReview: Sendable {
        let account, through, currency: String
        let book, reported: Int64
        let difference: Decimal
        let canConfirm: Bool
    }
    private struct StatementCard {
        let ref: String
        let review: StatementReview
        let preview: Preview?
        let expires: ContinuousClock.Instant
        var reviewed = false
    }

    struct NativeBooking: Sendable {
        let posting: Posting
        let before: Posting?
        let reversal: Bool
        let labelNames: [String]
        let currency: Currency
        let channel: String?
    }

    func authorizeBookingFromNativeView(scope: FinanceSession.Scope, book: String, revision: Int,
                                         aliases: BookingIntent.Aliases) throws -> BookingGrant {
        try session.authorized(writing: true) {
            guard session.bookingDraftEnabled, scope == session.scope, state?.bookID == book,
                  state?.history.count == revision else { throw FinanceError.denied }
            revokeBookingDraft()
            let access = BookingGrant(aliases, book: book, revision: revision)
            bookingGrant = access
            return access
        }
    }

    func authorizeReviewFromNativeView(scope:FinanceSession.Scope,book:String,revision:Int,
                                       permission:LocalReviewPermission) throws -> BookingGrant {
        try session.authorized(writing:true) {
            guard session.reviewDraftEnabled,session.scope==scope,state?.bookID==book,state?.history.count==revision
            else { throw FinanceError.denied }
            revokeBookingDraft()
            let empty=BookingIntent.Aliases(book:book,revision:String(revision),funding:[:],categories:[:])
            let grant=BookingGrant(empty,book:book,revision:revision,review:permission)
            bookingGrant=grant
            return grant
        }
    }

    func authorizeInvestmentFromNativeView(scope:FinanceSession.Scope,book:String,revision:Int,
                                           permission:PortfolioPermission) throws -> BookingGrant {
        try session.authorized(writing:true) {
            guard session.investmentDraftEnabled,session.scope==scope,state?.bookID==book,state?.history.count==revision
            else { throw FinanceError.denied }
            revokeBookingDraft()
            let empty=BookingIntent.Aliases(book:book,revision:String(revision),funding:[:],categories:[:])
            let grant=BookingGrant(empty,book:book,revision:revision,investment:permission)
            bookingGrant=grant
            return grant
        }
    }

    func authorizePlanFromNativeView(scope:FinanceSession.Scope,book:String,revision:Int,
                                     aliases:BookingIntent.Aliases,plans:PlanAuthority) throws -> BookingGrant {
        try session.authorized(writing:true) {
            guard session.planDraftEnabled,scope==session.scope,state?.bookID==book,state?.history.count==revision
            else { throw FinanceError.denied }
            revokeBookingDraft()
            let access=BookingGrant(aliases,book:book,revision:revision,plans:plans)
            bookingGrant=access
            return access
        }
    }

    func revokeBookingDraft() {
        if let planCard,pending?.preview.id==planCard.preview.id { pending=nil }
        planCard=nil
        if let statementCard, let preview=statementCard.preview, pending?.preview.id == preview.id { pending = nil }
        statementCard = nil
        if let bookingCard, pending?.preview.id == bookingCard.preview.id { pending = nil }
        bookingGrant = nil
        bookingCard = nil
    }

    // This adapter has no route to a confirm object or dynamic error text.
    func requestBooking(_ raw: Data, scope: FinanceSession.Scope, grant: BookingGrant?) -> BookingStatus {
        do {
            guard let grant, grant === bookingGrant, scope == session.scope, !Task.isCancelled,
                  pending == nil, statementCard == nil, walletFile == nil, restoreDraft == nil, backupDraft == nil, portableDraft == nil
            else { return BookingStatus() }
            let journal = try snapshot()
            guard journal.bookID == grant.book, journal.history.count == grant.revision else { return BookingStatus() }
            if let permission=grant.review {
                let draft=try permission.draft(raw,in:journal)
                let preview=try prepare(draft.command)
                guard draft.required.isSubset(of:Set(preview.claimDocuments.keys)) else {
                    pending=nil
                    return BookingStatus()
                }
                let ref=financeID()
                planCard=(ref,preview,draft.detail,false)
                return try session.authorized(writing:true) {
                    guard !Task.isCancelled else { revokeBookingDraft();return BookingStatus() }
                    return BookingStatus(ref:ref,review:permission)
                }
            }
            if let permission=grant.investment {
                let input=try PortfolioIntent(raw,permission:permission,journal:journal)
                let preview=try prepare(input.mutation)
                let ref=financeID()
                planCard=(ref,preview,input.detail,false)
                return try session.authorized(writing:true) {
                    guard !Task.isCancelled else { revokeBookingDraft();return BookingStatus() }
                    return BookingStatus(ref:ref,investment:true)
                }
            }
            if let plans=grant.plans {
                let input=try PlanIntent(raw,names:grant.aliases,grant:plans,device:scope.device,journal:journal)
                let preview=try prepare(input.mutation)
                let ref=financeID()
                planCard=(ref,preview,input.detail,false)
                return try session.authorized(writing:true) {
                    guard !Task.isCancelled else { revokeBookingDraft();return BookingStatus() }
                    return BookingStatus(ref:ref,plan:true)
                }
            }
            let intent = try BookingIntent(raw, aliases: grant.aliases, currency: journal.ledger.currency)
            if let check=intent.statement {
                guard !journal.archived.contains(check.account) else { throw FinanceError.denied }
                let comparison=try BalanceComparison(journal,account:check.account,through:check.through,balance:"0")
                let difference=Decimal(check.minor)-Decimal(comparison.book)
                let currency=journal.ledger.currency
                var preview:Preview?
                if difference==0 {
                    let value=try Reconciliation(journal,account:check.account,through:check.through,balance:currency.display(check.minor))
                    if !journal.history.values.contains(where:{ $0.command.reconciliation == value }) {
                        preview=try prepare(Mutation(requestID:financeID(),bookID:journal.bookID,currency:currency,
                                                     changes:[],reconciliation:value))
                    }
                }
                let review=StatementReview(account:check.account,through:check.through,currency:currency.rawValue,
                                           book:comparison.book,reported:check.minor,difference:difference,canConfirm:preview != nil)
                let ref=financeID()
                statementCard=StatementCard(ref:ref,review:review,preview:preview,expires:preview?.expires ?? now().advanced(by:.seconds(300)))
                return try session.authorized(writing:true) {
                    guard !Task.isCancelled else { revokeBookingDraft();return BookingStatus() }
                    return BookingStatus(ref:ref)
                }
            }
            let command: Mutation
            if var manual = intent.manual {
                if let existing = intent.target?.posting {
                    manual.paymentChannel=existing.paymentChannel ?? ""
                    if manual.privateMerchant.isEmpty { manual.privateMerchant = existing.privateMerchant ?? "" }
                    if manual.note.isEmpty { manual.note = existing.note ?? "" }
                }
                command = try manual.command(in: journal, replacing: intent.target)
            } else if let match = intent.target {
                command = try match.reversal(in: journal)
            } else { throw FinanceError.denied }
            let preview = try prepare(command)
            let ref = financeID()
            bookingCard = (ref, preview, intent.channel, false)
            return try session.authorized(writing: true) {
                guard !Task.isCancelled else { revokeBookingDraft(); return BookingStatus() }
                return BookingStatus(ref: ref)
            }
        } catch { return BookingStatus() }
    }

    func planForNativeView(_ ref:String,scope:FinanceSession.Scope,grant:BookingGrant) throws -> String? {
        guard let card=planCard else { return nil }
        return try session.authorized(writing:true) {
            guard grant===bookingGrant,grant.plans != nil || grant.investment != nil || grant.review != nil,scope==session.scope,state?.bookID==grant.book,
                  state?.history.count==grant.revision,card.ref==ref,card.preview.id==pending?.preview.id,
                  now()<card.preview.expires else { throw FinanceError.denied }
            planCard?.reviewed=true
            return card.detail
        }
    }

    func statementForNativeView(_ ref:String,scope:FinanceSession.Scope,grant:BookingGrant) throws -> StatementReview? {
        guard let item=statementCard else { return nil }
        return try session.authorized(writing:true) {
            guard grant === bookingGrant,session.scope==scope,state?.bookID==grant.book,
                  state?.history.count==grant.revision,item.ref==ref,now()<item.expires,
                  item.preview?.id==pending?.preview.id else { throw FinanceError.denied }
            statementCard?.reviewed=true
            return item.review
        }
    }

    func bookingForNativeView(_ ref: String, scope: FinanceSession.Scope, grant: BookingGrant) throws -> NativeBooking {
        try session.authorized(writing: true) {
            guard grant === bookingGrant, session.scope == scope, state?.bookID == grant.book,
                  state?.history.count == grant.revision, let card = bookingCard, card.ref == ref,
                  pending?.preview.id == card.preview.id, now() < card.preview.expires,
                  let change = card.preview.command.changes.first else { throw FinanceError.denied }
            let before = state?.ledger.transactions.first { $0.id == change.txID }
            guard let posting = change.replacement ?? before, (change.parent == nil) == (before == nil)
            else { throw FinanceError.denied }
            bookingCard?.reviewed = true
            return NativeBooking(posting: posting, before: before, reversal: change.replacement == nil,
                                 labelNames: change.replacement == nil ? [] : state?.labelNames(for:posting) ?? [],
                                 currency: card.preview.command.currency, channel: card.channel)
        }
    }

    func confirmBookingFromNativeView(_ ref: String, scope: FinanceSession.Scope, grant: BookingGrant) throws {
        try session.authorized(writing: true) {}
        if let plan=planCard {
            guard plan.reviewed,try planForNativeView(ref,scope:scope,grant:grant) != nil else { throw FinanceError.denied }
            _=try confirmFromNativeView(plan.preview)
            return
        }
        if let item=statementCard {
            guard item.reviewed,let preview=item.preview,
                  try statementForNativeView(ref,scope:scope,grant:grant)?.canConfirm==true else { throw FinanceError.denied }
            _=try confirmFromNativeView(preview)
            return
        }
        guard bookingCard?.reviewed == true else { throw FinanceError.denied }
        _ = try bookingForNativeView(ref, scope: scope, grant: grant)
        guard let card = bookingCard else { throw FinanceError.stale }
        _ = try confirmFromNativeView(card.preview)
    }

    func cancelBookingFromNativeView(_ ref: String, grant: BookingGrant) {
        if grant === bookingGrant, bookingCard?.ref == ref || statementCard?.ref == ref || planCard?.ref == ref { revokeBookingDraft() }
    }
}

#if FINANCE_ISOLATED_TESTS
extension FinanceService {
    struct MigrationAccess: Sendable {
        fileprivate init() {}
    }
    func exportTestMigration(syncEnabled: Bool) throws -> TestMigration.Export {
        try session.authorized(writing: true) {}
        guard lockFD == -1, !syncEnabled, sourceKey == nil, let key, key.bitCount == 256,
              !FileManager.default.fileExists(atPath: file.appendingPathExtension("inbox").path),
              !FileManager.default.fileExists(atPath: try originals().root.path)
        else { throw FinanceError.denied }
        let output = try TestMigration.export(snapshot(), scope: session.scope, key: key, access: MigrationAccess())
        return try session.authorized(writing: true) { output }
    }

    final class PeriodTicket:Sendable {
        let report:PeriodReport.Snapshot
        let source:String
        fileprivate let book:String
        fileprivate let scope:FinanceSession.Scope
        fileprivate let revision:Int
        fileprivate let stamp,feedStamp:FileStamp
        fileprivate let access:ImportSendAccess?
        fileprivate let expires:ContinuousClock.Instant
        fileprivate init(_ report:PeriodReport.Snapshot,source:String,book:String,scope:FinanceSession.Scope,revision:Int,
            stamp:FileStamp,feedStamp:FileStamp,access:ImportSendAccess?,expires:ContinuousClock.Instant) {
            self.report=report;self.source=source;self.book=book;self.scope=scope;self.revision=revision;self.stamp=stamp
            self.feedStamp=feedStamp;self.access=access;self.expires=expires
        }
    }
    final class PeriodCSV:Sendable {
        let columns:Set<PeriodReport.Column>;let maskDates,maskAmounts:Bool
        fileprivate let report:PeriodTicket
        fileprivate init(_ report:PeriodTicket,columns:Set<PeriodReport.Column>,maskDates:Bool,maskAmounts:Bool){self.report=report;self.columns=columns;self.maskDates=maskDates;self.maskAmounts=maskAmounts}
    }
    func cancelPeriodReport(_ ticket:PeriodTicket?=nil){if ticket==nil || periodTicket === ticket {periodTicket=nil;periodCSV=nil}}
    func periodCurrent(_ ticket:PeriodTicket)->Bool {
        do {try session.authorized {};let book=try snapshot()
            guard periodTicket === ticket,ticket.scope==session.scope,ticket.book==book.bookID,ticket.revision==book.history.count,
                  ticket.stamp==fileStamp,ticket.feedStamp==inboxStamp,ticket.expires>now() else {throw FinanceError.stale}
            if let access=ticket.access {try access.check(session,book:book.bookID)}
            return true
        } catch {if periodTicket === ticket {periodTicket=nil;periodCSV=nil};return false}
    }
    func preparePeriodReport(kind:PeriodReport.Kind,anchor:String,access:ImportSendAccess?=nil)throws->PeriodTicket {
        cancelPeriodReport();try session.authorized {};let local=try snapshot()
        var ledger=local.ledger;var unknown=local.unknown
        if let access {
            try access.check(session,book:local.bookID)
            let view=try inboxTransaction(write:false){try projectEntities($0,book:local.bookID,access:access)}
            guard view.waiting.isEmpty,view.conflicts.isEmpty,!view.incompleteImports else {throw FinanceError.stale}
            if !view.values.isEmpty {
                let remote=try EntityLedger(view).ledger
                guard remote.currency==ledger.currency,remote.timezone==ledger.timezone else {throw FinanceError.stale}
                var accounts=ledger.accounts
                for (name,kind) in remote.accounts {
                    guard accounts[name]==nil || accounts[name]==kind else {throw FinanceError.stale}
                    if accounts[name]==nil && (kind == .asset || kind == .liability) {unknown.insert(name)}
                    accounts[name]=kind
                }
                ledger=Ledger(currency:ledger.currency,timezone:ledger.timezone,accounts:accounts,
                    transactions:ledger.transactions.filter{view.heads[$0.id]==nil}+remote.transactions)
            }
        }
        let report=try PeriodReport.build(ledger,liquid:local.liquid,unknown:unknown,kind:kind,anchor:anchor)
        let ticket=PeriodTicket(report,source:access==nil ? "本机账面记录":"当前核验同步与本机记录",book:local.bookID,scope:session.scope,
            revision:local.history.count,stamp:fileStamp,feedStamp:inboxStamp,access:access,expires:now().advanced(by:.seconds(300)))
        periodTicket=ticket;guard periodCurrent(ticket) else {throw FinanceError.stale};return ticket
    }
    func periodContribution(_ ticket:PeriodTicket,index:Int)throws->String {
        guard periodCurrent(ticket),ticket.report.rows.indices.contains(index) else {throw FinanceError.stale}
        let row=ticket.report.rows[index]
        return row.business_date+" · "+row.entries.map{$0.account+" "+String($0.amount)}.joined(separator:" / ")+"（最小单位）"
    }
    func previewPeriodCSV(_ ticket:PeriodTicket,columns:Set<PeriodReport.Column>,maskDates:Bool,maskAmounts:Bool)throws->PeriodCSV {
        periodCSV=nil
        guard periodCurrent(ticket),session.csvExportEnabled else {throw FinanceError.denied}
        _ = try PeriodReport.csv(ticket.report,columns:columns,maskDates:maskDates,maskAmounts:maskAmounts)
        let csv=PeriodCSV(ticket,columns:columns,maskDates:maskDates,maskAmounts:maskAmounts);periodCSV=csv;return csv
    }
    func confirmPeriodCSV(_ csv:PeriodCSV,target:CSVSaveTarget)throws {
        guard periodCSV === csv,periodCurrent(csv.report),session.csvExportEnabled else {throw FinanceError.stale}
        periodCSV=nil
        var data=try PeriodReport.csv(csv.report.report,columns:csv.columns,maskDates:csv.maskDates,maskAmounts:csv.maskAmounts)
        defer{data.resetBytes(in:data.indices)}
        func publish(_ bytes:Data)throws {
            try session.authorized {
                guard !Task.isCancelled,periodTicket === csv.report,csv.report.expires>now(),session.csvExportEnabled,
                      FileStamp.read(file)==csv.report.stamp,inboxStamp==csv.report.feedStamp else {throw FinanceError.stale}
                try target.write(bytes)
            }
        }
        if let access=csv.report.access {try access.whileEnabled {try publish(data)}} else {try publish(data)}
    }
    final class AnswerReceipt:Sendable {
        let claims:[AnswerEvidence.Claim]
        fileprivate init(_ claims:[AnswerEvidence.Claim]){self.claims=claims}
        var text:String {claims.map(\.text).joined(separator:"\n")}
    }
    private func clearAnswerReceipt(){answerReceipt=nil;detailAnswerBasis=nil;summaryAnswerBasis=nil}
    func answerCurrent(_ receipt:AnswerReceipt)->Bool {
        do {
            guard answerReceipt === receipt else {return false}
            try session.authorized {}
            let book=try snapshot()
            if let p=detailAnswerBasis {
                guard p.grant.read.scope==session.scope,p.grant.read.book==book.bookID,p.revision==book.history.count,
                      p.stamp==fileStamp,p.feedStamp==inboxStamp,p.expires>now(),let a=detailAdapter,a.isolated,
                      a.id==p.grant.read.adapter,a.provider==p.provider,a.permission().read==p.grant.read.read,
                      a.permission().send==p.grant.send else {throw FinanceError.denied}
                if let access=p.grant.read.entityAccess {try access.check(session,book:book.bookID)}
            } else if let p=summaryAnswerBasis {
                guard p.grant.summary === summaryGrant,p.grant.summary.book==book.bookID,p.revision==book.history.count,
                      p.stamp==fileStamp,p.feedStamp==inboxStamp,p.expires>now(),let a=explanationAdapter,
                      a.isolated,a.inferenceAllowed,a.id==p.providerID else {throw FinanceError.denied}
            } else {throw FinanceError.denied}
            return true
        } catch {clearAnswerReceipt();return false}
    }
    func cancelAnswerReceipt(_ receipt:AnswerReceipt){if answerReceipt === receipt {clearAnswerReceipt()}}
    func currentAnswerReceipt()->AnswerReceipt? {guard let receipt=answerReceipt,answerCurrent(receipt) else {return nil};return receipt}
    func answerBasis(_ receipt:AnswerReceipt,index:Int)->String? {
        guard answerCurrent(receipt),receipt.claims.indices.contains(index) else {return nil}
        let range:String
        if let p=detailAnswerBasis {range="明确所选行 · "+p.from+" 至 "+p.until+"\n"+p.rows.enumerated().map{String($0.offset+1)+" · "+$0.element.date+" · "+$0.element.type}.joined(separator:"\n")}
        else if let p=summaryAnswerBasis {range="已授权汇总指标 · "+(p.fields["from"] ?? "")+" 至 "+(p.fields["until"] ?? "")}
        else {return nil}
        return range+"\n"+receipt.claims[index].basis
    }
    struct DetailRow:Codable,Equatable,Sendable {
        let date,currency,type,amount:String
        var answer_protocol="CNFA0001"
        var facts=[AnswerEvidence.Fact]()
    }
    struct DetailCandidate:Identifiable,Sendable {let id:String;let row:DetailRow}
    struct DetailAdapter:Sendable {
        let provider:String
        let isolated:Bool
        let permission:@Sendable () -> (read:UUID?,send:UUID?)
        let explain:@Sendable ([DetailRow]) async throws -> String
        let id=UUID()
    }
    final class DetailReadGrant:Sendable {
        fileprivate let read:UUID
        fileprivate let adapter:UUID
        fileprivate let scope:FinanceSession.Scope
        fileprivate let book:String
        fileprivate let entityAccess:ImportSendAccess?
        fileprivate init(read:UUID,adapter:UUID,scope:FinanceSession.Scope,book:String,entityAccess:ImportSendAccess?) {
            self.read=read;self.adapter=adapter;self.scope=scope;self.book=book;self.entityAccess=entityAccess
        }
    }
    final class DetailSendGrant:Sendable {
        fileprivate let read:DetailReadGrant
        fileprivate let send:UUID
        fileprivate init(read:DetailReadGrant,send:UUID){self.read=read;self.send=send}
    }
    final class DetailPreview:Sendable {
        let provider,from,until:String
        let purpose="解释明确选中的必要流水"
        let fields=["date","currency","type","amount","answer_protocol","facts.ref","facts.field","facts.currency","facts.amount_minor"]
        let rows:[DetailRow]
        fileprivate let selection:[String]
        fileprivate let grant:DetailSendGrant
        fileprivate let revision:Int
        fileprivate let stamp:FileStamp
        fileprivate let feedStamp:FileStamp
        fileprivate let expires:ContinuousClock.Instant
        fileprivate init(provider:String,from:String,until:String,rows:[DetailRow],selection:[String],
            grant:DetailSendGrant,revision:Int,stamp:FileStamp,feedStamp:FileStamp,expires:ContinuousClock.Instant) {
            self.provider=provider;self.from=from;self.until=until;self.rows=rows;self.selection=selection
            self.grant=grant;self.revision=revision;self.stamp=stamp;self.feedStamp=feedStamp;self.expires=expires
        }
    }
    func canExplainDetails() -> Bool {
        (try? session.authorized {
            guard let adapter=detailAdapter else {return false}
            return adapter.isolated && !adapter.provider.isEmpty && adapter.provider.utf8.count<=100
        }) == true
    }
    func revokeDetailInference(preservingAnswer:Bool=false) {
        if !preservingAnswer {clearAnswerReceipt()}
        detailReadGrant=nil;detailSendGrant=nil;detailDraft=nil;detailFlight=nil
    }
    private func checkedDetailRead(_ grant:DetailReadGrant) throws -> DetailAdapter {
        try Task.checkCancellation()
        try session.authorized {}
        guard grant === detailReadGrant,grant.scope==session.scope,grant.book==state?.bookID,
              let adapter=detailAdapter,adapter.isolated,adapter.id==grant.adapter,
              adapter.permission().read==grant.read else {throw FinanceError.denied}
        if let access=grant.entityAccess {try access.check(session,book:grant.book)}
        return adapter
    }
    func authorizeDetailReadFromNativeView(access:ImportSendAccess?=nil) throws -> DetailReadGrant {
        revokeDetailInference()
        let book=try snapshot()
        guard canExplainDetails(),let adapter=detailAdapter,let token=adapter.permission().read,token != UUID(uuidString:"00000000-0000-0000-0000-000000000000")! else {throw FinanceError.denied}
        let grant=DetailReadGrant(read:token,adapter:adapter.id,scope:session.scope,book:book.bookID,entityAccess:access)
        detailReadGrant=grant
        _ = try checkedDetailRead(grant)
        _ = try detailLedger(grant)
        return grant
    }
    private func detailLedger(_ grant:DetailReadGrant) throws -> Ledger {
        _ = try checkedDetailRead(grant)
        let local=try snapshot().ledger
        guard let access=grant.entityAccess else {
            // An existing feed may contain entity-only rows. Never silently send
            // only the local journal when the current projection is unavailable.
            guard inboxStamp == .absent else {throw FinanceError.denied}
            return local
        }
        try adoptRetirements(access)
        let view=try inboxTransaction(write:false){try projectEntities($0,book:grant.book,access:access)}
        guard view.waiting.isEmpty,view.conflicts.isEmpty,!view.incompleteImports else {throw FinanceError.stale}
        guard !view.values.isEmpty else {return local}
        let remote=try EntityLedger(view).ledger
        guard remote.currency==local.currency,remote.timezone==local.timezone else {throw FinanceError.stale}
        var accounts=local.accounts
        for (name,kind) in remote.accounts {
            guard accounts[name]==nil || accounts[name]==kind else {throw FinanceError.stale}
            accounts[name]=kind
        }
        // The current entity head, including a void head, supersedes the old
        // journal version. Unrelated local rows remain available exactly once.
        let rows=local.transactions.filter{view.heads[$0.id]==nil}+remote.transactions
        let ledger=Ledger(currency:local.currency,timezone:local.timezone,accounts:accounts,transactions:rows)
        _ = try ledger.statement(from:"0001-01-01",until:"9999-12-31",liquid:[])
        try access.check(session,book:grant.book)
        return ledger
    }
    private func detailRow(_ item:Posting,ledger:Ledger) throws -> DetailRow {
        func sum(_ entries:[Entry]) throws -> Int64 {
            try entries.reduce(0) {value,entry in
                let (total,overflow)=value.addingReportingOverflow(entry.amount)
                guard !overflow else {throw FinanceError.invalid};return total
            }
        }
        let expense=try sum(item.entries.filter{ledger.accounts[$0.account] == .expense})
        let income=try sum(item.entries.filter{ledger.accounts[$0.account] == .income})
        let kind:String,value:Int64
        if expense != 0 && income==0 {kind=expense>0 ? "expense":"refund";value=expense}
        else if income != 0 && expense==0 {kind="income";value=income}
        else {
            let financial=item.entries.allSatisfy{ledger.accounts[$0.account] == .asset || ledger.accounts[$0.account] == .liability}
            kind=expense==0 && income==0 ? (financial ? "transfer":"adjustment"):"mixed"
            value=try sum(item.entries.filter{$0.amount>0})
        }
        guard value != Int64.min else {throw FinanceError.invalid}
        return .init(date:item.business_date,currency:ledger.currency.rawValue,type:kind,amount:String(abs(value)))
    }
    func detailCandidates(_ grant:DetailReadGrant,from:String,until:String,offset:Int=0) throws -> [DetailCandidate] {
        _ = try checkedDetailRead(grant)
        guard (0...100000).contains(offset) else {throw FinanceError.invalid}
        let ledger=try detailLedger(grant)
        // Reuse the existing date and range validator. Selection never accepts
        // arbitrary client-provided values or crosses to another book.
        _ = try ledger.statement(from:from,until:until,liquid:[])
        let rows=try ledger.transactions.filter{$0.business_date>=from && $0.business_date<until}
            .sorted{($0.business_date,$0.id)<($1.business_date,$1.id)}
            .dropFirst(offset).prefix(50)
            .map{DetailCandidate(id:$0.id,row:try detailRow($0,ledger:ledger))}
        _ = try checkedDetailRead(grant)
        return rows
    }
    func authorizeDetailSendFromNativeView(_ read:DetailReadGrant) throws -> DetailSendGrant {
        let adapter=try checkedDetailRead(read)
        guard let token=adapter.permission().send,token != UUID(uuidString:"00000000-0000-0000-0000-000000000000")! else {throw FinanceError.denied}
        detailDraft=nil
        guard detailFlight==nil else {throw FinanceError.denied}
        let grant=DetailSendGrant(read:read,send:token)
        detailSendGrant=grant
        return grant
    }
    private func checkedDetailSend(_ grant:DetailSendGrant) throws -> DetailAdapter {
        let adapter=try checkedDetailRead(grant.read)
        guard grant === detailSendGrant,adapter.permission().send==grant.send else {throw FinanceError.denied}
        return adapter
    }
    func previewDetailInference(_ grant:DetailSendGrant,from:String,until:String,selected:[String]) throws -> DetailPreview {
        detailDraft=nil
        let adapter=try checkedDetailSend(grant)
        guard detailFlight==nil,(1...20).contains(selected.count),Set(selected).count==selected.count else {throw FinanceError.invalid}
        let wanted=Set(selected)
        let journal=try snapshot(),ledger=try detailLedger(grant.read)
        _ = try ledger.statement(from:from,until:until,liquid:[])
        let candidates=try ledger.transactions.filter{wanted.contains($0.id) && $0.business_date>=from && $0.business_date<until}
            .sorted{($0.business_date,$0.id)<($1.business_date,$1.id)}
            .map{DetailCandidate(id:$0.id,row:try detailRow($0,ledger:ledger))}
        guard candidates.count==selected.count else {throw FinanceError.stale}
        let preview=DetailPreview(provider:adapter.provider,from:from,until:until,rows:candidates.enumerated().map {index,item in var row=item.row;row.facts=[AnswerEvidence.Fact(ref:"f"+String(index+1),field:"row_"+String(index+1)+"_"+row.type,currency:row.currency,amount_minor:row.amount)];return row},selection:selected,
            grant:grant,revision:journal.history.count,stamp:fileStamp,feedStamp:inboxStamp,expires:now().advanced(by:.seconds(300)))
        _ = try checkedDetailSend(grant)
        detailDraft=preview
        return preview
    }
    func cancelDetailPreview(_ preview:DetailPreview) {
        if preview === detailDraft {detailDraft=nil;detailSendGrant=nil}
    }
    func cancelDetailRead(_ grant:DetailReadGrant) {if grant === detailReadGrant {revokeDetailInference()}}
    func cancelDetailInference(_ preview:DetailPreview?=nil) {
        if preview==nil || preview === detailDraft || preview === detailFlight {revokeDetailInference()}
    }
    private func checkDetailFlight(_ preview:DetailPreview) throws -> DetailAdapter {
        let adapter=try checkedDetailSend(preview.grant)
        let journal=try snapshot()
        guard preview === detailFlight,preview.provider==adapter.provider,preview.revision==journal.history.count,
              preview.stamp==fileStamp,preview.feedStamp==inboxStamp,preview.expires>now() else {throw FinanceError.stale}
        return adapter
    }
    func confirmDetailInferenceFromNativeView(_ preview:DetailPreview) async throws -> String {
        guard preview === detailDraft,detailFlight==nil else {throw FinanceError.denied}
        detailDraft=nil;detailFlight=preview
        defer{if detailFlight === preview {revokeDetailInference(preservingAnswer:true)}}
        do {
            let adapter=try checkDetailFlight(preview)
            let text=try await adapter.explain(preview.rows)
            _ = try checkDetailFlight(preview)
            let claims=try AnswerEvidence.parse(text,facts:preview.rows.flatMap(\.facts))
            clearAnswerReceipt();detailAnswerBasis=preview
            let receipt=AnswerReceipt(claims);answerReceipt=receipt
            return receipt.text
        } catch {throw FinanceError.denied}
    }

    // Only the synthetic test initializer accepts this adapter. There is no network fallback.
    struct ExplanationAdapter: Sendable {
        let isolated: Bool
        let inferenceAllowed: Bool
        let explain: @Sendable ([String: String]) async throws -> String
        let id=UUID()
    }

    enum Metric: String, CaseIterable, Sendable {
        case income, expense, surplus, cashFlow = "cash_flow"
    }

    final class InferenceGrant: Sendable {
        fileprivate let summary: SummaryGrant
        fileprivate init(_ summary: SummaryGrant) { self.summary = summary }
    }

    final class ExplanationPreview: Sendable {
        let provider = "本机隔离测试适配器"
        let purpose = "解释区间收支"
        let fields: [String: String]
        let facts:[AnswerEvidence.Fact]
        fileprivate let stamp:FileStamp
        fileprivate let feedStamp:FileStamp
        fileprivate let providerID:UUID
        fileprivate let revision: Int
        fileprivate let expires: ContinuousClock.Instant
        fileprivate let grant: InferenceGrant

        fileprivate init(_ fields: [String: String], facts:[AnswerEvidence.Fact],stamp:FileStamp,feedStamp:FileStamp,provider:UUID,grant: InferenceGrant, revision: Int, expires: ContinuousClock.Instant) {
            self.fields = fields;self.facts=facts;self.stamp=stamp;self.feedStamp=feedStamp;self.providerID=provider
            self.grant = grant
            self.revision = revision
            self.expires = expires
        }
    }

    func canExplainSummaries()->Bool {
        (try? session.authorized {explanationAdapter?.isolated==true && explanationAdapter?.inferenceAllowed==true}) == true
    }
    func explanationCurrent(_ preview:ExplanationPreview)->Bool {
        do {
            _ = try snapshot()
            if summaryAnswerBasis === preview,let receipt=answerReceipt {return answerCurrent(receipt)}
            return try session.authorized {
                guard preview === explanationDraft || preview === explanationFlight,
                      preview.grant === inferenceGrant,preview.grant.summary === summaryGrant,
                      preview.grant.summary.book==state?.bookID,preview.revision==state?.history.count,
                      preview.stamp==fileStamp,preview.feedStamp==inboxStamp,preview.expires>now(),
                      let adapter=explanationAdapter,adapter.isolated,adapter.inferenceAllowed,
                      adapter.id==preview.providerID else {return false}
                return true
            }
        } catch {return false}
    }
    func cancelExplanation(_ preview: ExplanationPreview) {
        if preview === explanationDraft || preview === explanationFlight || preview === summaryAnswerBasis { revokeInference() }
    }

    func revokeInference(preservingAnswer:Bool=false) {
        if !preservingAnswer {clearAnswerReceipt()}
        inferenceGrant = nil
        explanationDraft = nil
        explanationFlight = nil
    }

    func authorizeInferenceFromNativeView(_ summary: SummaryGrant) throws -> InferenceGrant {
        try session.authorized {
            guard let adapter = explanationAdapter, adapter.isolated, adapter.inferenceAllowed,
                  summary === summaryGrant, summary.book == state?.bookID else { throw FinanceError.denied }
            revokeInference()
            let grant = InferenceGrant(summary)
            inferenceGrant = grant
            return grant
        }
    }

    func previewExplanation(_ grant: InferenceGrant, from: String, until: String,
                            metrics: Set<Metric>) throws -> ExplanationPreview {
        guard grant === inferenceGrant, grant.summary === summaryGrant else { throw FinanceError.denied }
        explanationDraft = nil
        guard explanationFlight == nil, !metrics.isEmpty, !Task.isCancelled else { throw FinanceError.denied }
        let book = try snapshot()
        let summary = try book.ledger.statement(from: from, until: until, liquid: book.liquid, unknown: book.unknown)
        var fields = ["from": from, "until": until, "currency": book.ledger.currency.rawValue]
        for metric in metrics {
            switch metric {
            case .income: fields[metric.rawValue] = String(summary.income)
            case .expense: fields[metric.rawValue] = String(summary.expense)
            case .surplus: fields[metric.rawValue] = String(summary.surplus)
            case .cashFlow: fields[metric.rawValue] = String(summary.cashFlow)
            }
        }
        return try session.authorized {
            let facts=metrics.sorted{$0.rawValue<$1.rawValue}.enumerated().map {index,metric in AnswerEvidence.Fact(ref:"f"+String(index+1),field:metric.rawValue,currency:book.ledger.currency.rawValue,amount_minor:fields[metric.rawValue]!)}
            fields["answer_protocol"]="CNFA0001"
            fields["facts"]=String(decoding:try JSONEncoder().encode(facts),as:UTF8.self)
            let preview = ExplanationPreview(fields,facts:facts,stamp:fileStamp,feedStamp:inboxStamp,provider:explanationAdapter!.id,grant: grant, revision: book.history.count,
                                             expires: now().advanced(by: .seconds(300)))
            explanationDraft = preview
            return preview
        }
    }

    private func checkExplanation(_ preview: ExplanationPreview) throws -> ExplanationAdapter {
        _ = try snapshot()
        return try session.authorized {
            guard !Task.isCancelled, preview === explanationFlight,
                  preview.grant === inferenceGrant, preview.grant.summary === summaryGrant,
                  preview.grant.summary.book == state?.bookID, preview.revision == state?.history.count,
                  preview.expires > now(),preview.stamp==fileStamp,preview.feedStamp==inboxStamp,let adapter = explanationAdapter,
                  adapter.isolated, adapter.inferenceAllowed,adapter.id==preview.providerID else { throw FinanceError.denied }
            return adapter
        }
    }

    func confirmExplanationFromNativeView(_ preview: ExplanationPreview) async throws -> String {
        guard preview === explanationDraft else { throw FinanceError.denied }
        explanationDraft = nil
        explanationFlight = preview
        defer { if explanationFlight === preview { revokeInference(preservingAnswer:true) } }
        do {
            let adapter = try checkExplanation(preview)
            let text = try await adapter.explain(preview.fields)
            _ = try checkExplanation(preview)
            let claims=try AnswerEvidence.parse(text,facts:preview.facts)
            clearAnswerReceipt();summaryAnswerBasis=preview
            let receipt=AnswerReceipt(claims);answerReceipt=receipt
            return receipt.text
        } catch { throw FinanceError.denied }
    }
}
#endif
#endif
