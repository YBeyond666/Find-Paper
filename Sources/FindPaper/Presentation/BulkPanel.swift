import SwiftUI

struct BulkPanel: View {
    @ObservedObject var model: Workspace
    @ObservedObject var lookup: BulkLookup
    let openQueue: () -> Void
    private let colors = DeskColors()
    @State private var confirmation: BulkSubmission?
    @State private var reviewEdit = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("批量检索").font(.system(size: 24, weight: .semibold, design: .serif))
                Spacer()
                if lookup.active {
                    Button(lookup.stopping ? "正在停止…" : "取消检索") { lookup.cancel() }
                        .disabled(lookup.stopping)
                } else if !lookup.rows.isEmpty {
                    Button("修改输入") {
                        if lookup.chosen.isEmpty { lookup.edit() } else { reviewEdit = true }
                    }
                    if lookup.rows.contains(where: { [.failed, .cancelled].contains($0.state) }) {
                        Button("重试未完成") { lookup.retry() }
                    }
                }
            }
            .buttonStyle(DeskButton()).disabled(model.savingQueue)
            if !lookup.notice.isEmpty {
                Text(lookup.notice).font(.callout).foregroundStyle(colors.accent).textSelection(.enabled)
            }
            if lookup.rows.isEmpty {
                editor.disabled(model.savingQueue)
            } else {
                results
                destination
            }
        }
        .onAppear { lookup.syncDestination(model) }
        .onChange(of: model.serverID) { _ in lookup.syncDestination(model) }
        .onChange(of: model.collections.map(\.id)) { _ in lookup.syncDestination(model) }
        .alert("返回输入页？", isPresented: $reviewEdit) {
            Button("保留选择", role: .cancel) {}
            Button("重新编辑") { lookup.edit() }
        } message: { Text("保留原始输入，清除本轮结果和勾选。已入队的任务不受影响。") }
        .alert("确认加入任务队列？", isPresented: Binding(get: { confirmation != nil },
               set: { if !$0 { confirmation = nil } }), presenting: confirmation) { plan in
            Button("取消", role: .cancel) {}
            Button("加入队列") {
                Task {
                    if await model.commitBulk(plan), plan.single == nil, !lookup.active,
                       lookup.rows.allSatisfy({ model.queuedPaper(for: $0) != nil }) {
                        openQueue()
                    }
                }
            }
        } message: { plan in
            Text("\(plan.description)\n\(plan.name) · \(PaperOutput(rawValue: plan.output)?.label ?? "")\n按所选版本入队，跳过相同任务。需手动启动队列。")
        }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("每行一篇，最多 50 条不同的有效输入", systemImage: "text.alignleft")
                .font(.headline)
            Text("支持论文标题、DOI、arXiv 编号或公开网址。检索后逐条选择版本。")
                .foregroundStyle(colors.muted).font(.callout)
            ZStack(alignment: .topLeading) {
                TextEditor(text: $lookup.draft)
                    .font(.system(size: 14)).scrollContentBackground(.hidden)
                    .accessibilityLabel("待检索论文").padding(10)
                if lookup.draft.isEmpty {
                    Text(verbatim: "Attention Is All You Need\n1706.03762v7\nhttps://doi.org/10.1145/…")
                        .font(.system(size: 14)).foregroundStyle(colors.muted.opacity(0.75))
                        .padding(15).allowsHitTesting(false)
                }
            }
            .background(colors.canvas, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(colors.border))
            HStack {
                Text("自动匹配来源 · 最多两行同时检索").font(.caption).foregroundStyle(colors.muted)
                Spacer()
                Button("开始检索") { lookup.start() }.buttonStyle(DeskButton(kind: .primary))
                    .disabled(lookup.draft.isEmpty)
            }
        }.padding(16).modifier(PaperSurface())
    }

    private var results: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("已处理 \(lookup.finished)/\(lookup.rows.count)").monospacedDigit()
                if lookup.duplicates > 0 { Text("已合并 \(lookup.duplicates) 条重复输入").foregroundStyle(colors.muted) }
                Spacer()
                Text("已选 \(lookup.chosen.count) 篇").foregroundStyle(colors.accent)
            }.font(.callout)
            ProgressView(value: Double(lookup.finished), total: Double(max(1, lookup.rows.count)))
                .progressViewStyle(.linear)
            let blocker = model.bulkBlocker
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(lookup.rows) { row in
                        BulkResultRow(lookup: lookup, row: row, queued: model.queuedPaper(for: row),
                                      blocked: blocker != nil) {
                            confirmation = model.bulkSubmission(single: row.id)
                        }
                        Divider()
                    }
                }
                .padding(.horizontal, 14)
            }
            .modifier(PaperSurface()).disabled(model.savingQueue)
        }
    }

    private var destination: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let reason = model.bulkBlocker {
                Text(reason).font(.caption).foregroundStyle(colors.warning)
            } else {
                Text("勾选后可一起入队，也可逐篇加入。其他行无需删除或等待。")
                    .font(.caption).foregroundStyle(colors.muted)
            }
            ViewThatFits(in: .horizontal) {
                HStack { pickers.frame(width: 350); Spacer(); commitButton }
                VStack(alignment: .trailing) {
                    HStack { pickers; Spacer(minLength: 0) }
                    commitButton
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(12).modifier(PaperSurface()).disabled(model.savingQueue)
    }

    private var pickers: some View {
        HStack {
            Picker("目标分类", selection: $lookup.target) {
                Text("选择分类").tag("")
                ForEach(model.collections) { Text($0.name).tag($0.id) }
            }.labelsHidden().accessibilityLabel("目标分类")
            outputPicker($lookup.mode).labelsHidden().accessibilityLabel("翻译方式")
        }
    }

    private var commitButton: some View {
        Button("选中入队 · \(lookup.chosen.count)") {
            confirmation = model.bulkSubmission()
        }.buttonStyle(DeskButton(kind: .primary))
        .disabled(lookup.chosen.isEmpty || model.bulkBlocker != nil)
    }
}

private struct BulkResultRow: View {
    @ObservedObject var lookup: BulkLookup
    let row: BulkRow
    let queued: Paper?
    let blocked: Bool
    let enqueue: () -> Void
    @State private var expanded = false
    private let colors = DeskColors()

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                if row.state == .searching { ProgressView().controlSize(.small) }
                if let candidate = row.directCandidate, queued == nil {
                    Toggle("选入本批", isOn: Binding(get: { row.selected != nil }, set: { checked in
                        lookup.choose(row.id, checked ? candidate.id : nil)
                    })).toggleStyle(.checkbox).labelsHidden().accessibilityLabel("批量选择 " + candidate.title)
                }
                Text(row.input.query).lineLimit(2).help(row.input.query).font(.headline)
                Spacer(minLength: 4)
                if row.state == .ready {
                    if row.choices.count > 1 {
                        Button(expanded ? "收起" : row.selected == nil && queued == nil ? "选择版本 · \(row.choices.count)" : "换版本") {
                            expanded.toggle()
                        }.buttonStyle(DeskButton())
                    }
                    if !expanded {
                        if queued != nil {
                            Label("已入队", systemImage: "checkmark.circle.fill")
                                .foregroundStyle(colors.good).font(.callout).fixedSize()
                        } else if row.directCandidate != nil {
                            Button("加入队列", action: enqueue).buttonStyle(DeskButton()).disabled(blocked)
                        }
                    }
                } else if row.state == .failed || row.state == .cancelled {
                    Button("重试") { lookup.retry(row.id) }.disabled(lookup.stopping).buttonStyle(DeskButton())
                }
            }
            if row.state == .pending { Text("等待查询").foregroundStyle(colors.muted) }
            if !row.message.isEmpty {
                Text(row.message).foregroundStyle([.failed, .invalid].contains(row.state) ? colors.bad : colors.muted)
                    .font(.caption).textSelection(.enabled)
            }
            if expanded {
                ForEach(row.choices) { paper in
                    Button {
                        lookup.choose(row.id, queued?.matches(paper) == true ? nil : paper.id)
                        expanded = false
                    } label: {
                        HStack {
                            Image(systemName: row.selection == paper.id ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(colors.accent)
                            details(paper)
                        }.padding(8).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            } else if let paper = queued ?? row.selected {
                details(paper)
            } else if let paper = row.choices.first {
                if row.choices.count == 1 {
                    details(paper)
                } else {
                    Text("首条候选 · " + paper.title).font(.callout).lineLimit(2).help(paper.title)
                    Text(paper.versionDescription + " · 待核对").font(.caption).foregroundStyle(colors.muted)
                }
            }
        }.padding(.vertical, 11)
    }

    private func details(_ paper: Paper) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(paper.title).font(.callout).fixedSize(horizontal: false, vertical: true)
            let authors = paper.authors.prefix(2).joined(separator: "、")
            if !authors.isEmpty || !paper.venue.isEmpty {
                Text([authors, paper.venue].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(colors.muted)
            }
            Text([paper.versionDescription, paper.doi].filter { !$0.isEmpty }.joined(separator: " · "))
                .font(.caption).foregroundStyle(colors.accent)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
