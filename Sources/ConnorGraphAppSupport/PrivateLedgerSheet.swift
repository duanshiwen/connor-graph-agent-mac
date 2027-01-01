import SwiftUI

public struct PrivateLedgerPrompt: Identifiable {
    public let id = UUID()
    public let text: String
    public let session: String
    public let owner: String

    public init(text: String,session: String,owner: String) {
        self.text = text
        self.session = session
        self.owner = owner
    }
    public static func isExpenseEntry(_ input: String) -> Bool {
        input.range(of: #"^(?:帮我记(?!得|住|一下会议)(?:一笔)?|记一笔|(?:昨天|昨晚|今天)?(?:午饭|早餐|晚餐|晚饭|午餐|地铁|打车|咖啡|中午面|公交|面)\s*[0-9一二三四五六七八九十])"#, options: .regularExpression) != nil
    }
    public static func matches(_ input: String) -> Bool {
        if isExpenseEntry(input) { return true }
        return input.range(of: #"^(?:(?:工资|收入|奖金)\s*[0-9]|信用卡还(?:款|了)|[一-龥A-Za-z0-9]+?(?:转了?|还款|还了)\s*[0-9.]+元?到[一-龥A-Za-z0-9]+[。]?$|(?:这个月|本月|这月)?(?:餐饮|吃饭|咖啡|交通|外卖|总)?(?:预算|控制在|还能花多少|还剩多少)|这个月花了多少|本月支出|查账|试算.{1,8}预算|出差了$|回来了$|本月别提$|明早问$|暂停财务提醒|恢复财务提醒|停止财务提醒|别再主动找我聊财务|以后别问我财务|今天齐了|今天都记完了|(?:以后)?(?:工作日|每天)?晚上.{1,10}漏记|(?:更正|撤销|分摊收回|退款)(?:刚才|午饭|早餐|地铁|咖啡|晚餐))"#,options: .regularExpression) != nil
    }
}

@MainActor public struct PrivateLedgerSheet: View {
    @State private var model: AccountLedgerFeatureModel
    @State private var chosen: String?
    @Environment(\.dismiss) private var dismiss
    let prompt: PrivateLedgerPrompt

    public init(source: AccountLedgerFeatureModel,prompt: PrivateLedgerPrompt) {
        let model = AccountLedgerFeatureModel(runtime: source.runtime)
        model.contactIdentity = source.contactIdentity
        _model = State(initialValue: model)
        self.prompt = prompt
    }

    public var body: some View {
        VStack(alignment: .leading,spacing: 12) {
            HStack {
                Text("财务 · 私密对话").font(.title2)
                Spacer()
                Button("返回原会话") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if model.runtime.contextStamp != prompt.owner { Text("账号已变化，请回到会话重新发起。") }
            else if model.section != "总览" {
                Button("返回财务对话") { model.open("总览") }
                AccountLedgerDetailView(model: model)
            } else {
                ScrollView {
                    VStack(alignment: .leading,spacing: 12) {
                        Text(prompt.text)
                        if let error = model.errorMessage { Text(error).foregroundStyle(.red) }
                        if model.dataRevision == 0 { ProgressView() }
                        else if model.books.isEmpty {
                            Text("用人民币建立个人账本，时区为上海，保存到本机并沿用账号同步设置。账本自带现金账户，期初未知。建好后再确认这笔账。")
                            Button("创建个人账本") {
                                Task { _ = await model.createBook(name: "个人账本",currency: "CNY",zone: "Asia/Shanghai",request: prompt.id.uuidString) }
                            }.frame(minHeight: 40)
                        } else {
                            if model.books.count > 1 {
                                Picker("当前账本",selection: $chosen) {
                                    Text("请选择").tag(String?.none)
                                    ForEach(model.books.indices,id: \.self) { i in
                                        Text(AccountLedgerContract.text(model.books[i],"name")).tag(Optional(AccountLedgerContract.text(model.books[i],"id")))
                                    }
                                }.onChange(of: chosen) { _,next in model.selectBook(next) }
                            }
                            if let id = model.selectedBookID,model.books.count == 1 || id == chosen,
                               !model.accounts.isEmpty,model.dataScope == prompt.owner {
                                AccountLedgerDialoguePanel(model: model,book: id,owner: prompt.owner,initial: prompt.text).id(id)
                            }
                        }
                    }.frame(maxWidth: .infinity,alignment: .leading)
                }
            }
        }.padding(20).frame(minWidth: 440,minHeight: 500)
    }
}
