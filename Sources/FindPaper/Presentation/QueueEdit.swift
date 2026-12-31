import SwiftUI

struct QueueEdit: View {
    @Environment(\.dismiss) private var dismiss
    @State private var job: QueueJob
    @State private var saving = false
    @State private var errorMessage: String?
    let collections: [Collection]
    let save: (QueueJob) async -> String?

    init(job: QueueJob, serverID: String, collections: [Collection], save: @escaping (QueueJob) async -> String?) {
        var editable = job
        if job.serverID != serverID || !collections.contains(where: { $0.id == job.collection }) {
            editable.collection = ""
        }
        _job = State(initialValue: editable)
        self.collections = collections
        self.save = save
    }

    var body: some View {
        let colors = DeskColors()
        VStack(alignment: .leading, spacing: 13) {
            Text("编辑任务").font(.system(size: 21, weight: .semibold, design: .serif))
            Text(job.paper.title).font(.subheadline).lineLimit(3).help(job.paper.title)
            Picker("分类", selection: $job.collection) {
                Text("选择文献分类").tag("")
                ForEach(collections) { Text($0.name).tag($0.id) }
            }
            outputPicker($job.mode)
            HStack(spacing: 6) {
                Button("选择本地 PDF") { if let url = Workspace.pickPDF() { job.localPDF = url.path } }
                    .buttonStyle(DeskButton(kind: .secondary)).fixedSize()
                if !job.localPDF.isEmpty {
                    Text(URL(fileURLWithPath: job.localPDF).lastPathComponent)
                        .font(.caption).lineLimit(1).truncationMode(.middle).help(job.localPDF)
                    Button("移除") { job.localPDF = "" }.buttonStyle(DeskButton(kind: .quiet)).fixedSize()
                }
            }
            if job.translation != nil {
                Text("将优先恢复上一次翻译。更换原文或新增输出时，若旧任务不适用，会暂停并提示确认。")
                    .font(.caption).foregroundStyle(colors.muted)
            }
            if let errorMessage {
                Text(errorMessage).font(.caption).foregroundStyle(colors.bad)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("取消", role: .cancel) { dismiss() }.buttonStyle(DeskButton(kind: .secondary))
                    .keyboardShortcut(.cancelAction)
                Button(saving ? "保存中…" : "保存") {
                    guard !saving else { return }
                    saving = true
                    Task {
                        errorMessage = await save(job)
                        saving = false
                        if errorMessage == nil { dismiss() }
                    }
                }.buttonStyle(DeskButton(kind: .primary))
                    .keyboardShortcut(.defaultAction).disabled(job.collection.isEmpty)
            }
        }
        .disabled(saving)
        .interactiveDismissDisabled(saving)
        .padding(18)
        .frame(width: 390)
        .foregroundStyle(colors.ink)
        .tint(colors.accent)
        .background(colors.surface)
    }
}
