import SwiftUI

struct LedgerContactRequest: Encodable, Sendable {
    let account: UInt
    let action: String
    let book: String
    let zone: String
    let version: Int64
    var budget = ""
    var period = ""
    var level = 0
    var end = ""
    var event = ""
    var minuteOfDay = 1260
    var daily = false
}

struct LedgerContactResponse: Decodable, Sendable {
    struct Settings: Decodable, Sendable {
        let version: Int64
        let book: String
        let evening: Bool
        let threshold: Bool
        let zone: String
        let paused: Bool
        let minuteOfDay: Int
        let daily: Bool
        let onlyBudget: String
        let quietUntil: String
        let quietDay: String
        let tomorrow: String
    }
    struct Message: Decodable,Sendable,Identifiable {
        let event: String
        let kind: String
        let budget: String
        let period: String
        let level: Int
        var id: String { event }
    }
    let messages: [Message]
    let state: Settings
    let granted: Bool
}

@MainActor struct LedgerContactPanel: View {
    let model: AccountLedgerFeatureModel
    let book: String
    let owner: String
    @Binding var command: String
    @State private var settings: LedgerContactResponse.Settings?
    @State private var message = ""
    @State private var pending = ""
    private var zone: String { AccountLedgerContract.text(model.selectedBook ?? [:],"timeZone") }
    private var current: Bool { model.runtime.contextStamp == owner && model.selectedBookID == book && !Task.isCancelled }

    var body: some View {
        VStack(alignment: .leading,spacing: 8) {
            Text("提醒安排 · 仅在财务看板打开且已同步时检查").font(.headline)
            if !message.isEmpty { Text(message) }
            if let settings,command.isEmpty {
                if settings.evening || settings.threshold {
                    if settings.book != book { Text("其他账本已有约定") }
                    else {
                        if settings.evening { Text("周一至周五 21:00") }
                        if settings.threshold { Text("预算 80% / 100%") }
                        Button("今天齐了") { command = "done" }.frame(minHeight: 40)
                    }
                    Button("停止全部财务对话提醒") { command = "stop"; pending = "" }.frame(minHeight: 40)
                }
                if settings.book.isEmpty || settings.book == book {
                    if !settings.evening { Button("晚上问我有没有漏记") { pending = "enable_evening" }.frame(minHeight: 40) }
                    if !settings.threshold { Button("预算到八成提醒我") { pending = "enable_threshold" }.frame(minHeight: 40) }
                }
                if !pending.isEmpty {
                    Text(zone + " · " + (pending == "enable_evening" ? "周一至周五 21 点至 22 点问一次，不计调休。" : "全部当期预算，达到 80% 和 100% 各提醒一次。") + "仅应用内，向同步服务发送约定与事件标识。")
                    HStack {
                        Button("确认约定") { command = pending; pending = "" }
                        Button("取消约定") { pending = "" }
                    }.frame(minHeight: 40)
                }
            }
        }.task(id: command) { await run() }
    }

    private func call(_ action: String,budget: String = "",period: String = "",level: Int = 0) async throws -> Bool {
        guard current,let identity = model.contactIdentity,let account = identity.currentUser?.id else { throw CancellationError() }
        let request = LedgerContactRequest(account: account,action: action,book: book,zone: zone,version: settings?.version ?? 0,budget: budget,period: period,level: level)
        let response = try await identity.ledgerContact(request)
        guard current else { throw CancellationError() }
        settings = response.state
        return response.granted
    }

    private func run() async {
        while current {
            do {
                if !command.isEmpty {
                    _ = try await call(command)
                    message = command == "stop" ? "已停止全部财务对话提醒。" : (command == "done" ? "好，今天不再问了。" : "已保存联系约定。")
                    command = ""
                    return
                }
                _ = try await call("status")
                if settings?.book == book,let identity = model.contactIdentity,case .upToDate = identity.deviceSyncStatus {
                    if settings?.evening == true,try await call("evening") { message = "按约定来问一句，今天还有漏记的吗？" }
                    if settings?.threshold == true { try await checkThresholds() }
                }
            } catch {
                guard current else { return }
                settings = nil
                message = command.isEmpty ? "联系设置暂不可用，请检查登录和同步。" : "未能确认联系设置，请联网核对后重试。"
                if !command.isEmpty { command = ""; return }
            }
            try? await Task.sleep(for: .seconds(60))
        }
    }

    private func checkThresholds() async throws {
        let service = model.runtime.service
        let stamp = owner, id = book, timeZone = zone
        let candidates = try await Task.detached {
            try service.store.inContext(expected: stamp) { () -> [(String,String,String,Int)] in
                let text = AccountLedgerContract.text
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.timeZone = TimeZone(identifier: timeZone)
                formatter.dateFormat = "yyyy-MM-dd"
                let date = formatter.string(from: Date())
                let list = try service.budgets(bookID: id,limit: 200)
                guard case .array(let rows)? = list["rows"] else { return [] }
                var matches: [(String,String,String,Int)] = []
                for case .object(let plan) in rows where text(plan,"fromDate") <= date && date < text(plan,"toExclusive") {
                    let key = text(plan,"id")
                    let view = try service.budgetPreview(bookID: id,id: key,limit: 1)
                    guard view["recordedAmountsComplete"] == .bool(true),let points = Decimal(string: text(view,"usageBasisPoints")),points >= 8000 else { continue }
                    matches.append((key,text(plan,"fromDate"),text(plan,"name"),points >= 10000 ? 100 : 80))
                }
                return matches
            }
        }.value
        for (key,date,name,level) in candidates {
            if try await call("threshold",budget: key,period: date,level: level) {
                message = name+"已达到 \(level)% 的约定提醒线。要核对预算明细吗？"
                break
            }
        }
    }
}
