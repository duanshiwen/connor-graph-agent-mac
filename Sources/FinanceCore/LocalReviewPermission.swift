import Foundation

struct ClaimPermission: Sendable {
    let action,receivable,id:String
    let parent:String?
    let expenses:[String:ExpenseClaim.Allocation]
    let settlements:[String:ExpenseClaim.Allocation]
    let documents:[String:String]
}

enum LocalReviewPermission:Sendable {
    case display(String,BookPreferences.Grain,String?)
    case suggestion(alias:String,scope:String,target:String,parent:String?)
    case removeRule(String,String,String?)
    case claim(ClaimPermission)
    var tool:String {
        if case .claim=self { return "finance.claim.prepare" }
        return "finance.preference.prepare"
    }
    func draft(_ raw:Data,in journal:Journal) throws -> (command:Mutation,detail:String,required:Set<String>) {
        try PostingDigests.checkStringObject(raw)
        guard let root=try JSONSerialization.jsonObject(with:raw) as? [String:Any],
              Set(root.keys)==["tool","arguments"],root["tool"] as? String==tool,
              let args=root["arguments"] as? [String:Any] else { throw FinanceError.invalid }
        if case .claim(let grant)=self { return try grant.draft(args,in:journal) }
        guard args.count==1,let change=args["change"] as? [String:String] else { throw FinanceError.invalid }
        var preferences=journal.preferences
        let detail:String
        let revision=journal.preferenceHistory.first?.id
        switch self {
        case let .suggestion(alias,scope,target,parent):
            guard parent==revision,BookingIntent.validID(alias),
                  change==["action":"set","scope":scope,"value_id":alias] else { throw FinanceError.denied }
            switch scope {
            case "tag":
                guard preferences.suggestedTag != target,
                      let tag=preferences.labels?.items.first(where:{ $0.id==target && !$0.archived }) else { throw FinanceError.denied }
                preferences.suggestedTag=target
                detail="仅在新支出草稿提示标签 "+tag.name+"，不自动关联"
            case "category":
                guard preferences.suggestedCategory != target else { throw FinanceError.invalid }
                preferences.suggestedCategory=target
                detail="没有匹配商户时仅在新支出草稿建议分类 "+target
            default:throw FinanceError.invalid
            }
        case .display(let alias,let grain,let parent):
            guard parent==revision,BookingIntent.validID(alias),grain != preferences.grain,
                  change==["action":"set","scope":"display","value_id":alias] else { throw FinanceError.denied }
            preferences.grain=grain
            detail=grain == .day ? "改为按日展示":"改为按周展示"
        case .removeRule(let alias,let id,let parent):
            guard parent==revision,BookingIntent.validID(alias),change==["action":"delete","id":alias],
                  let index=preferences.rules.firstIndex(where:{ $0.id==id }) else { throw FinanceError.denied }
            let removed=preferences.rules.remove(at:index)
            detail="移除商户建议 \(removed.merchant) · \(removed.funding) → \(removed.category) · 优先级 \(removed.priority)"
        case .claim: throw FinanceError.denied
        }
        try preferences.validate(in:journal)
        let update=PreferenceRevision(action:.replace,parent:revision,snapshot:preferences)
        let command=try Mutation(requestID:financeID(),bookID:journal.bookID,currency:journal.ledger.currency,
                                 changes:[],preferences:update)
        return (command,detail+"。保留 \(preferences.rules.count) 条规则及历史版本，不改变流水。",[])
    }
}

private extension ClaimPermission {
    func draft(_ args:[String:Any],in journal:Journal) throws -> (Mutation,String,Set<String>) {
        guard Set(args.keys).isSubset(of:["action","expense_ids","document_ids","settlement_ids"]),
              args["action"] as? String==action,journal.claimHead==parent,!expenses.isEmpty,
              journal.ledger.accounts[receivable] == .asset,!journal.archived.contains(receivable),
              try journal.currentClaims().staleTransactions.isEmpty
        else { throw FinanceError.stale }
        func bind<T>(_ key:String,_ items:[String:T]) throws -> [T] {
            if items.isEmpty && args[key]==nil { return [] }
            guard let values=args[key] as? [String],(1...100).contains(values.count),values.count==items.count,
                  Set(values)==Set(items.keys),values.allSatisfy(BookingIntent.validID) else { throw FinanceError.invalid }
            return values.compactMap { items[$0] }
        }
        let advances=try bind("expense_ids",expenses)
        let docs=try bind("document_ids",documents)
        let paid=try bind("settlement_ids",settlements)
        guard Set(docs).count==docs.count,docs.isEmpty || ["create","submit"].contains(action),
              paid.isEmpty == !["settle","self_pay"].contains(action) else { throw FinanceError.invalid }
        var claims=journal.claimRevisionID.flatMap { journal.history[$0]?.command.claims?.claims } ?? []
        let before=try journal.currentClaims().balances[id]
        let label:String
        if action=="create" {
            guard before==nil else { throw FinanceError.duplicate }
            claims.append(.init(id:id,receivable:receivable,lines:advances,settlements:[],documents:docs,status:.draft))
            label="建立草稿"
        } else {
            guard let index=claims.firstIndex(where:{ $0.id==id }),claims[index].receivable==receivable,
                  claims[index].lines.count==advances.count,claims[index].lines.allSatisfy(advances.contains),
                  let before,before.outstanding>0 else { throw FinanceError.stale }
            switch action {
            case "submit":
                guard claims[index].status == .draft || claims[index].status == .returned else { throw FinanceError.invalid }
                let original=claims[index].documents
                claims[index].documents=original+docs.filter { !original.contains($0) }
                guard !claims[index].documents.isEmpty else { throw FinanceError.denied }
                claims[index].status = .submitted
                label="标记已提交"
            case "return":
                guard claims[index].status == .submitted else { throw FinanceError.invalid }
                claims[index].status = .returned
                label="标记已退回"
            case "settle","self_pay":
                guard claims[index].status == .submitted else { throw FinanceError.invalid }
                claims[index].settlements+=paid
                label=action=="settle" ? "关联回款":"关联自付"
            default: throw FinanceError.invalid
            }
        }
        guard let selected=claims.first(where:{ $0.id==id }),let after=try journal.claimBalances(claims)[id],
              action != "settle" || after.personal==before?.personal,
              action != "self_pay" || after.received==before?.received else { throw FinanceError.invalid }
        let command=try Mutation(requestID:financeID(),bookID:journal.bookID,currency:journal.ledger.currency,
                                 changes:[],claims:journal.claimRevision(claims))
        let lines=(advances+paid).map { $0.transaction+" · "+$0.minor }+selected.documents.map { "凭证 "+$0 }
        let detail="\(label) · \(id) · \(journal.ledger.currency.rawValue) 最小单位\n"+lines.joined(separator:"\n") +
            "\n垫付 \(after.advanced) · 回款 \(after.received) · 自付 \(after.personal) · 未收 \(after.outstanding)。仅本机记录，不代为提交或付款。"
        return (command,detail,Set(action=="submit" ? selected.documents:docs))
    }
}
