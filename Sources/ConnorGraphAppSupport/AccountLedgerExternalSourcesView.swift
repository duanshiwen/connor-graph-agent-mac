import Foundation
import SwiftUI

@MainActor enum AccountLedgerSourceUI {
    typealias Record = [String: ConnorJSONValue]
    static let fields = [("platform","平台标识"),("sourceAccount","来源平台的账户标识"),("externalTransactionId","外部交易号"),("eventType","来源事件类型")]
    static var height: CGFloat { AccountLedgerWithdrawalUI.height }
    static func text(_ v: Record,_ k: String) -> String { AccountLedgerContract.text(v,k) }
    static func object(_ v: Record,_ k: String) -> Record? { AccountLedgerWithdrawalUI.object(v,k) }
    static func rows(_ v: Record,_ k: String) -> [Record] { AccountLedgerReviewUI.rows(v,k) }
    static func identity(_ v: Record) -> Record { var r: Record = [:]; for (field,_) in fields { r[field] = .string(text(v,field)) }; return r }
    static func sameIdentity(_ left: Record?, _ right: Record, book: String) -> Bool { guard let left, let a = try? AccountLedgerExternalIdentity.key(book: book,identity: left), let b = try? AccountLedgerExternalIdentity.key(book: book,identity: right) else { return false }; return a == b }
    static func status(_ s: String) -> String { switch s { case "unbound": return "这份来源尚未关联流水。"; case "bound": return "已关联，当前流水与核对时版本一致。"; case "changed": return "流水后来已更正，原来的来源关联仍保留，请核对当前内容。"; case "voided": return "流水已撤销，来源仍保留。"; case "compensated": return "流水已被整批撤回冲销，来源仍保留。"; case "reserved": return "来源身份仍被历史记录占用，请先核对原关联。"; case "collision": return "来源身份不一致，请核对原始资料。"; default: return "来源或目标有版本争议、依赖未齐备，请先处理待核对事项。" } }
    static func entries(_ tx: Record, accounts: [Record], currency: String) -> [String] { rows(tx,"entries").map { entry in let account = accounts.first { text($0,"id") == text(entry,"accountId") }; return text(account ?? [:],"name") + "  " + ledgerMoney(text(entry,"amountMinor"),currency) + " " + currency } }
}

@MainActor struct AccountLedgerExternalSourcesView: View {
    typealias Record = [String: ConnorJSONValue]
    @Bindable var model: AccountLedgerFeatureModel
    let transactionID: String
    let isCurrent: () -> Bool
    let onBack: () -> Void
    let onOpenTransaction: (String) -> Void
    private let owner: String
    private let book: String
    @State private var snapshot: Record = [:]
    @State private var selected: Record?
    @State private var formTarget: Record?
    @State private var offset = 0
    @State private var generation = 0
    @State private var busy = false
    @State private var failure: String?
    init(model: AccountLedgerFeatureModel,transactionID: String,isCurrent: @escaping () -> Bool,onBack: @escaping () -> Void,onOpenTransaction: @escaping (String) -> Void) { self.model = model; self.transactionID = transactionID; self.isCurrent = isCurrent; self.onBack = onBack; self.onOpenTransaction = onOpenTransaction; owner = model.runtime.contextStamp; book = model.selectedBookID ?? "" }
    private var current: Bool { model.runtime.contextStamp == owner && model.selectedBookID == book && model.selectedTransactionID == transactionID && model.section == "流水" && model.form.isEmpty && model.detailActive && isCurrent() }
    private func text(_ r: Record,_ k: String) -> String { AccountLedgerSourceUI.text(r,k) }
    var body: some View {
        VStack(alignment: .leading,spacing: 12) {
            if let target = formTarget {
                AccountLedgerExternalBindingView(model: model,target: target,accounts: AccountLedgerSourceUI.rows(snapshot,"accounts"),currency: text(AccountLedgerSourceUI.object(snapshot,"book") ?? [:],"currency"),isCurrent: { current && formTarget != nil },onBack: { guard current else { return }; formTarget = nil },onExisting: { identity in guard current else { return }; formTarget = nil; selected = identity },onSaved: { source in guard current else { return }; formTarget = nil; selected = AccountLedgerSourceUI.identity(source); model.reload(); Task { await load() } }).id(owner + "|" + book + "|" + transactionID + "|" + text(target,"revisionId"))
            } else if let identity = selected {
                Button("← 返回来源列表") { if current { selected = nil } }.frame(minHeight: AccountLedgerSourceUI.height)
                AccountLedgerExternalSourceDetailView(model: model,identity: identity,transactionID: transactionID,isCurrent: { current && AccountLedgerSourceUI.sameIdentity(selected,identity,book: book) },onOpenTransaction: onOpenTransaction).id(owner + "|" + book + "|" + ((try? AccountLedgerExternalIdentity.key(book: book,identity: identity)) ?? "invalid"))
            } else { list }
            if let failure { Text(failure).foregroundStyle(.red) }
        }.font(.system(size: 14)).task { await load() }.onChange(of: model.dataRevision) { _,_ in if formTarget == nil { Task { await load() } } }.onDisappear { generation &+= 1 }
    }
    @ViewBuilder private var list: some View {
        Button("← 返回流水") { if current { onBack() } }.frame(minHeight: AccountLedgerSourceUI.height); Text("账单来源").font(.title2)
        if let target = AccountLedgerSourceUI.object(snapshot,"target") {
            Text(text(target,"businessDate") + " · " + text(target,"note"))
            if target["voided"] != .bool(true), ["expense","income","transfer","refund","repayment","claim","investment"].contains(text(target,"kind")) { Button("关联已核对的账单来源") { if current { formTarget = target } }.frame(minHeight: AccountLedgerSourceUI.height) }
        } else { Text("当前流水尚不可用，来源记录继续保留。") }
        Text("保留每份来源，不另记一笔金额。撤销或整批冲销之后，来源仍会保留。")
        let sources = AccountLedgerSourceUI.rows(snapshot,"sources"); Text("共 " + String(sources.count) + " 份来源")
        ForEach(Array(sources.dropFirst(offset).prefix(20).enumerated()),id: \.offset) { _, source in Button { if current { selected = AccountLedgerSourceUI.identity(source) } } label: { Text(text(source,"platform") + " · " + text(source,"sourceAccount") + " · " + text(source,"externalTransactionId")).frame(maxWidth: .infinity,alignment: .leading) }.frame(minHeight: AccountLedgerSourceUI.height) }
        if offset > 0 { Button("上一页") { if current { offset = max(0,offset - 20) } }.frame(minHeight: AccountLedgerSourceUI.height) }
        if offset + 20 < sources.count { Button("下一页") { if current { offset += 20 } }.frame(minHeight: AccountLedgerSourceUI.height) }
        Button("重新读取来源") { Task { await load() } }.frame(minHeight: AccountLedgerSourceUI.height).disabled(busy)
    }
    private func load() async {
        guard current, !busy else { return }; generation &+= 1; let expected = generation; busy = true; failure = nil; defer { if generation == expected { busy = false } }; let service = model.runtime.service; let owner = owner; let book = book; let id = transactionID
        do {
            let packet: Record = try await Task.detached { try service.store.inContext(expected: owner) { try service.store.transaction {
                let currentBook = try service.store.get(collection: "finance_books",id: book); let target = try service.store.get(collection: "finance_transactions",id: id); let accounts = try service.store.list(collection: "finance_accounts",bookID: book); let sources = try service.store.list(collection: "finance_sources",bookID: book).filter { AccountLedgerContract.text($0,"kind") == "external_identity" && AccountLedgerContract.text($0,"transactionId") == id }
                let validTarget = target.flatMap { AccountLedgerContract.text($0,"bookId") == book ? $0 : nil }
                return ["book": currentBook.map(ConnorJSONValue.object) ?? .null,"target": validTarget.map(ConnorJSONValue.object) ?? .null,"accounts": .array(accounts.map(ConnorJSONValue.object)),"sources": .array(sources.map(ConnorJSONValue.object))]
            } } }.value
            guard !Task.isCancelled, current, generation == expected else { return }; snapshot = packet; let count = AccountLedgerSourceUI.rows(packet,"sources").count; if offset >= count { offset = max(0,((count - 1) / 20) * 20) }
        } catch { if current, generation == expected { failure = error.localizedDescription } }
    }
}

@MainActor private struct AccountLedgerExternalSourceDetailView: View {
    typealias Record = [String: ConnorJSONValue]
    @Bindable var model: AccountLedgerFeatureModel
    let identity: Record
    let transactionID: String
    let isCurrent: () -> Bool
    let onOpenTransaction: (String) -> Void
    @State private var packet: Record = [:]
    @State private var generation = 0
    @State private var failure: String?
    private var current: Bool { isCurrent() && model.section == "流水" && model.selectedTransactionID == transactionID && model.detailActive && model.form.isEmpty }
    var body: some View {
        VStack(alignment: .leading,spacing: 12) {
            Text("账单来源").font(.title2); Text(AccountLedgerSourceUI.status(AccountLedgerSourceUI.text(packet,"status")))
            ForEach(AccountLedgerSourceUI.fields.indices,id: \.self) { index in let field = AccountLedgerSourceUI.fields[index]; Text(field.1 + "：" + AccountLedgerSourceUI.text(identity,field.0)).textSelection(.enabled) }
            if let source = AccountLedgerSourceUI.object(packet,"binding") { Text("核对说明：" + AccountLedgerSourceUI.text(source,"reason")).textSelection(.enabled) }
            if let tx = AccountLedgerSourceUI.object(packet,"transaction") { Text("当前流水：" + AccountLedgerSourceUI.text(tx,"businessDate") + " · " + AccountLedgerSourceUI.text(tx,"note")); Button("查看当前关联流水") { if current { onOpenTransaction(AccountLedgerSourceUI.text(tx,"id")) } }.frame(minHeight: AccountLedgerSourceUI.height) }
            if let failure { Text(failure).foregroundStyle(.red) }
        }.task { await load() }.onChange(of: model.dataRevision) { _,_ in Task { await load() } }.onDisappear { generation &+= 1 }
    }
    private func load() async {
        guard current else { return }; generation &+= 1; let expected = generation; let service = model.runtime.service; let owner = model.runtime.contextStamp; let book = model.selectedBookID ?? ""; let identity = identity
        do { let value = try await Task.detached { try service.store.inContext(expected: owner) { try service.lookupExternalIdentity(bookID: book,identity: identity) } }.value; guard !Task.isCancelled, current, model.runtime.contextStamp == owner, model.selectedBookID == book, generation == expected else { return }; packet = value; failure = nil } catch { if current, generation == expected { failure = error.localizedDescription } }
    }
}

private struct AccountLedgerSourceConfirmation { let identity: [String: ConnorJSONValue]; let reason: String; let request: String; let generation: Int }
@MainActor private struct AccountLedgerExternalBindingView: View {
    typealias Record = [String: ConnorJSONValue]
    @Bindable var model: AccountLedgerFeatureModel
    let target: Record
    let accounts: [Record]
    let currency: String
    let isCurrent: () -> Bool
    let onBack: () -> Void
    let onExisting: (Record) -> Void
    let onSaved: (Record) -> Void
    @State private var values: [String: String] = [:]
    @State private var reason = ""
    @State private var request = UUID().uuidString
    @State private var generation = 0
    @State private var busy = false
    @State private var posting = false
    @State private var pending: AccountLedgerSourceConfirmation?
    @State private var failure: String?
    private var current: Bool { isCurrent() && model.runtime.contextStamp == model.dataScope && model.selectedBookID == AccountLedgerContract.text(target,"bookId") && model.selectedTransactionID == AccountLedgerContract.text(target,"id") && model.form.isEmpty && model.detailActive }
    private func changed() { generation &+= 1; request = UUID().uuidString; pending = nil }
    private func field(_ key: String) -> Binding<String> { Binding(get: { values[key,default: ""] },set: { value in if Data(values[key,default: ""].utf8) != Data(value.utf8) { values[key] = value; changed() } }) }
    private var lines: [String] { AccountLedgerSourceUI.entries(target,accounts: accounts,currency: currency) }
    var body: some View {
        VStack(alignment: .leading,spacing: 12) {
            Button("← 返回来源列表") { if current { onBack() } }.frame(minHeight: AccountLedgerSourceUI.height).disabled(posting); Text("关联已核对的账单来源").font(.title2); Text("现有流水：" + AccountLedgerContract.text(target,"businessDate") + " · " + AccountLedgerContract.text(target,"note")); ForEach(Array(lines.enumerated()),id: \.offset) { _, line in Text(line) }
            Text("仅在确认属于同一笔业务后关联。沿用已核对的平台、来源账户及事件标识；外部单号按原文填写，保留前导零。")
            ForEach(AccountLedgerSourceUI.fields.indices,id: \.self) { index in let item = AccountLedgerSourceUI.fields[index]; VStack(alignment: .leading) { Text(item.1); TextField(item.1,text: field(item.0)).textFieldStyle(.roundedBorder).frame(minHeight: AccountLedgerSourceUI.height) }.disabled(busy || posting || pending != nil) }
            Text("核对说明"); TextEditor(text: Binding(get: { reason },set: { value in if Data(reason.utf8) != Data(value.utf8) { reason = value; changed() } })).frame(minHeight: 96).disabled(busy || posting || pending != nil)
            Button(busy ? "正在核对来源…" : posting ? "正在关联…" : "核对并关联来源") { Task { await prepare() } }.frame(minHeight: AccountLedgerSourceUI.height).disabled(busy || posting || pending != nil)
            if let failure { Text(failure).foregroundStyle(.red) }
        }.onDisappear { generation &+= 1; pending = nil }
        .confirmationDialog("确认属于同一笔业务？",isPresented: Binding(get: { pending != nil },set: { if !$0 { pending = nil } })) {
            if let choice = pending { Button("关联来源") { pending = nil; Task { await save(choice) } } }; Button("继续核对",role: .cancel) { pending = nil }
        } message: { Text(confirmationText) }
    }
    private var confirmationText: String { guard let pending else { return "" }; var rows = ["现有流水：" + AccountLedgerContract.text(target,"businessDate") + " · " + AccountLedgerContract.text(target,"note")]; rows += lines; rows += AccountLedgerSourceUI.fields.map { $0.1 + "：" + AccountLedgerSourceUI.text(pending.identity,$0.0) }; rows += ["核对说明：" + pending.reason,"保留这份来源，关联到现有流水，不另记一笔金额。" ]; return rows.joined(separator: "\n") }
    private func prepare() async {
        guard current, !busy, !posting else { return }; busy = true; failure = nil; let expected = generation; defer { if generation == expected { busy = false } }; let service = model.runtime.service; let owner = model.runtime.contextStamp; let book = model.selectedBookID ?? ""; var identity: Record = [:]; for (field,_) in AccountLedgerSourceUI.fields { identity[field] = .string(values[field,default: ""]) }; let note = reason; let stable = request; let capturedIdentity = identity
        do { guard !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !note.contains("\0"), note.utf8.count <= 4096 else { throw AccountLedgerError.invalid("请填写核对说明，最长4096 UTF-8字节。") }; let result = try await Task.detached { try service.store.inContext(expected: owner) { try service.lookupExternalIdentity(bookID: book,identity: capturedIdentity) } }.value; guard !Task.isCancelled, current, generation == expected, model.runtime.contextStamp == owner else { return }; if result["availableForBinding"] == .bool(true) { pending = AccountLedgerSourceConfirmation(identity: capturedIdentity,reason: note,request: stable,generation: expected) } else { onExisting(capturedIdentity) } } catch { if current, generation == expected { failure = error.localizedDescription } }
    }
    private func save(_ choice: AccountLedgerSourceConfirmation) async {
        guard current, !posting, generation == choice.generation else { return }; posting = true; failure = nil; let expected = generation; defer { if generation == expected { posting = false } }; let service = model.runtime.service; let owner = model.runtime.contextStamp; let book = model.selectedBookID ?? ""; let id = AccountLedgerContract.text(target,"id"); let revision = AccountLedgerContract.text(target,"revisionId"); let identity = choice.identity; let reason = choice.reason; let request = choice.request
        do { let result = try await Task.detached { try service.store.inContext(expected: owner) { try service.bindExternalIdentity(bookID: book,identity: identity,transactionID: id,expectedRevisionID: revision,reason: reason,requestID: request) } }.value; guard !Task.isCancelled, current, generation == expected, model.runtime.contextStamp == owner else { return }; onSaved(result) } catch { if current, generation == expected { failure = error.localizedDescription } }
    }
}
