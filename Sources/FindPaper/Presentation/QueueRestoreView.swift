import SwiftUI

struct QueueRestoreView: View {
    @Environment(\.dismiss) private var dismiss
    let plan: QueueRestorePlan
    let confirm: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("恢复队列备份").font(.title2.bold())
            Text("新增 \(plan.additions.count) 条 · 跳过重复 \(plan.duplicates) 条 · 其他文库 \(plan.otherLibrary) 条")
            Text("跳过无效、隔离或分类失效的记录 \(plan.invalid) 条。需重选文件 \(plan.files) 条，待核对翻译 \(plan.reviews) 条。")
                .foregroundStyle(.secondary)
            List(plan.additions) { job in
                VStack(alignment: .leading) {
                    Text(job.paper.title).lineLimit(2)
                    Text(job.collectionName + " · " + job.state.label).font(.caption).foregroundStyle(.secondary)
                }
            }
            Text("仅合并到当前队列，保留现有记录。未完成的任务会暂停，无法从备份恢复 PDF 文件或自动重提翻译。")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("确认合并") { dismiss(); confirm() }
                    .buttonStyle(.borderedProminent).disabled(plan.additions.isEmpty)
            }
        }
        .padding(20).frame(width: 480, height: 440)
    }
}
