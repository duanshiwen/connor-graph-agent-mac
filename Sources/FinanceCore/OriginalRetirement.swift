#if FINANCE_ISOLATED_TESTS
import Foundation
import CryptoKit
import Darwin

extension Notification.Name {static let connorOriginalRetired=Notification.Name("ConnorFinanceOriginalRetired")}

struct OriginalRetirement:Codable,Equatable,Sendable {
    let owner,epoch,book,blob,action,device,command:String
    static func decode(_ raw:Data) throws -> Self {
        guard raw.count<=4096,let row=try JSONSerialization.jsonObject(with:raw) as? [String],row.count==8,row[0]=="CNFT0001",
              [row[1],row[2]].allSatisfy({Int64($0).map{$0>0} == true}),
              [3,4,6,7].allSatisfy({index in UUID(uuidString:row[index])?.uuidString.lowercased()==row[index] && row[index] != "00000000-0000-0000-0000-000000000000"}),
              ["delete","local"].contains(row[5]) else {throw FinanceError.invalid}
        // Integer conversion must preserve the original string (no signs/zeros).
        guard let owner=Int64(row[1]),String(owner)==row[1],let epoch=Int64(row[2]),String(epoch)==row[2] else {throw FinanceError.invalid}
        return Self(owner:row[1],epoch:row[2],book:row[3],blob:row[4],action:row[5],device:row[6],command:row[7])
    }
    var raw:Data {get throws {try JSONEncoder().encode(["CNFT0001",owner,epoch,book,blob,action,device,command])}}
    static func keep(_ markers:[Self],device:String) -> Bool {
        !markers.isEmpty && markers.allSatisfy{$0.action=="local" && $0.device==device}
    }
    static func permits(_ markers:[Self],device:String,network:Bool)->Bool {
        markers.isEmpty || (!network && keep(markers,device:device))
    }
    struct Pending:Codable,Sendable {
        let marker:OriginalRetirement
        let packet:FinanceRecord
        let references:[String]
        var cursor:Int64?
        var remoteDeleted=false
    }
    struct State:Codable,Sendable {
        var markers=[OriginalRetirement]()
        var originalRoots:[String]?
        var pending=[Pending]()
        mutating func add(_ value:OriginalRetirement) throws {
            if let previous=markers.first(where:{$0.command==value.command}) {
                guard previous==value else {throw FinanceError.corrupt};return
            }
            markers.append(value)
        }
        func forBlob(_ id:String)->[OriginalRetirement] {markers.filter{$0.blob==id}}
    }
    /// Monotone, account/epoch/book registry outside selectable backup branches.
    /// Its key protects only tombstones/outbox, not original content. Old backup
    /// restoration cannot replace this separate registry.
    struct Store {
        let file:URL
        let key:SymmetricKey
        let aad:Data
        init(scope:FinanceSession.Scope,book:String,source:SymmetricKey) throws {
            aad=try JSONEncoder().encode(["finance_retired_originals_v1",scope.owner,scope.epoch,book])
            let root:URL
            if let isolated=ProcessInfo.processInfo.environment["CONNOR_FINANCE_RETIREMENT_ROOT"] {
                root=URL(fileURLWithPath:isolated,isDirectory:true)
            } else {
                root=try FileManager.default.url(for:.applicationSupportDirectory,in:.userDomainMask,appropriateFor:nil,create:true)
                    .appendingPathComponent("ConnorFinanceRetirements",isDirectory:true)
            }
            try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            guard try root.resourceValues(forKeys:[.isSymbolicLinkKey]).isSymbolicLink != true else {throw FinanceError.corrupt}
            file=root.appendingPathComponent(SHA256.hash(data:aad).map{String(format:"%02x",$0)}.joined())
            key=HKDF<SHA256>.deriveKey(inputKeyMaterial:source,salt:aad,info:Data("retirements".utf8),outputByteCount:32)
        }
        func read() throws -> State {
            guard FileManager.default.fileExists(atPath:file.path) else {return State()}
            let attrs=try file.resourceValues(forKeys:[.isSymbolicLinkKey,.isRegularFileKey,.fileSizeKey])
            guard attrs.isSymbolicLink != true,attrs.isRegularFile==true,(attrs.fileSize ?? Int.max)<=16*1024*1024 else {throw FinanceError.corrupt}
            let sealed=try Data(contentsOf:file)
            return try JSONDecoder().decode(State.self,from:AES.GCM.open(AES.GCM.SealedBox(combined:sealed),using:key,authenticating:aad))
        }
        func update(_ mutate:(inout State)throws->Void) throws {
            let fd=Darwin.open(file.appendingPathExtension("lock").path,O_CREAT|O_RDWR|O_CLOEXEC|O_NOFOLLOW,0o600)
            guard fd>=0 else {throw FinanceError.denied}
            defer{Darwin.close(fd)}
            guard flock(fd,LOCK_EX)==0 else {throw FinanceError.denied}
            defer{flock(fd,LOCK_UN)}
            var state=try read()
            try mutate(&state)
            try write(state)
        }
        func write(_ state:State) throws {
            let raw=try JSONEncoder().encode(state)
            guard raw.count<=12*1024*1024,let sealed=try AES.GCM.seal(raw,using:key,authenticating:aad).combined else {throw FinanceError.invalid}
            try sealed.write(to:file,options:.atomic)
        }
    }
}
#endif