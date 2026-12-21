#if FINANCE_ISOLATED_TESTS
import Foundation
import CryptoKit

struct DeviceSlot: Codable, Equatable, Sendable {
    typealias Address = SyntheticDevicePackage.Context
    let address: Address
    let package: Data
    var retired = false

    // Only a trusted device adapter may supply the private key and validate membership.
    struct Access: Sendable {
        let scope: FinanceSession.Scope
        let recipient: Curve25519.KeyAgreement.PrivateKey
        let trusted: @Sendable (Address) -> Bool
        func check(_ slot: DeviceSlot) throws {
            let a = slot.address
            guard !slot.retired, a.recipient == scope.device, a.user == scope.owner, a.epoch == scope.epoch,
                  a.recipientPublic == recipient.publicKey.rawRepresentation, trusted(a)
            else { throw FinanceError.denied }
        }

        func unlock(_ slot: DeviceSlot) throws -> SyntheticDevicePackage.Content {
            try check(slot)
            let result = try SyntheticDevicePackage.open(slot.package, context: slot.address, recipient: recipient)
            try check(slot)
            return result
        }

        func verify(_ next: DeviceSlot, after prior: DeviceSlot?, source: SymmetricKey?) throws {
            let material = try unlock(next)
            guard material.source == source else { throw FinanceError.denied }
            if let prior {
                let old = try unlock(prior)
                guard material.source == old.source, material.keys.count > old.keys.count,
                      material.keys.starts(with: old.keys) else { throw FinanceError.stale }
            }
            try check(next)
        }
    }

    struct Preview: Equatable, Sendable {
        let id: String
        let address: Address
        let previous: String?
    }
    struct Draft: Sendable {
        let preview: Preview
        let previous: DeviceSlot?
        let next: DeviceSlot
        let expires: ContinuousClock.Instant
    }
}
#endif
