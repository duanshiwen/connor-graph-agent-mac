import Foundation
import CryptoKit

extension StatementCSV {
    private static func walletRows(_ bytes: Data) throws -> [[String]] {
        if bytes.starts(with: [80, 75, 3, 4]) { return try WalletWorkbook.read(bytes) }
        return try rows(bytes)
    }

    enum Wallet: String, CaseIterable, Sendable {
        case wechat, alipay, bank
        var version: String { rawValue + "-v1" }
        var header: [String] {
            if self == .bank {
                 return "交易时间,银行流水号,收支,金额,币种,商户,支付渠道,渠道订单号,状态".components(separatedBy: ",")
             }
             let fields = self == .wechat
                ? "交易时间,交易类型,交易对方,商品,收/支,金额(元),支付方式,当前状态,交易单号,商户单号,备注"
                : "交易时间,交易分类,交易对方,对方账号,商品说明,收/支,金额,收/付款方式,交易状态,交易订单号,商家订单号,备注"
            return fields.components(separatedBy: ",")
        }
    }

    struct RefundCandidate: Sendable {
        let line: Int
        let day: String
        let amount: Int64
        let key: String

        static func proof(_ digest:String,source:SymmetricKey) -> Data {
            Data(HMAC<SHA256>.authenticationCode(for:Data(("refund-hold-v1:"+digest).utf8),using:source))
        }
    }

    struct WalletPreview: Sendable {
        let incomplete:[PaymentStatus]
        let recovered:[Int:String]
        let statusReview:[Int]
        let firstDay, lastDay: String?
        let refunds: [RefundCandidate]
        var totals: String {
            var debit = Decimal.zero, credit = Decimal.zero
            for revision in preview.command.changes {
                guard let tx = revision.replacement else { continue }
                for item in tx.entries {
                    if item.amount > 0 { debit += Decimal(item.amount) }
                    else { credit -= Decimal(item.amount) }
                }
            }
            return "新增 CNY 借 \(debit / 100) · 贷 \(credit / 100) · 差额 \((debit - credit) / 100)"
        }
        let wallet: Wallet
        let headerLine: Int
        let added, excluded: [Int]
        let preview: Preview
        let evidence: [BankEvidence]
        var total: Int { preview.total + excluded.count }
    }

    fileprivate static func identifier(_ value: String) -> Bool {
        (1...128).contains(value.utf8.count) && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }

    private static func paymentDay(_ timestamp: String) -> String? {
        let day = String(timestamp.prefix(10))
        guard timestamp.utf8.count == 19, validDate(day), timestamp.hasPrefix(day + " ") else { return nil }
        let parts = timestamp.suffix(8).split(separator: ":")
        guard parts.count == 3, parts.allSatisfy({ $0.utf8.count == 2 && $0.utf8.allSatisfy { (48...57).contains($0) } }),
              parts[0] < "24", parts[1] < "60", parts[2] < "60" else { return nil }
        return day
    }

    // sourceAccount identifies the external wallet, not the card used to pay.
    // The caller supplies the exact channel mapping approved by the user.
    static func walletPreview(_ bytes: Data, sourceAccount: String, channels: [String: String],
                              expense: String, journal: Journal, sourceKey: SymmetricKey) throws -> WalletPreview {
        guard sourceKey.bitCount == 256, identifier(sourceAccount), journal.ledger.currency == .CNY,
              journal.ledger.accounts[expense] == .expense else { throw FinanceError.invalid }
        let table = try walletRows(bytes)
        func trim(_ row: [String]) -> [String] {
            row.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        }
        let matches = table.prefix(32).enumerated().compactMap { index, row -> (Int, Wallet)? in
            let fields = trim(row)
            return Wallet.allCases.first(where: { $0.header == fields }).map { (index, $0) }
        }
        guard matches.count == 1, let (header, wallet) = matches.first else { throw FinanceError.unsupported }
        guard !table.prefix(header).contains(where: { $0.contains(where: isFormula) }) else { throw FinanceError.invalid }
        if wallet == .bank {
             guard header == 0, table.first == wallet.header, !bytes.starts(with: [80, 75, 3, 4]),
                   channels.count == 1, let account = channels["银行"], identifier(account) else { throw FinanceError.invalid }
         }
        var evidence = [BankEvidence]()
        let saved = journal.bankRecords
        var claimed = Set(saved.values.compactMap { $0.target == nil ? nil : $0.wallet })
        var incomplete=[PaymentStatus]()
        var statuses=[String:String]()
        var observed=[String:[Int]]()
        var held=Set<Int>()
        func track(_ number:String,_ status:String,_ index:Int) {
            if let previous=statuses[number],previous != status,let lines=observed[number] {
                if let first=lines.first,!held.contains(first) { held.formUnion(lines) }
            }
            if let first=observed[number]?.first,held.contains(first) { held.insert(index) }
            statuses[number]=status
            observed[number,default:[]].append(index)
        }
        var firstDay: String?, lastDay: String?
        var refunds = [String: RefundCandidate]()
        var seenRefunds = Set<String>()
        var seenBank = [String: [String]]()
         let direction = wallet == .bank ? 2 : (wallet == .wechat ? 4 : 5)
        let success = wallet == .wechat ? "支付成功" : "交易成功"
        let columns = wallet.header.count
        var known = [String: Posting]()
        for tx in journal.ledger.transactions {
            if let key = tx.strong_key { known[key] = tx }
        }
        var changes = [Revision](), added = [Int](), excluded = [Int]()
        var duplicates = [Int](), invalid = [Int](), review = [Int]()
        for (index, raw) in table.enumerated().dropFirst(header + 1) {
            if index.isMultiple(of: 64) { try Task.checkCancellation() }
            let line = index + 1
            let row = trim(raw)
            guard row.first != "交易时间" else { throw FinanceError.unsupported }
            guard row.count == columns, !row.contains(where: isFormula), let day = paymentDay(row[0])
            else { invalid.append(line); continue }
            var money = row[direction + 1]
            if wallet != .bank && (money.first == "¥" || money.first == "￥") { money.removeFirst() }
            guard let amount = try? Currency.CNY.parse(money) else { invalid.append(line); continue }
            firstDay = min(firstDay ?? day, day)
            lastDay = max(lastDay ?? day, day)
            let material: Data, account: String
            var matchOnly = false
            if wallet == .bank {
                let number = row[1], channel = row[6], order = row[7]
                if identifier(number) {
                    track(number,row[8],line)
                    if row[8] != "成功",let card=channels["银行"] {
                        let identity=Data("bank:v1:\(sourceAccount):\(card):payment:\(number)".utf8)
                        let digest=HMAC<SHA256>.authenticationCode(for:identity,using:sourceKey)
                            .map { String(format:"%02x",$0) }.joined()
                        if saved[digest] != nil || known[digest] != nil { held.insert(line) }
                    }
                    if let prior = seenBank[number] {
                        if prior == raw { duplicates.append(line) } else { review.append(line) }
                        continue
                    }
                    seenBank[number] = raw
                }
                if row[8] == "失败" { excluded.append(line); continue }
                guard row[8] == "成功", row[2] == "支出", row[4] == "CNY", !row[5].isEmpty,
                      !["转账","退款","提现","充值","还款"].contains(where:{ row[5].contains($0) }),
                      identifier(number), let funding = channels["银行"] else { review.append(line); continue }
                account = funding
                if channel == "bank", order.isEmpty {
                    material = Data("bank:v1:\(sourceAccount):\(account):payment:\(number)".utf8)
                } else if ["wechat", "alipay"].contains(channel), identifier(order) {
                    matchOnly = true
                    material = Data("wallet:v1:\(channel):\(sourceAccount):payment:\(order)".utf8)
                } else { review.append(line); continue }
            } else {
                let status = row[direction + 3], order = row[direction + 4]
                if row[1].contains("退款"), identifier(order) {
                    let data = Data("wallet:v1:\(wallet.rawValue):\(sourceAccount):refund:\(order)".utf8)
                    let digest = HMAC<SHA256>.authenticationCode(for: data, using: sourceKey)
                        .map { String(format: "%02x", $0) }.joined()
                    if known[digest] != nil,!["退款成功","交易成功","已到账"].contains(status) { held.insert(line) }
                    if !seenRefunds.insert(digest).inserted {
                        refunds[digest] = nil
                    } else if row[direction] == "收入", ["退款", "商户退款", "退款到账"].contains(row[1]),
                              ["退款成功", "交易成功", "已到账"].contains(status), known[digest] == nil {
                        refunds[digest] = RefundCandidate(line: line, day: day, amount: amount, key: digest)
                    }
                }
                if row[direction]=="支出",!row[1].contains("退款"),identifier(order) {
                    track(order,status,line)
                    if status != success {
                        let identity=Data("wallet:v1:\(wallet.rawValue):\(sourceAccount):payment:\(order)".utf8)
                        let digest=HMAC<SHA256>.authenticationCode(for:identity,using:sourceKey)
                            .map { String(format:"%02x",$0) }.joined()
                        if known[digest] != nil { held.insert(line) }
                        else if PaymentStatus.allowed.contains(status) {
                            incomplete.append(PaymentStatus(key:digest,state:status,day:day,amount:amount,
                                line:line,revision:journal.history.count,proof:PaymentStatus.proof(digest,source:sourceKey)))
                        }
                    }
                }
                if ["支付失败", "交易失败", "交易关闭", "已关闭"].contains(status) {
                    excluded.append(line)
                    continue
                }
                guard status == success, row[direction] == "支出", identifier(order), !row[1].isEmpty,
                      !["转账", "退款", "还款", "提现", "充值"].contains(where: { row[1].contains($0) }),
                      !row[direction + 2].isEmpty, let funding = channels[row[direction + 2]]
                else { review.append(line); continue }
                account = funding
                material = Data("wallet:v1:\(wallet.rawValue):\(sourceAccount):payment:\(order)".utf8)
            }
            guard let kind = journal.ledger.accounts[account], kind == .asset || kind == .liability
            else { review.append(line); continue }
            let key = HMAC<SHA256>.authenticationCode(for: material, using: sourceKey)
                .map { String(format: "%02x", $0) }.joined()
            let tx = try Posting(id: financeID(), business_date: day,
                                 entries: [Entry(expense, amount), Entry(account, -amount)], strong_key: key)
            if wallet == .bank {
                let bank = HMAC<SHA256>.authenticationCode(
                    for: Data("bank:v1:\(sourceAccount):\(account):payment:\(row[1])".utf8), using: sourceKey
                ).map { String(format: "%02x", $0) }.joined()
                if matchOnly {
                    let rowEvidence = BankEvidence(bank: bank, wallet: key, account: account, day: day,
                                                   amount: amount, line: line, revision: journal.history.count)
                    if let prior = saved[bank] {
                        if prior.sameSource(rowEvidence), let target = prior.target, target == known[key]?.id,
                           prior.matches(known[key], in: journal) { duplicates.append(line) }
                        else { review.append(line) }
                    } else if known[bank] != nil {
                        review.append(line)
                    } else {
                        var item = rowEvidence
                        if item.matches(known[key], in: journal), claimed.insert(key).inserted {
                            item.target = known[key]?.id
                            duplicates.append(line)
                        } else { review.append(line) }
                        evidence.append(item)
                    }
                    continue
                }
                if saved[bank] != nil { review.append(line); continue }
            }
            if let old = known[key] {
                if old.business_date == day && old.entries == tx.entries && old.original_tx_id == nil {
                    duplicates.append(line)
                } else { review.append(line) }
            } else if matchOnly || tx.entries.contains(where: {
                journal.archived.contains($0.account) || day < (journal.openingDates[$0.account] ?? "0001-01-01")
            }) {
                review.append(line)
            } else {
                known[key] = tx
                changes.append(Revision(txID: tx.id, parent: nil, replacement: tx))
                added.append(line)
            }
        }
        if !held.isEmpty {
            changes=changes.indices.filter { !held.contains(added[$0]) }.map { changes[$0] }
            added.removeAll(where:held.contains)
            duplicates.removeAll(where:held.contains)
            excluded.removeAll(where:held.contains)
            evidence.removeAll { held.contains($0.line) }
            review=Set(review).union(held).sorted()
        }
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let command = Mutation(requestID: financeID(), bookID: journal.bookID, currency: .CNY, changes: changes)
        let preview = Preview(fileHash: hash, command: command, duplicates: duplicates, invalid: invalid, review: review)
        let prior=journal.recordedPayments
        var recovered=[Int:String]()
        for i in changes.indices {
            if let key=changes[i].replacement?.strong_key,let previous=prior[key] {
                recovered[added[i]]=previous.state
            }
        }
        incomplete.removeAll { held.contains($0.line) || prior[$0.key]?.state==$0.state }
        return WalletPreview(incomplete:incomplete,recovered:recovered,statusReview:held.sorted(),firstDay: firstDay, lastDay: lastDay, refunds: refunds.values.sorted { $0.line < $1.line },
                             wallet: wallet, headerLine: header + 1, added: added, excluded: excluded, preview: preview, evidence: evidence)
    }
}

struct WalletReceipt: Codable, Sendable, Equatable {
    let fileHash, version: String
    let mapping: Data
    let revision: Int
    let added: [Int]
    var savedMapping: WalletMapping? = nil
    #if FINANCE_ISOLATED_TESTS
    var importBatch: String? = nil
    var sendBinding: ImportBatchOutbox.Binding? = nil
    #endif

    var supportsWithdrawal: Bool {
        #if FINANCE_ISOLATED_TESTS
        if importBatch != nil {
            return version == "import-batch-v1" && added == Array(1...max(1, added.count))
        }
        #endif
        return StatementCSV.Wallet.allCases.contains { $0.version == version } && added.allSatisfy { $0 >= 2 }
    }
}

struct WalletSelection: Sendable {
    let id: String
    let wallet: StatementCSV.Wallet
    let channels: [String]
}

struct WalletMapping: Codable, Sendable, Equatable {
    let sourceAccount, expense: String
    let channels: [String: String]
}

extension WalletMapping {
    func digest(using sourceKey: SymmetricKey) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return Data(HMAC<SHA256>.authenticationCode(for: try encoder.encode(self), using: sourceKey))
    }

    func valid(in journal: Journal) -> Bool {
        StatementCSV.identifier(sourceAccount) && journal.ledger.accounts[expense] == .expense &&
            channels.count <= 1024 && channels.allSatisfy { method, account in
                !method.isEmpty && method.utf8.count <= 1024 && method.rangeOfCharacter(from: .controlCharacters) == nil &&
                (journal.ledger.accounts[account] == .asset || journal.ledger.accounts[account] == .liability)
            }
    }
}

extension Journal {
    struct SavedMapping: Equatable, Sendable, Identifiable {
        let id, version: String
        let digest: Data
        let value: WalletMapping
    }

    var savedMappings: [SavedMapping] {
        let removed = Set(history.values.compactMap { $0.command.withdrawal?.batch })
        return importBatches.compactMap { op in
            guard !removed.contains(op.id), let receipt = op.command.walletImport,
                  let map = receipt.savedMapping else { return nil }
            return SavedMapping(id: op.id, version: receipt.version, digest: receipt.mapping, value: map)
        }
    }

    func suggestedMappings(_ selection: WalletSelection) -> [SavedMapping] {
        var seen = Set<Data>()
        return savedMappings.filter { item in
            let map = item.value
            guard item.version == selection.wallet.version, map.valid(in: self),
                  !archived.contains(map.expense), archived.isDisjoint(with: map.channels.values),
                  !map.channels.isEmpty, Set(map.channels.keys).isSubset(of: selection.channels)
            else { return false }
            return seen.insert(item.digest).inserted
        }
    }
}

final class PaymentStatus: Codable,Sendable,Equatable {
    static let allowed:Set<String> = ["处理中","待入账","交易失败","支付失败","交易关闭","已关闭"]
    let key,state,day:String
    let amount:Int64
    let line,revision:Int
    let proof:Data
    init(key:String,state:String,day:String,amount:Int64,line:Int,revision:Int,proof:Data) {
        self.key=key
        self.state=state
        self.day=day
        self.amount=amount
        self.line=line
        self.revision=revision
        self.proof=proof
    }
    static func proof(_ key:String,source:SymmetricKey)->Data {
        Data(HMAC<SHA256>.authenticationCode(for:Data(("payment-state-v1:"+key).utf8),using:source))
    }
    var valid:Bool {
        Self.allowed.contains(state) && key.utf8.count==64 && key.allSatisfy { $0.isHexDigit } &&
            validDate(day) && amount>0 && line>=2 && proof.count==32
    }
    static func ==(lhs:PaymentStatus,rhs:PaymentStatus)->Bool {
        lhs.key==rhs.key && lhs.state==rhs.state && lhs.day==rhs.day && lhs.amount==rhs.amount &&
            lhs.line==rhs.line && lhs.revision==rhs.revision && lhs.proof==rhs.proof
    }
}

extension Journal {
    var recordedPayments:[String:PaymentStatus] {
        var result=[String:PaymentStatus]()
        for op in history.values {
            guard let state=op.command.paymentStatus else { continue }
            if (result[state.key]?.revision ?? -1)<state.revision { result[state.key]=state }
        }
        return result
    }
}

struct WalletReview: Sendable {
    let rows: StatementCSV.WalletPreview
    let approval: FinanceService.Preview?
    let previous: String?
}

extension StatementCSV {
    // Read only the file explicitly supplied by the system picker. No
    // bookmarks, path history, or access to sibling files.
    static func readPickedWallet(_ url: URL) throws -> Data {
        guard url.isFileURL, ["xlsx","csv"].contains(url.pathExtension.lowercased()),
              url.startAccessingSecurityScopedResource() else { throw FinanceError.denied }
        defer { url.stopAccessingSecurityScopedResource() }
        let limit = 16 * 1024 * 1024
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, size > 0, size <= limit else { throw FinanceError.invalid }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let bytes = try handle.read(upToCount: limit + 1), bytes.count == size,
              bytes.starts(with: [80, 75, 3, 4]) == (url.pathExtension.lowercased() == "xlsx") else {
            throw FinanceError.invalid
        }
        return bytes
    }

    static func inspectWallet(_ bytes: Data) throws -> WalletSelection {
        let table = try walletRows(bytes)
        var selected: (Int, Wallet)?
        for (i, row) in table.prefix(32).enumerated() {
            let fields = row.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard let wallet = Wallet.allCases.first(where: { $0.header == fields }) else { continue }
            guard selected == nil else { throw FinanceError.unsupported }
            selected = (i, wallet)
        }
        guard let (header, wallet) = selected else { throw FinanceError.unsupported }
        if wallet == .bank {
             guard header == 0, table.first == wallet.header, !bytes.starts(with: [80, 75, 3, 4]) else {
                 throw FinanceError.unsupported
             }
             return WalletSelection(id: financeID(), wallet: wallet, channels: ["银行"])
         }
         var channels = Set<String>()
        let column = wallet == .wechat ? 6 : 7
        let count = wallet.header.count
        for row in table.dropFirst(header + 1) where row.count == count && !row.contains(where: isFormula) {
            let channel = row[column].trimmingCharacters(in: .whitespacesAndNewlines)
            if !channel.isEmpty {
                channels.insert(channel)
                guard channels.count <= 128, channel.utf8.count <= 256 else { throw FinanceError.invalid }
            }
        }
        return WalletSelection(id: financeID(), wallet: wallet, channels: channels.sorted())
    }
}

// Evidence is local to the encrypted journal. Reconstruct the most recent
// decision from the append-only history, including revoked links.
final class BankPair:Codable,Sendable,Equatable {
    struct Side:Codable,Sendable,Equatable {
        let original,account,source,key,day:String
        let outgoing:Bool
        let amount:Int64
        let digest,proof:Data
        static func binding(_ key:String,_ digest:Data,_ day:String,_ amount:Int64,_ source:String,_ account:String,_ original:String,outgoing:Bool,secret:SymmetricKey) throws -> Data {
            let data=try JSONEncoder().encode(["transfer-v1",outgoing ? "out":"in",key,digest.base64EncodedString(),day,String(amount),source,account,original])
            return Data(HMAC<SHA256>.authenticationCode(for:data,using:secret))
        }
        func verify(_ secret:SymmetricKey) throws {
            guard try proof==Side.binding(key,digest,day,amount,source,account,original,outgoing:outgoing,secret:secret),digest.count==32,
                  UUID(uuidString:original)?.uuidString.lowercased()==original else { throw FinanceError.corrupt }
        }
    }
    let debit,credit:Side
    init(_ debit:Side,_ credit:Side) { self.debit=debit;self.credit=credit }
    static func == (a:BankPair,b:BankPair)->Bool { a.debit==b.debit && a.credit==b.credit }
}

extension StatementCSV {
    static func transferSide(_ data:Data,original:String,account:String,source:String,debit:Bool,secret:SymmetricKey) throws -> BankPair.Side {
        guard data.count<=4096,identifier(source) else { throw FinanceError.invalid }
        let table=try rows(data)
        guard table.count==2,table.first==Wallet.bank.header,let row=table.last,row.count==9,
              let day=paymentDay(row[0]),identifier(row[1]),!row[1].hasPrefix("-"),
              row[2]==(debit ? "支出":"收入"),row[4]=="CNY",["转账","内部转账"].contains(row[5]),
              row[6]=="bank",row[7]=="",row[8]=="成功" else { throw FinanceError.invalid }
        let material=Data("bank:v1:\(source):\(account):payment:\(row[1])".utf8)
        let key=HMAC<SHA256>.authenticationCode(for:material,using:secret).map { String(format:"%02x",$0) }.joined()
        let amount=try Currency.CNY.parse(row[3]),digest=Data(SHA256.hash(data:data))
        return BankPair.Side(original:original,account:account,source:source,key:key,day:day,outgoing:debit,
                             amount:amount,digest:digest,
                             proof:try BankPair.Side.binding(key,digest,day,amount,source,account,original,outgoing:debit,secret:secret))
    }
}

extension Journal {
    var activeBankPairs:[String:BankPair] {
        var result=[String:BankPair]()
        for tx in ledger.transactions {
            if let pair=history[tx.id]?.command.bankPair { result[tx.id]=pair }
        }
        return result
    }

    var transferFiles:[BankPair.Side] {
        history.values.compactMap { $0.command.bankPair }.flatMap { [$0.debit,$0.credit] }
    }

    func transferCommand(_ pair:BankPair,request:String,undo:String?=nil) throws -> Mutation {
        guard ledger.currency == .CNY else { throw FinanceError.invalid }
        let left=pair.debit,right=pair.credit
        let change:Revision
        if let undo {
            guard let head=heads[undo],activeBankPairs[undo]==pair else { throw FinanceError.stale }
            change=Revision(txID:undo,parent:head,replacement:nil)
        } else {
            guard left.outgoing,!right.outgoing,left.original != right.original,left.digest != right.digest,left.key != right.key,
                  left.day==right.day,left.amount==right.amount,left.amount>0,
                  left.account != right.account,ledger.accounts[left.account] == .asset,ledger.accounts[right.account] == .asset,
                  heads[request]==nil,bankRecords[left.key]==nil,bankRecords[right.key]==nil else { throw FinanceError.invalid }
            let keys:Set<String>=[left.key,right.key]
            let digests:Set<Data>=[left.digest,right.digest]
            guard !ledger.transactions.contains(where:{ keys.contains($0.strong_key ?? "") }),
                  !activeBankPairs.values.contains(where:{
                      keys.contains($0.credit.key) || digests.contains($0.debit.digest) || digests.contains($0.credit.digest)
                  }) else { throw FinanceError.duplicate }
            let row=try Posting(id:request,business_date:left.day,
                entries:[Entry(right.account,left.amount),Entry(left.account,-left.amount)],strong_key:left.key)
            change=Revision(txID:request,parent:nil,replacement:row)
        }
        return Mutation(requestID:request,bookID:bookID,currency:.CNY,changes:[change],bankPair:pair)
    }

    func checkBankPair(_ command:Mutation,sync:Bool) throws {
        if let pair=command.bankPair {
            guard !sync,command.changes.count==1,let change=command.changes.first,
                  try transferCommand(pair,request:command.requestID,undo:change.replacement==nil ? change.txID:nil)==command
            else { throw FinanceError.invalid }
            return
        }
        for change in command.changes where history[change.txID]?.command.bankPair != nil { throw FinanceError.denied }
        let keys=Set(command.changes.compactMap { $0.replacement?.strong_key }+(command.bankEvidence ?? []).map { $0.bank })
        if !keys.isEmpty && activeBankPairs.values.contains(where:{ keys.contains($0.credit.key) || keys.contains($0.debit.key) }) {
            throw FinanceError.duplicate
        }
    }
}

struct BankEvidence: Codable, Sendable, Equatable {
    let bank, wallet, account, day: String
    let amount: Int64
    let line: Int
    var revision: Int
    var target: String?

    func sameSource(_ other: Self) -> Bool {
        bank == other.bank && wallet == other.wallet && account == other.account &&
        day == other.day && amount == other.amount
    }

    func matches(_ posting: Posting?, in journal: Journal) -> Bool {
        guard let posting, posting.strong_key == wallet, posting.business_date == day,
              posting.original_tx_id == nil, posting.entries.count == 2, amount > 0 else { return false }
        return posting.entries.contains { $0.account == account && $0.amount == -amount } &&
            posting.entries.contains { journal.ledger.accounts[$0.account] == .expense && $0.amount == amount }
    }
}

extension Journal {
    var bankRecords: [String: BankEvidence] {
        var records = [String: BankEvidence]()
        for op in history.values {
            for row in op.command.bankEvidence ?? [] where (records[row.bank]?.revision ?? -1) < row.revision {
                records[row.bank] = row
            }
        }
        return records
    }

    func bankDecision(_ bank: String) throws -> Mutation {
        guard var row = bankRecords[bank] else { throw FinanceError.stale }
        if row.target != nil { row.target = nil }
        else {
            guard let match = ledger.transactions.first(where: { row.matches($0, in: self) }) else {
                throw FinanceError.stale
            }
            row.target = match.id
        }
        row.revision = history.count
        return Mutation(requestID: financeID(), bookID: bookID, currency: .CNY, changes: [], bankEvidence: [row])
    }

    func validateBankEvidence(_ rows: [BankEvidence], for command: Mutation) throws {
        let records = bankRecords
        var used = Set(records.values.compactMap(\.target))
        var seen = Set<String>()
        var postings = [String: Posting]()
        for tx in ledger.transactions { if let key = tx.strong_key { postings[key] = tx } }
        let direct = Set(command.changes.compactMap { $0.replacement?.strong_key })
        if let receipt = command.walletImport {
            guard receipt.version == "bank-v1", receipt.revision == history.count,
                  receipt.added.count == command.changes.count,
                  command.changes.allSatisfy({ $0.parent == nil && $0.replacement != nil })
            else { throw FinanceError.stale }
        }
        for row in rows {
            guard seen.insert(row.bank).inserted, row.revision == history.count, row.line >= 2,
                  row.amount > 0, validDate(row.day), row.wallet != row.bank,
                  [row.bank, row.wallet].allSatisfy({ $0.utf8.count == 64 && $0.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } }),
                  ledger.accounts[row.account] == .asset || ledger.accounts[row.account] == .liability,
                  postings[row.bank] == nil, !direct.contains(row.bank) else { throw FinanceError.stale }
            if let prior = records[row.bank] {
                guard command.walletImport == nil,
                      (rows.count == 1 && command.changes.isEmpty) || (command.withdrawal != nil && row.target == nil),
                      prior.sameSource(row), prior.line == row.line, (prior.target == nil) != (row.target == nil)
                else { throw FinanceError.stale }
            } else {
                guard command.walletImport != nil
                else { throw FinanceError.stale }
            }
            if let id = row.target {
                guard used.insert(id).inserted, postings[row.wallet]?.id == id,
                      row.matches(postings[row.wallet], in: self) else { throw FinanceError.stale }
            }
        }
    }
}
