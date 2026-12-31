import SwiftUI

struct RepairCenter: View {
    @ObservedObject var model: Workspace
    let edit: (QueueJob) -> Void
    let search: (String) -> Void
    @State private var filter: RepairGroup?
    @State private var retryIDs: Set<UUID> = []
    @State private var showingEnvironment = false
    private let colors = DeskColors()

    var body: some View {
        let categories = Set(model.collections.map(\.id))
        let issues = model.jobs.filter(\.needsRepair)
        let groups = Dictionary(grouping: issues) { $0.repairGroup(server: model.serverID, collections: categories) }
        let safe = groups[.network] ?? []
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("修复中心").font(.system(size: 24, weight: .semibold, design: .serif))
                Spacer()
                Picker("显示异常", selection: $filter) {
                    Text("全部 · \(issues.count)").tag(nil as RepairGroup?)
                    ForEach(RepairGroup.allCases, id: \.self) { group in
                        Text("\(group.rawValue) · \(groups[group]?.count ?? 0)").tag(Optional(group))
                    }
                }.frame(width: 155).labelsHidden()
            }
            if issues.isEmpty {
                DeskEmptyState(title: "当前没有待修复任务", icon: "checkmark.circle")
                    .frame(maxWidth: .infinity, maxHeight: .infinity).modifier(PaperSurface())
            } else {
                HStack {
                    Text("批量操作只会将写入前的网络错误移回等待队列。")
                        .foregroundStyle(colors.muted).font(.callout).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("安全重试 · \(safe.count)") { retryIDs = Set(safe.map(\.id)) }
                        .buttonStyle(DeskButton(kind: .primary)).fixedSize()
                        .disabled(!model.canWriteSelection || safe.isEmpty || (filter != nil && filter != .network))
                }
                if showingEnvironment {
                    HStack(alignment: .top) {
                        ScrollView {
                            Text(model.pdf2zhEnvironmentReport?.message ?? "请在设置中指定 PDF2zh 目录。")
                                .textSelection(.enabled).font(.caption).frame(maxWidth: .infinity, alignment: .leading)
                        }.frame(maxHeight: 90)
                        Button("收起") { showingEnvironment = false }.buttonStyle(DeskButton(kind: .quiet))
                    }.padding(10).modifier(PaperSurface())
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if let filter, groups[filter] == nil {
                            Text("此类任务已处理完毕，可切换到全部。").foregroundStyle(colors.muted)
                        }
                        ForEach(RepairGroup.allCases, id: \.self) { group in
                            if let jobs = groups[group], filter == nil || filter == group {
                                Text("\(group.rawValue) · \(jobs.count)").font(.headline).padding(.top, 4)
                                ForEach(jobs) { job in
                                    RepairCard(model: model, job: job, group: group, edit: edit, search: search) {
                                        showingEnvironment = true
                                        if let directory = PDF2zhDirectory.resolve(model.pdf2zhDirectory) {
                                            model.checkPDF2zh(directory)
                                        } else { model.pdf2zhEnvironmentReport = nil }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        .alert("将 \(retryIDs.count) 项移回等待队列？", isPresented: Binding(
            get: { !retryIDs.isEmpty }, set: { if !$0 { retryIDs = [] } }), presenting: retryIDs) { ids in
            Button("取消", role: .cancel) {}
            Button("确认重试") { Task { await model.retryNetwork(ids) } }
        } message: { _ in Text("不会立即下载或启动翻译。其他异常任务保持原状。") }
    }
}

private struct RepairCard: View {
    @ObservedObject var model: Workspace
    let job: QueueJob
    let group: RepairGroup
    let edit: (QueueJob) -> Void
    let search: (String) -> Void
    let check: () -> Void
    private let colors = DeskColors()
    private var here: Bool { job.serverID == model.serverID && !model.serverID.isEmpty }
    private var categoryOK: Bool { here && model.collections.contains { $0.id == job.collection } }
    private var blocked: Bool { job.awaitingVerification == true || job.paper.isReferenceOnly }
    private var advice: String {
        switch group {
        case .network: return "检查网络后，可将此任务重新排队。"
        case .institution: return "在机构页面完成认证，或补传已获授权的 PDF。"
        case .missing: return "请核对版本，再补传原文或打开出版页。"
        case .environment: return "本次尚未提交翻译。请先检测 PDF2zh 环境，修复后重新排队。启动队列后可能产生翻译费用。"
        case .receipt: return "先核对 Zotero 附件和翻译记录。恢复不会重新提交计费任务。"
        case .library:
            if !here { return "请连接原文库后刷新。" }
            if !categoryOK { return "请刷新分类或编辑任务，重新选择目标分类。" }
            if job.phase == .validateCollection { return "本次尚未写入。请核对分类和条目后重新排队。" }
            return "请核对条目和附件。无法确认上次写入时，恢复不会创建新条目。"
        case .manual:
            if job.awaitingVerification == true { return "版本核对未完成，请重新检索并选择可用来源。" }
            if job.paper.isReferenceOnly { return job.paper.restriction }
            if job.reason == .rateLimit { return "请等待来源解除限流，再逐条重试。" }
            return "请核对来源、版本和分类后再处理。"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(job.paper.title).font(.headline).fixedSize(horizontal: false, vertical: true)
            Text([job.collectionName, job.modeLabel, job.phase?.label, job.reason?.label,
                  job.translation?.state].compactMap { $0 }.joined(separator: " · "))
                .foregroundStyle(colors.muted).font(.caption)
            if !job.message.isEmpty { Text(job.message).foregroundStyle(colors.warning).textSelection(.enabled) }
            Text(advice).font(.callout).foregroundStyle(colors.muted)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) { actions }
                VStack(alignment: .leading, spacing: 5) { actions }
            }.buttonStyle(DeskButton()).disabled(model.working)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(14).frame(maxWidth: .infinity, alignment: .leading).modifier(PaperSurface())
    }

    @ViewBuilder private var actions: some View {
        if blocked {
            Button("重新检索") { search(job.paper.title) }
        } else {
            if group == .library { Button("刷新文库") { model.reload() } }
            if group == .environment || group == .receipt {
                Button("检测 PDF2zh") { check() }
                if let path = job.diagnostic {
                    Button("查看诊断") { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
                }
            }
            if here && job.zoteroKey.range(of: #"^[A-Z0-9]{8}$"#, options: .regularExpression) != nil {
                Button("查看条目") { Workspace.openZotero(job.zoteroKey) }
            }
            if categoryOK && model.canWriteSelection {
                if job.canSupplement && (group == .missing || group == .institution) {
                    if let provider = job.paper.institution, job.requiresLocalPDF != true {
                        Button("机构访问") { model.openInstitution(provider, job: job) }
                    } else if Workspace.webURL(job.fullTextPage ?? job.paper.url) != nil {
                        Button("出版页") { model.openPaperPage(job) }
                    }
                    Button("补传 PDF") { Task { await model.supplement(job.id) } }
                } else if job.requiresLocalPDF != true {
                    Button(job.translationUncertain ? "排队核对回执" : group == .library ? "排队恢复" : "重新排队") {
                        Task { await model.retry(job.id) }
                    }
                }
            }
            if !model.collections.isEmpty { Button("编辑任务") { edit(job) } }
        }
    }
}
