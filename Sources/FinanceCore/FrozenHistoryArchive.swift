#if FINANCE_ISOLATED_TESTS
import Foundation

extension FrozenEntityEvidence.Audit {
    func portableHistory() throws -> EntityArchive.History {
        var rows=[Data](),imports=[String:Data]()
        for input in inputs {
            let json=try JSONSerialization.jsonObject(with:input.body) as? [String:Any]
            if (json?["kind"] as? String)?.hasPrefix("entity.")==true { rows.append(input.body) }
            else { imports[input.record]=input.body }
        }
        rows += localChanges ?? []
        return EntityArchive.History(rows:rows,imports:imports,cuts:monthCuts ?? [:])
    }
}

// An archival receipt is an assertion by the old device. It never authorizes delivery.
extension EntityArchive {
    struct FrozenHistory {
        var history:History
        let packets:[FinanceRecord]
        let receipts:[FrozenEntityEvidence.Receipt]?
    }

    private func frozenLines(_ value:FrozenHistory) throws -> [String] {
        guard (1...4096).contains(value.packets.count),
              value.packets.reduce(0,{ $0+$1.envelope.ciphertext.utf8.count })<=16<<20 else { throw FinanceError.invalid }
        let frozen=try FrozenEntityEvidence(book:book,packets:value.packets,receipts:value.receipts)
        try frozen.verify(book,owner:owner,epoch:epoch)
        let marks=Dictionary(uniqueKeysWithValues:(value.receipts ?? []).map { ($0.record,$0) })
        var nonces=Set<String>(),lines=[String]()
        for packet in value.packets.sorted(by:{ $0.recordId<$1.recordId }) {
            let e=packet.envelope
            guard nonces.insert(e.keyVersion+"/"+e.nonce).inserted else { throw FinanceError.invalid }
            var state="||pending"
            if let mark=marks[packet.recordId] {
                guard PostingDigests.validID(mark.device) else { throw FinanceError.invalid }
                state=mark.device+"|"+String(mark.cursor)+"|"+(mark.verified ? "verified" : "awaiting")
            }
            lines.append([packet.recordId,e.keyVersion,e.nonce,e.ciphertext,state].joined(separator:"|"))
        }
        return lines
    }

    func sealFrozen(_ value:FrozenHistory,material:String) throws -> Data {
        let lines=try frozenLines(value)
        let nested=try seal(value.history,material:material)
        guard lines.reduce(0,{ $0+$1.utf8.count+1 })+4*((nested.count+2)/3)<=16<<20 else { throw FinanceError.invalid }
        let header=["CNFZ0001",owner,epoch,book,nested.base64EncodedString(),String(lines.count)]
        var bytes=Data(((header+lines).joined(separator:"\n")+"\n").utf8)
        defer { bytes.resetBytes(in:bytes.indices) }
        return try BackupContainer.seal(bytes,material:material)
    }

    func readFrozen(_ archive:Data,material:String) throws -> FrozenHistory {
        var bytes=try BackupContainer.open(archive,material:material)
        defer { bytes.resetBytes(in:bytes.indices) }
        guard bytes.allSatisfy({ $0<128 }) else { throw FinanceError.invalid }
        let lines=bytes.split(separator:10,maxSplits:4103,omittingEmptySubsequences:false).map { String(decoding:$0,as:UTF8.self) }
        guard (8...4103).contains(lines.count),lines.last=="",Array(lines.prefix(4))==["CNFZ0001",owner,epoch,book],
              lines[5]==String(lines.count-7),let inner=Data(base64Encoded:lines[4]),inner.count>68,
              inner.base64EncodedString()==lines[4],inner.dropFirst(8).prefix(12) != archive.dropFirst(8).prefix(12) else { throw FinanceError.invalid }
        let history=try read(inner,material:material)
        var packets=[FinanceRecord](),marks=[FrozenEntityEvidence.Receipt]()
        let rows=Array(lines.dropFirst(6).dropLast())
        for line in rows {
            let f=line.split(separator:"|",maxSplits:7,omittingEmptySubsequences:false).map(String.init)
            guard f.count==7 else { throw FinanceError.invalid }
            packets.append(.init(recordId:f[0],envelope:.init(alg:"A256GCM",keyVersion:f[1],nonce:f[2],ciphertext:f[3])))
            if f[6] != "pending" {
                guard let cursor=Int64(f[5]) else { throw FinanceError.invalid }
                marks.append(.init(device:f[4],record:f[0],cursor:cursor,verified:f[6]=="verified"))
            }
        }
        let result=FrozenHistory(history:history,packets:packets,receipts:marks.isEmpty ? nil : marks)
        guard try frozenLines(result)==rows else { throw FinanceError.invalid }
        return result
    }
}
#endif
