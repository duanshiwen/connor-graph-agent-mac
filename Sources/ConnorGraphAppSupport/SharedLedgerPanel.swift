import SwiftUI

struct LedgerDraftEnvelope: Codable,Sendable {
    let meta: ConnorJSONValue
    let lines: [ConnorJSONValue]
}

struct LedgerDraftCommand: Encodable,Sendable {
    let account: UInt
    let device: String
    let book: String
    let action: String
    let id: String
    var lifetime: Int64 = 0
    var cursor: Int64 = 0
    var sealed: LedgerDraftEnvelope?
}

struct LedgerDraftPage: Decodable,Sendable {
    struct Entry: Decodable,Sendable {
        let id: String
        let book: String
        let status: String
        let sealed: LedgerDraftEnvelope
    }
    let drafts: [Entry]
}

@MainActor struct SharedLedgerPanel: View {
    let model: AccountLedgerFeatureModel
    let owner: String
    let book: String
    let session: AccountLedgerDialogue?
    let token: String?
    let locked: Bool
    let onTransfer: () -> Void
    private struct Card: Identifiable,Sendable {
        let status: String
        let draft: SharedLedgerDraft
        let review: SharedLedgerDraft.Review?
        var id: String { draft.id }
    }

    @State private var cards: [Card] = []
    @State private var result = ""
    @State private var working = false
    @State private var refresh = 0
    private var current: Bool { model.runtime.contextStamp == owner && model.selectedBookID == book }
    var body: some View {
        if let identity = model.contactIdentity,identity.isDeviceSyncEnabled,identity.currentUser != nil,current {
            VStack(alignment: .leading,spacing: 8) {
                if let token {
                    Button("在我的设备上确认（加密同步）") { perform("share",token) }.frame(minHeight: 40)
                }
                if !result.isEmpty {
                    Text(result)
                    Button("刷新共享结果") { refresh += 1 }.frame(minHeight: 40)
                }
                ForEach(cards) { card in
                    Text(card.review?.text ?? "草案依据有变化或存在同额记录，请先核对。")
                    if card.status == "pending" {
                        HStack {
                            Button("确认共享草案 · "+String(card.id.prefix(8))) { perform("confirm",card.id,card) }.disabled(card.review == nil)
                            Button("取消共享草案") { perform("cancel",card.id) }
                        }.frame(minHeight: 40)
                    } else if let review = card.review {
                        ForEach(review.ids.indices,id: \.self) { i in
                            Button("查看第 \(i+1) 笔") { model.showTransaction(review.ids[i]) }.frame(minHeight: 40)
                        }
                    }
                }
            }.disabled(working || locked)
            .task(id: String(refresh)+"|"+String(model.dataRevision)+"|"+String(working)) {
                while !Task.isCancelled && current && !working {
                    do {
                        let latest = try await request("list","")
                        if !Task.isCancelled && current { cards = latest }
                    } catch { if !Task.isCancelled { cards = [] } }
                    try? await Task.sleep(for: .seconds(20))
                }
            }
        }
    }

    private func request(_ action: String,_ id: String,_ draft: SharedLedgerDraft? = nil) async throws -> [Card] {
        guard current,let identity = model.contactIdentity,let account = identity.currentUser?.id else { throw CancellationError() }
        let cipher = try AccountSyncPayloadCipher(keyData: identity.accountSyncKey(userID: String(account)))
        var body = LedgerDraftCommand(account: account,device: identity.syncDeviceID,book: book,action: action,id: id)
        if let draft {
            let meta = try cipher.encrypt(.object(draft.meta),collection: "ledger_drafts",recordID: id)
            let lines = try draft.lines.enumerated().map { i,row in
                try cipher.encrypt(.object(row),collection: "finance_transactions",recordID: "tx_"+id+"_"+String(i))
            }
            body.lifetime = draft.lifetime
            body.sealed = LedgerDraftEnvelope(meta: meta,lines: lines)
        }
        let page = try await identity.sharedLedgerPage(body)
        guard current else { throw CancellationError() }
        let service = model.runtime.service,scope = owner,bookID = book
        return try await Task.detached {
            try page.drafts.map { entry -> Card in
                guard (id.isEmpty || id == entry.id),entry.book == bookID else { throw AccountSyncCryptoError.invalidEnvelope }
                func open(_ value: ConnorJSONValue,_ collection: String,_ key: String) throws -> SharedLedgerDraft.Record {
                    let clear = try cipher.decrypt(value,collection: collection,recordID: key)
                    guard clear.encrypted,case .object(let row) = clear.payload else { throw AccountSyncCryptoError.invalidEnvelope }
                    return row
                }
                let meta = try open(entry.sealed.meta,"ledger_drafts",entry.id)
                let lines = try entry.sealed.lines.enumerated().map { i,value in try open(value,"finance_transactions","tx_"+entry.id+"_"+String(i)) }
                let decoded = SharedLedgerDraft(id: entry.id,meta: meta,lines: lines)
                let review = try? decoded.review(service,owner: scope,book: bookID,posted: entry.status == "posted")
                return Card(status: entry.status,draft: decoded,review: review)
            }
        }.value
    }

    private func perform(_ action: String,_ id: String,_ expected: Card? = nil) {
        guard !locked,!working,current else { return }
        if action != "cancel",let identity = model.contactIdentity {
            guard case .upToDate = identity.deviceSyncStatus else {
                result = "请先联网完成同步，再操作共享草案。"
                identity.requestDeviceSyncPass()
                return
            }
        }
        working = true
        Task {
            defer { working = false }
            do {
                var outgoing: SharedLedgerDraft?
                if action == "share" {
                    guard let session else { throw CancellationError() }
                    outgoing = try await session.handoff(id)
                    onTransfer()
                }
                if action == "confirm" {
                    guard let checked = try await request("status",id).first else { throw CancellationError() }
                    if checked.status == "posted" { result = "已确认，回执 "+String(id.prefix(8)); return }
                    guard checked.status == "pending",checked.review != nil,checked.review == expected?.review,checked.draft == expected?.draft
                    else { result = "草案或账本已变化，请重新核对。"; return }
                }
                let response = try await request(action,id,outgoing)
                guard current else { return }
                switch response.first?.status {
                case "posted": result = "已确认，回执 "+String(id.prefix(8))+"。正在同步流水。"
                case "pending": result = "已移交我的设备。请核对共享预览后单独确认，修改前先取消共享。"
                case "cancelled": result = "已取消共享草案。"
                default: result = "账本有变化或草案已过期，请重新预览。"
                }
            } catch { if current { result = "未确认共享结果。请联网刷新原请求 "+String(id.prefix(8))+"，不要重新入账。" } }
        }
    }
}
