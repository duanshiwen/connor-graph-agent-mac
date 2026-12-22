#if FINANCE_ISOLATED_TESTS
import SwiftUI

extension EntityStream {
    func auditPage(_ identifier:String, _ page:Int) throws -> String {
        guard (1...100000).contains(page), identifier.utf8.count <= 36,
              identifier.utf8.allSatisfy({ $0 == 45 || (48...57).contains($0) ||
                  (65...70).contains($0) || (97...102).contains($0) }) else { throw FinanceError.invalid }
        let key = identifier.lowercased()
        func match(_ id:String) -> Bool { key.isEmpty || id.contains(key) }
        let found = history.values.filter { row in
            match(row.op_id) || match(row.command_id) || row.affected_ids.contains(where:match) ||
            row.parents.contains(where:match) || row.dependencies.contains(where:match) ||
            aliases[row.op_id].map(match) == true
        }.sorted { $0.op_id < $1.op_id }
        var last=1,used=0,count=0
        var visible=[(Edit,Range<Int>)]()
        for edit in found {
            try Task.checkCancellation()
            var start=0
            while start<edit.body.changes.count {
                if used==32 || count==10 { last+=1; used=0; count=0 }
                let end=min(edit.body.changes.count,start+32-used)
                if last==page { visible.append((edit,start..<end)) }
                used+=end-start
                count+=1
                start=end
            }
        }
        guard page <= last else { throw FinanceError.invalid }
        var text = "按操作编号排列，共 \(found.count) 条，第 \(page)/\(last) 页。"
        for (edit,range) in visible {
            try Task.checkCancellation()
            let op = edit.op_id
            text += "\n\n\(edit.kind) · \(op)\n命令 \(edit.command_id)"
            if let alias = aliases[op] { text += "\n同命令代表 " + alias }
            for dep in edit.dependencies { text += "\n依赖 " + dep }
            if range.count != edit.body.changes.count {
                text += "\n本操作第 \(range.lowerBound+1) 至 \(range.upperBound) 项，共 \(edit.body.changes.count) 项"
            }
            for row in edit.body.changes[range] {
                let entity = row[0]
                let state:String
                if aliases[op] != nil { state = "同命令副本" }
                else if waiting.contains(op) { state = "等待前置" }
                else if options[entity]?[op] != nil { state = "争议候选" }
                else if blocked.contains(op) { state = "受争议阻挡" }
                else if values[entity]?.operation == op { state = "当前投影" }
                else { state = "历史版本" }
                text += "\n\(state) · \(row[1]) · \(entity)"
                if !row[2].isEmpty { text += "\n父版本 " + row[2] }
                if edit.kind == "entity.resolve" {
                    let matching = Self.parents(row).filter { id in
                        guard let parent=history[aliases[id] ?? id] else { return false }
                        var low=0,high=parent.affected_ids.count
                        while low<high {
                            let mid=(low+high)/2
                            if parent.affected_ids[mid]<entity { low=mid+1 } else { high=mid }
                        }
                        guard low<parent.affected_ids.count,parent.affected_ids[low]==entity else { return false }
                        let field=parent.body.changes[low]
                        return field[1]==row[1] && field[3].utf8.elementsEqual(row[3].utf8)
                    }
                    if !matching.isEmpty { text += "\n与裁决值相同的父版本 " + matching.joined(separator:"、") }
                }
                text += "\n" + row[3]
            }
        }
        return text
    }
}

struct EntityAuditPanel: View {
    let load: @MainActor (String,Int) async throws -> String
    @State private var query = ""
    @State private var page = 1
    @State private var output = ""
    @State private var generation = UUID()
    @State private var busy = false
    @Environment(\.scenePhase) private var phase

    private func reset() {
        generation = UUID()
        busy = false
        output = ""
        page = 1
    }

    private func read(_ index:Int) {
        guard !busy, phase == .active else { return }
        let token = generation, key = query
        busy = true
        output = ""
        Task { @MainActor in
            defer { if generation == token { busy = false } }
            do {
                let result = try await load(key,index)
                guard generation == token, phase == .active else { return }
                output = result
                page = index
            } catch {
                if generation == token { output = "此页不可用，请检查编号、页码或重新核验权限。" }
            }
        }
    }

    var body: some View {
        DisclosureGroup("共享操作与裁决历史") {
            TextField("操作、命令或实体编号，可留空",text:$query).onChange(of:query) { reset() }
            HStack {
                Button("查询") { read(1) }
                Button("上一页") { read(page-1) }.disabled(page==1)
                Button("下一页") { read(page+1) }
            }.buttonStyle(.borderless).disabled(busy).frame(minHeight:48)
            if !output.isEmpty { Text(output).privacySensitive() }
        }.onDisappear { reset(); query = "" }
        .onChange(of:phase) { if phase != .active { reset(); query = "" } }
    }
}
#endif
