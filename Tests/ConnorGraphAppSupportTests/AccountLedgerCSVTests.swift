import Foundation
import Testing
@testable import ConnorGraphAppSupport

// Static source checks only in this Windows workspace; Swift tests have not run.
@Suite("Delimited ledger import text")
struct AccountLedgerCSVTests {
    @Test func strictByteDecodeRetainsBomAndNonBmpText() throws {
        let bytes = Data("\u{FEFF}\u{FEFF}a\r\n😀".utf8)
        #expect(try Data(AccountLedgerCSV.decodeUTF8(bytes).utf8) == bytes)
        for invalid in [[UInt8(0xC0),0x80],[UInt8(0xED),0xA0,0x80],[UInt8(0xF4),0x90,0x80,0x80],[UInt8(0xE2),0x82]] { #expect(throws: AccountLedgerError.self) { try AccountLedgerCSV.decodeUTF8(Data(invalid)) } }
    }
    @Test func headersUseLiteralUtf8IdentityAndCellsEnforceFourByteUnicodeLimits() throws {
        let d = try AccountLedgerCSV.parse(" é ,e\u{301},\u{FEFF}value,\u{A0}label\u{A0}\n1,2,3,4")
        #expect(d.headers.map { Array($0.utf8) } == ["é","e\u{301}","\u{FEFF}value","\u{A0}label\u{A0}"].map { Array($0.utf8) })
        #expect(try AccountLedgerCSV.parse("a\n" + String(repeating: "😀",count: 16384)).rows[0].cells[0].utf8.count == 65536)
        #expect(throws: AccountLedgerError.self) { try AccountLedgerCSV.parse("a\n" + String(repeating: "😀",count: 16385)) }
    }
    @Test func quotedCellsPreserveMoneyTextEscapesAndPhysicalLines() throws {
        let d = try AccountLedgerCSV.parse("\u{FEFF}date,note,amount\r\n2026-01-01,\"咖啡,\"\"双份\"\"\r\n保留第二行\",38.00\r\n2026-01-02, =1+1 ,0.01\n")
        #expect(d.headers == ["date","note","amount"]); #expect(d.rows.count == 2); #expect(d.rows[0].startLine == 2); #expect(d.rows[1].startLine == 4)
        #expect(d.rows[0].cells[1] == "咖啡,\"双份\"\r\n保留第二行"); #expect(d.rows[0].cells[2] == "38.00"); #expect(d.rows[1].cells[1] == " =1+1 "); #expect(d.rows.allSatisfy { $0.error == nil })
    }
    @Test func blanksAndWrongWidthsRemainAndTrailingNewlineAddsNothing() throws {
        let d = try AccountLedgerCSV.parse(" a ; b \r\n\r\n\"\";\"\"\rleft;right;extra\n",delimiter: 59)
        #expect(d.headers == ["a","b"]); #expect(d.rows.count == 3); #expect(d.rows[0].startLine == 2); #expect(d.rows[0].cells.count == 1); #expect(d.rows[0].error != nil); #expect(d.rows[1].error == nil); #expect(d.rows[2].error != nil)
        #expect(try AccountLedgerCSV.parse("a,b\n1,").rows.count == 1); #expect(try AccountLedgerCSV.parse("a,b\n").rows.isEmpty)
        #expect(try AccountLedgerCSV.parse("header\n\"a\nb\"").rows[0].cells[0] == "a\nb"); #expect(try AccountLedgerCSV.parse("a\tb\n1\t2",delimiter: 9).rows[0].cells[1] == "2")
    }
    @Test func malformedTextAndLimitsNeverReturnAPartialDocument() throws {
        let invalid = ["","\u{FEFF}","a,a\n1,2","a, \n1,2","a\n\"missing","a\nno\"quote","a\n\"closed\" tail","a\n\0","a\n" + String(repeating: "汉",count: 21846),(0...256).map(String.init).joined(separator: ","),"a\n" + String(repeating: "x\n",count: 100001),String(repeating: "x",count: 20 * 1024 * 1024 + 1)]
        for input in invalid { #expect(throws: AccountLedgerError.self) { try AccountLedgerCSV.parse(input) } }
        #expect(throws: AccountLedgerError.self) { try AccountLedgerCSV.parse("a\nx",delimiter: 124) }
        #expect(throws: AccountLedgerError.self) { try AccountLedgerCSV.parse(data: Data([0x61,0x0A,0xED,0xA0,0x80])) }
        #expect(try AccountLedgerCSV.parse("a\n" + String(repeating: "x",count: 65536)).rows[0].cells[0].utf8.count == 65536)
    }
}
