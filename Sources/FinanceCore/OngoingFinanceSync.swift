#if FINANCE_ISOLATED_TESTS
import Foundation
import CryptoKit

/// Independently issued ongoing permission, never a consumed review ticket.
final class OngoingFinanceSync:@unchecked Sendable {
    private let lock=NSLock()
    private var enabled:Bool
    private let service:FinanceService
    private let source:SyntheticFinancePull
    private let access:ImportSendAccess
    private let book:String
    init(service:FinanceService,book:String,transport:SyntheticFinancePull,
         activeDeviceKey:Data,version:Int64,keys:[String:SymmetricKey],authorized:Bool) throws {
        guard authorized,transport.scope==service.session.scope,
              transport.signer.publicKey.rawRepresentation==activeDeviceKey else {throw FinanceError.denied}
        self.enabled=true;self.service=service;self.source=transport;self.book=book
        self.access=ImportSendAccess(session:service.session,book:book,signingKey:activeDeviceKey,
                                     enabled:true,version:version,keys:keys)
        try check()
    }
    func revoke() {lock.withLock {enabled=false};access.revoke()}
    private func check() throws {
        try Task.checkCancellation()
        guard lock.withLock({enabled}) else {throw FinanceError.denied}
        try service.session.authorized(writing:true) {}
        try access.check(service.session,book:book,transport:source)
    }
    private var transport:SyntheticFinancePull {
        SyntheticFinancePull(scope:source.scope,signer:source.signer) { [self] request in
            try check()
            let reply=try await source.send(request)
            try check()
            return reply
        }
    }
    @MainActor func pipeline() -> FinanceSyncScheduler.Pipeline {
        .init(authorized:{(try? self.check()) != nil},validateDevice:{
            try self.check()
            _ = try await self.transport.challenge()
            try self.check()
        },pull:{
            try self.check()
            try await self.service.bindRetirementAccess(self.access)
            let progress=try await self.service.pullSynthetic(scope:self.source.scope,transport:self.transport,pageBudget:10)
            try self.check()
            guard progress.complete else {throw SyntheticFinancePull.Failure.transient}
        },merge:{
            try self.check()
            _ = try await self.service.inspectEntities(self.access)
            try self.check()
        },upload:{
            try self.check()
            try await self.service.dispatchPrepared(access:self.access,transport:self.transport)
            try self.check()
        },transient:{$0 is SyntheticFinancePull.Failure})
    }
}
#endif