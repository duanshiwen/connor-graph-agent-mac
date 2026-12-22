#if FINANCE_ISOLATED_TESTS
import XCTest
import CryptoKit
@testable import FinanceCore

final class OriginalRetirementInteropTests:XCTestCase,@unchecked Sendable {
    private let book="00000000-0000-4000-8000-000000000001"
    private let key=SymmetricKey(data:Data(repeating:23,count:32))
    private let names=["mac","ios","android","harmony","windows","linux"]
    private func device(_ name:String)->String {"00000000-0000-4000-8000-"+String(format:"%012d",101+names.firstIndex(of:name)!)}
    private func fixture() throws -> (FinanceBlob.Receiver,[FinanceBlob.Part],Data) {
        let url=try XCTUnwrap(Bundle.module.url(forResource:"blob-v1",withExtension:"json"))
        let root=try XCTUnwrap(JSONSerialization.jsonObject(with:Data(contentsOf:url)) as? [String:Any])
        let metadata=try JSONSerialization.data(withJSONObject:["fileKey":root["fileKey"]!,"manifest":root["manifest"]!])
        let scope=try FinanceBlob.Scope(owner:"42",epoch:"1",version:"2")
        var receiver=try FinanceBlob.Receiver(synthetic:metadata,scope:scope)
        let parts=try JSONDecoder().decode([FinanceBlob.Part].self,from:JSONSerialization.data(withJSONObject:root["parts"]!))
        for part in parts {try receiver.receive(part)}
        let raw=try XCTUnwrap(Data(base64Encoded:root["plaintext"] as? String ?? ""))
        XCTAssertEqual(try receiver.read(),raw)
        return (receiver,parts,raw)
    }
    func testWriteNativeRetirementSamples() throws {
        guard let output=ProcessInfo.processInfo.environment["CONNOR_RETIREMENT_OUTPUT"] else {throw XCTSkip("Explicit new output required")}
        let author="mac"
        let (receiver,_,_)=try fixture()
        let announcement=try receiver.sealManifest(book:book,content:key)
        let packetBody=try announcement.open(owner:"42",epoch:"1",key:key)
        let fields=try XCTUnwrap(JSONSerialization.jsonObject(with:packetBody) as? [Any])
        let blob=try XCTUnwrap(fields[5] as? String)
        let local=OriginalRetirement(owner:"42",epoch:"1",book:book,blob:blob,action:"local",device:device(author),command:financeID())
        let deletion=OriginalRetirement(owner:"42",epoch:"1",book:book,blob:blob,action:"delete",device:device(author),command:financeID())
        let records=[announcement,try FinanceRecord.seal(local.raw,owner:"42",epoch:"1",version:"2",key:key),
            try FinanceRecord.seal(deletion.raw,owner:"42",epoch:"1",version:"2",key:key)]
        let encoder=JSONEncoder();encoder.outputFormatting=[.sortedKeys,.withoutEscapingSlashes]
        try encoder.encode(records).write(to:URL(fileURLWithPath:output),options:.withoutOverwriting)
        print("Retirement native producer",author,"three records created")
    }
    func testReadSixNativeRetirementSamples() throws {
        guard let path=ProcessInfo.processInfo.environment["CONNOR_RETIREMENT_INTEROP"] else {throw XCTSkip("Six immutable inputs required")}
        let folder=URL(fileURLWithPath:path,isDirectory:true)
        let (_,parts,expected)=try fixture()
        var original:Data?
        var ids=Set<String>(),nonces=Set<String>()
        var allLocal=[OriginalRetirement]()
        for name in names {
            let records=try JSONDecoder().decode([FinanceRecord].self,from:Data(contentsOf:folder.appendingPathComponent(name+".json")))
            XCTAssertEqual(records.count,3)
            for record in records {XCTAssertTrue(ids.insert(record.recordId).inserted);XCTAssertTrue(nonces.insert(record.envelope.nonce).inserted)}
            let raw=try records[0].open(owner:"42",epoch:"1",key:key)
            if let original {XCTAssertEqual(raw,original)} else {original=raw}
            let scope=try FinanceBlob.Scope(owner:"42",epoch:"1",version:"2")
            var receiver=try FinanceBlob.Receiver(remote:records[0],scope:scope,book:book,content:key)
            let escaped=Data(String(decoding:raw,as:UTF8.self).replacingOccurrences(of:"/",with:"\\/").replacingOccurrences(of:",",with:", ").utf8)
            let alias=try FinanceRecord.seal(escaped,owner:"42",epoch:"1",version:"2",key:key)
            let aliasReceiver=try FinanceBlob.Receiver(remote:alias,scope:scope,book:book,content:key)
            XCTAssertEqual(try receiver.manifestIdentity(book:book),try aliasReceiver.manifestIdentity(book:book))
            for part in parts {try receiver.receive(part)}
            XCTAssertEqual(try receiver.read(),expected)
            let local=try OriginalRetirement.decode(records[1].open(owner:"42",epoch:"1",key:key))
            let deletion=try OriginalRetirement.decode(records[2].open(owner:"42",epoch:"1",key:key))
            XCTAssertEqual(local.owner,"42");XCTAssertEqual(local.epoch,"1");XCTAssertEqual(local.book,book)
            XCTAssertEqual(local.device,device(name));XCTAssertEqual(local.action,"local")
            XCTAssertEqual(deletion.device,device(name));XCTAssertEqual(deletion.action,"delete")
            XCTAssertEqual(local.blob,deletion.blob);XCTAssertNotEqual(local.command,deletion.command)
            XCTAssertTrue(OriginalRetirement.permits([local],device:device(name),network:false))
            XCTAssertFalse(OriginalRetirement.permits([local],device:financeID(),network:false))
            XCTAssertFalse(OriginalRetirement.permits([local],device:device(name),network:true))
            allLocal.append(local)
            for order in [[local,deletion],[deletion,local],[local,deletion,local,deletion]] {
                var state=OriginalRetirement.State()
                for item in order {try state.add(item)}
                for reader in names {
                    XCTAssertFalse(OriginalRetirement.permits(state.forBlob(local.blob),device:device(reader),network:false))
                    XCTAssertFalse(OriginalRetirement.permits(state.forBlob(local.blob),device:device(reader),network:true))
                }
            }
            print("Retirement native reader",name,"three envelopes, two original parts, local and delete precedence passed")
        }
        for name in names {XCTAssertFalse(OriginalRetirement.keep(allLocal,device:device(name)))}
        XCTAssertEqual(ids.count,18);XCTAssertEqual(nonces.count,18)
    }
}
#endif