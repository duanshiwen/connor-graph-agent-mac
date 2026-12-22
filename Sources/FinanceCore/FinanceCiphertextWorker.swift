#if FINANCE_ISOLATED_TESTS
import Foundation
import CryptoKit

/// Separate staging store. The key encrypts only transport ciphertext and is
/// never the ledger content key. No apply, decrypt, upload or receipt exists.
actor FinanceCiphertextWorker {
    private let transport:SyntheticFinancePull
    private let file:URL
    private let storageKey:SymmetricKey
    private let allowed:@Sendable () -> Bool
    private var receiving=false
    private var paused=false
    init(transport:SyntheticFinancePull,file:URL,storageKey:SymmetricKey,
         allowed:@escaping @Sendable () -> Bool) {
        self.transport=transport;self.file=file;self.storageKey=storageKey;self.allowed=allowed
    }
    func receive(pageBudget:Int=4) async throws {
        guard (1...16).contains(pageBudget),!receiving,!paused else {throw FinanceError.denied}
        receiving=true;defer{receiving=false}
        do {
        var inbox=FinanceInbox(owner:transport.scope.owner,epoch:transport.scope.epoch)
        let aad=Data(("finance-background-ciphertext-v1|"+transport.scope.owner+"|"+transport.scope.epoch+"|"+transport.scope.device).utf8)
        try check()
        if FileManager.default.fileExists(atPath:file.path) {
            let bytes=try Data(contentsOf:file)
            guard bytes.count<=64*1024*1024 else {throw FinanceError.invalid}
            let plain=try AES.GCM.open(AES.GCM.SealedBox(combined:bytes),using:storageKey,authenticating:aad)
            inbox=try JSONDecoder().decode(FinanceInbox.self,from:plain)
            guard inbox.owner==transport.scope.owner,inbox.epoch==transport.scope.epoch,inbox.applied==0 else {throw FinanceError.denied}
        }
        for _ in 0..<pageBudget {
            try check()
            let token=try await transport.challenge()
            try check()
            let after=inbox.received
            let page=try await transport.request(token,after:after,through:after<inbox.highWater ? inbox.highWater:nil,limit:100)
            try check()
            try inbox.accept(after:String(after),data:page)
            let encoded=try JSONEncoder().encode(inbox)
            guard encoded.count<=48*1024*1024 else {throw FinanceError.invalid}
            let sealed=try AES.GCM.seal(encoded,using:storageKey,authenticating:aad)
            guard let bytes=sealed.combined else {throw FinanceError.corrupt}
            try check()
            try bytes.write(to:file,options:.atomic)
            if inbox.received==inbox.highWater{return}
        }
        } catch {
            // A new independent grant creates a fresh worker. Connectivity
            // must never revive a rejected device or changed epoch.
            if !(error is CancellationError) && !(error is SyntheticFinancePull.Failure) {paused=true}
            throw error
        }
    }
    private func check() throws {
        try Task.checkCancellation()
        guard allowed() else {throw FinanceError.denied}
    }
}
#endif