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

extension AccountLedgerFeatureModel {
    public func contactInbox() async throws -> (book: String,count: Int)? {
        let owner = runtime.contextStamp
        guard let identity = contactIdentity,let account = identity.currentUser?.id,case .upToDate = identity.deviceSyncStatus else { return nil }
        let result = try await identity.ledgerContact(LedgerContactRequest(account: account,action: "status",book: "",zone: "",version: 0))
        guard runtime.contextStamp == owner,!result.messages.isEmpty,books.contains(where: {
            AccountLedgerContract.text($0,"id") == result.state.book && $0["archived"] != .bool(true)
        }) else { return nil }
        return (result.state.book,result.messages.count)
    }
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

    @State private var minute = 1260
    @State private var daily = false
    @State private var selected = ""
    @State private var target = ""
    @State private var messages: [LedgerContactResponse.Message] = []
    @State private var facts: [LedgerInbox.Budget] = []

    static func intent(_ raw: String) -> String? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "。"))) {
        case "今天齐了","今天都记完了","今天别说了","没了": return "done"
        case "别再主动找我聊财务","以后别问我财务","停止财务提醒": return "stop"
        case "出差了","暂停财务提醒": return "pause"
        case "回来了","恢复财务提醒": return "resume"
        case "明早问","明早再问": return "tomorrow"
        case "本月别提": return "month"
        case "这次不用": return "dismiss"
        case "预算到八成提醒我": return "preview_threshold"
        case "别再提醒我预算了": return "disable_threshold"
        default: return raw.contains("漏记") && (raw.contains("问") || raw.contains("提醒")) ? "schedule:"+raw : nil
        }
    }

    private func schedule(_ input: String) {
        let pattern = #"(晚上|下午)?([0-9]{1,2}|[一二三四五六七八九十])(?:点|:|：)(半|[0-9]{1,2})?"#
        let raw = input as NSString
        guard let match = try? NSRegularExpression(pattern: pattern).firstMatch(in: input,range: NSRange(location: 0,length: raw.length)) else {
            message = "请指定 08:00 至 21:59 的联系时间。"; return
        }
        let digits = raw.substring(with: match.range(at: 2))
        let part = match.range(at: 3).location == NSNotFound ? "" : raw.substring(with: match.range(at: 3))
        var hour = Int(digits) ?? Array("零一二三四五六七八九十").firstIndex(of: digits.first ?? "零") ?? 0
        if match.range(at: 1).location != NSNotFound && (1...11).contains(hour) { hour += 12 }
        let m = part == "半" ? 30 : Int(part) ?? 0
        guard (8...21).contains(hour),(0...59).contains(m) else { message = "请指定 08:00 至 21:59 的联系时间。"; return }
        minute = hour*60+m
        daily = input.contains("每天")
        pending = "enable_evening"
    }

    private func time(_ minutes: Int,_ everyDay: Bool) -> String {
        (everyDay ? "每天 " : "周一至周五（不计调休） ")+String(format: "%02d:%02d",minutes/60,minutes%60)
    }

    var body: some View {
        VStack(alignment: .leading,spacing: 8) {
            Text("财务会话 · 联系约定").font(.headline)
            if !message.isEmpty { Text(message) }
            ForEach(messages) { row in
                if row.kind == "evening" { Text("按约定来问一句，还有漏记的吗？可以说「今天齐了」或「明早问」。") }
                else if let fact = facts.first(where: { $0.id == row.budget }) {
                    Text(fact.name+"已到 \(row.level)% 提醒线，"+remaining(fact)+"。要核对明细吗？")
                    Button("查看预算依据") { model.showBudget(row.budget) }.frame(minHeight: 40)
                }
                Button("这次不用") { selected = row.event; command = "dismiss" }.frame(minHeight: 40)
            }
            if let settings,command.isEmpty { controls(settings) }
        }.task(id: command) { await run() }
    }

    private func remaining(_ fact: LedgerInbox.Budget) -> String {
        let value = fact.remaining
        return (value.hasPrefix("-") ? "超出 "+ledgerMoney(String(value.dropFirst()),fact.currency) : "剩余 "+ledgerMoney(value,fact.currency))+" "+fact.currency
    }

    @ViewBuilder private func controls(_ s: LedgerContactResponse.Settings) -> some View {
        if s.evening || s.threshold {
            if s.book != book { Text("其他账本已有约定") }
            else {
                if s.evening { Text(time(s.minuteOfDay,s.daily)+" · "+zone) }
                if s.threshold { Text("预算 80% / 100%") }
                if s.paused { Button("恢复财务提醒") { command = "resume" }.frame(minHeight: 40) }
                else {
                    HStack {
                        Button("今天齐了") { command = "done" }
                        Button("出差暂停") { command = "pause" }
                    }.frame(minHeight: 40)
                }
                if s.threshold { Button("只关闭预算提醒") { command = "disable_threshold" }.frame(minHeight: 40) }
                if s.evening { Button("只关闭补记提醒") { command = "disable_evening" }.frame(minHeight: 40) }
            }
            Button("停止全部财务对话提醒") { command = "stop"; pending = "" }.frame(minHeight: 40)
        }
        if s.book.isEmpty || s.book == book {
            Button("安排工作日晚上九点补记") { minute = 1260; daily = false; pending = "enable_evening" }.frame(minHeight: 40)
            if !s.threshold { Button("预算到八成提醒我") { target = ""; pending = "enable_threshold" }.frame(minHeight: 40) }
            if !pending.isEmpty {
                Text(zone+" · "+(pending == "enable_evening" ? time(minute,daily)+" 问一次。" : !target.isEmpty ? "仅第一项新预算，80% 和 100% 提醒，替换当前预算提醒范围。" : "全部当期预算，80% 和 100% 各提醒一次。")+"仅应用内，向同步服务保存约定和事件标识。")
                HStack {
                    Button("确认约定") { command = pending; pending = "" }
                    Button("取消约定") { pending = "" }
                }.frame(minHeight: 40)
            }
        }
    }

    private func call(_ action: String) async throws -> LedgerContactResponse {
        guard current,let identity = model.contactIdentity,let account = identity.currentUser?.id else { throw CancellationError() }
        let request = LedgerContactRequest(account: account,action: action,book: book,zone: zone,version: settings?.version ?? 0,budget: action == "enable_threshold" ? target : "",event: selected,minuteOfDay: minute,daily: daily)
        let response = try await identity.ledgerContact(request)
        guard current else { throw CancellationError() }
        settings = response.state
        return response
    }

    private func run() async {
        while current {
            do {
                if !command.isEmpty {
                    pending = ""
                    if command.hasPrefix("target:") {
                        target = String(command.dropFirst(7))
                        pending = "enable_threshold"
                        command = ""
                        return
                    }
                    if command != "enable_threshold" { target = "" }
                    if command.hasPrefix("schedule:") { schedule(command); command = ""; return }
                    if command == "preview_threshold" { pending = "enable_threshold"; command = ""; return }
                    if command == "dismiss",selected.isEmpty {
                        guard messages.count == 1,let item = messages.first else { message = "请选择要结束的那条消息。"; command = ""; return }
                        selected = item.event
                    }
                    if settings == nil,command != "stop" { _ = try await call("status") }
                    _ = try await call(command)
                    messages = []
                    selected = ""
                    switch command {
                    case "stop": message = "已停止全部财务对话提醒，仍可手动记账。"
                    case "done": message = "好，今天不再问了。"
                    case "pause": message = "已暂停，回来时告诉我「回来了」。"
                    case "tomorrow": message = "明早 09:00 再问这一次。"
                    default: message = "已更新联系约定。"
                    }
                    command = ""
                    return
                }
                let previous = settings?.version
                let response = try await call("status")
                if let previous,previous != response.state.version { pending = "" }
                try await updateInbox(response)
            } catch {
                guard current else { return }
                settings = nil
                messages = []
                message = command.isEmpty ? "联系设置暂不可用，请检查登录和同步。" : "未能确认联系设置，请联网核对后重试。"
                if !command.isEmpty { command = ""; return }
            }
            try? await Task.sleep(for: .seconds(30))
        }
    }

    private func updateInbox(_ response: LedgerContactResponse) async throws {
        guard response.state.book == book,response.state.zone == zone,!response.state.paused,
              model.selectedBook?["archived"] != .bool(true),let identity = model.contactIdentity,
              case .upToDate = identity.deviceSyncStatus else { messages = []; return }
        let service = model.runtime.service
        let stamp = owner,id = book,tz = zone
        let available = try await Task.detached { try LedgerInbox.current(service,stamp,id,tz) }.value
        guard current else { return }
        facts = available
        messages = response.messages.filter { row in
            row.kind == "evening" || available.contains { $0.id == row.budget && $0.start == row.period && $0.level == row.level }
        }
    }
}
