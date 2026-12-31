import AppKit
import SwiftUI

enum QueueFilter: CaseIterable, Hashable {
    case all, open, action, finished

    var title: String {
        switch self {
        case .all: "全部"
        case .open: "未完成"
        case .action: "待处理"
        case .finished: "已完成"
        }
    }

    func includes(_ job: QueueJob) -> Bool {
        switch self {
        case .all: true
        case .open: job.state != .done
        case .action: [.failed, .interrupted, .needsFullText].contains(job.state)
        case .finished: job.state == .done
        }
    }
}

struct QueuePanel: View {
    @ObservedObject var model: Workspace
    @Binding var filter: QueueFilter
    @Binding var query: String
    @State private var confirmClear = false
    @State private var confirmCompleted = false
    @State private var filteredIDs: [UUID] = []
    @State private var appliedQuery = ""
    @State private var matchRevision = -1
    @State private var matchedIDs: Set<UUID>?
    private struct SearchKey: Equatable {
        let filter: QueueFilter
        let query: String
        let revision: Int
    }
    @State private var restart: QueueJob?
    let inSidebar: Bool
    let onDiscover: () -> Void
    let onEdit: (QueueJob) -> Void

    private var colors: DeskColors { DeskColors() }

    var body: some View {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let unfiltered = term.isEmpty && filter == .all
        let visibleIDs = unfiltered ? model.jobIDs : filteredIDs
        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 11) {
                HStack(spacing: 8) {
                    Text("任务队列")
                        .font(.system(size: inSidebar ? 20 : 25, weight: .semibold, design: .serif))
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 0)
                    queueAction
                    queueMenu
                }
                if !model.jobs.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 10) {
                            Text("\(model.waitingCount) 篇等待")
                            Text("\(model.summary.finished) 篇完成")
                            if let progress = model.batchProgress { Text(progress).foregroundStyle(colors.accent) }
                        }
                        let needsFullText = model.summary.needsFullText
                        let failed = model.summary.failed
                        if needsFullText > 0 || failed > 0 || model.summary.verifying > 0 {
                            HStack(spacing: 10) {
                                if needsFullText > 0 { Text("\(needsFullText) 篇待补全文").foregroundStyle(colors.warning) }
                                if model.summary.verifying > 0 { Text("\(model.summary.verifying) 篇核对中") }
                                if failed > 0 { Text("\(failed) 篇异常").foregroundStyle(colors.bad) }
                            }
                        }
                    }
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit().foregroundStyle(colors.muted)
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass").foregroundStyle(colors.muted)
                        SearchInput(prompt: "搜索标题、作者、DOI 或分类", text: $query)
                            .accessibilityLabel("搜索队列")
                        if !query.isEmpty {
                            Text(appliedQuery == term ? "\(visibleIDs.count) 篇" : "…")
                                .foregroundStyle(colors.muted).monospacedDigit()
                            Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.plain).foregroundStyle(colors.muted).accessibilityLabel("清除队列搜索")
                        }
                    }
                    .font(.system(size: 12))
                    .padding(.horizontal, 9).frame(height: 30)
                    .background(colors.canvas, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(colors.border, lineWidth: 1))
                    Picker("筛选任务", selection: $filter) {
                        ForEach(QueueFilter.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented).labelsHidden().accessibilityLabel("筛选任务")
                }
                if !model.rejectedRows.isEmpty {
                    Text("已隔离 \(model.rejectedRows.count) 条无法读取的记录。清空队列会保留这些记录，可从菜单导出。")
                        .font(.caption).foregroundStyle(colors.warning).fixedSize(horizontal: false, vertical: true)
                }
                if !model.cleanupFailures.isEmpty {
                    Button("重试清理 \(model.cleanupFailures.count) 项暂存文件", action: model.retryCleanup)
                        .disabled(model.working)
                }
                if !model.queueProblem.isEmpty {
                    Text(model.queueProblem).font(.caption).foregroundStyle(colors.bad).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(inSidebar ? 14 : 17)
            Divider().overlay(colors.border)
            if model.openingQueue || model.clearingQueue {
                ProgressView(model.openingQueue ? "正在恢复队列…" : "正在移除任务…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if visibleIDs.isEmpty {
                VStack(spacing: 11) {
                    DeskEmptyState(title: model.jobs.isEmpty ? "暂无任务" : "当前筛选没有任务", icon: "tray")
                        .frame(minHeight: 78, maxHeight: 115)
                    if !model.jobs.isEmpty {
                        Button("显示全部任务") { filter = .all; query = "" }
                            .buttonStyle(DeskButton(kind: .secondary))
                    } else if !inSidebar {
                        Button("查找论文", action: onDiscover)
                            .buttonStyle(DeskButton(kind: .secondary))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(visibleIDs, id: \.self) { id in
                            if let position = model.jobPositions[id] {
                                queueRow(model.jobs[position])
                                if id != visibleIDs.last { Divider().overlay(colors.border).padding(.horizontal, 13) }
                            }
                        }
                    }
                    .padding(5)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .modifier(PaperSurface())
        .task(id: SearchKey(filter: filter, query: term, revision: filter == .all ? model.searchRevision : model.queueRevision)) {
            guard !unfiltered, !model.jobs.isEmpty else {
                if model.jobs.isEmpty { query = "" }
                appliedQuery = ""
                matchedIDs = nil
                if !filteredIDs.isEmpty { filteredIDs = [] }
                return
            }
            if term != appliedQuery { try? await Task.sleep(nanoseconds: 140_000_000) }
            guard !Task.isCancelled else { return }
            let snapshot = model.jobs
            let selected = filter
            let revision = model.searchRevision
            let cached = term == appliedQuery && matchRevision == revision ? matchedIDs : nil
            let task = Task.detached(priority: .userInitiated) {
                let matches = term.isEmpty ? nil : (cached ?? QueueSearch.matches(term, in: snapshot))
                let ids = snapshot.compactMap { job -> UUID? in
                    guard !Task.isCancelled, selected.includes(job), matches?.contains(job.id) != false else { return nil }
                    return job.id
                }
                return (matches, ids)
            }
            let (matches, ids) = await withTaskCancellationHandler(operation: { await task.value }, onCancel: { task.cancel() })
            guard !Task.isCancelled else { return }
            guard revision == model.searchRevision else { return }
            matchRevision = revision
            matchedIDs = matches
            appliedQuery = term
            if filteredIDs != ids { filteredIDs = ids }
        }
        .alert("清理已完成任务？", isPresented: $confirmCompleted) {
            Button("取消", role: .cancel) {}
            Button("清理已完成", role: .destructive) {
                Task {
                    await model.clearCompleted()
                    if model.summary.finished == 0 && filter == .finished { filter = .all }
                }
            }
        } message: {
            Text("将移除队列中全部 \(model.summary.finished) 条已完成记录，包括筛选外的记录。保留未完成任务、原始文件及 Zotero 条目。")
        }
        .alert("重新提交翻译？", isPresented: Binding(get: { restart != nil },
               set: { if !$0 { restart = nil } }), presenting: restart) { job in
            Button("取消", role: .cancel) {}
            Button("重新翻译") { Task { await model.retry(job.id, restartTranslation: true) } }
        } message: { job in
            Text("上次的任务可能仍在运行，重新提交可能产生额外翻译费用。")
        }
        .alert("清空整个队列？", isPresented: $confirmClear) {
            Button("取消", role: .cancel) {}
            Button("清空队列", role: .destructive) {
                Task {
                    await model.clearQueue()
                    if model.jobs.isEmpty { filter = .all }
                }
            }
        } message: {
            Text("将移除所有 \(model.jobs.count) 条任务及其应用暂存文件，包括当前筛选未显示的任务。")
        }
    }

    private var queueMenu: some View {
        Menu {
            if model.batchActive {
                Button("立即停止队列", action: model.cancel)
                    .disabled(model.cancelling)
            }
            Button("导出队列备份…", action: model.exportQueue)
            Button("从备份恢复…") { Task { await model.previewBackup() } }
                .disabled(model.working || model.openingQueue || model.queue == nil || model.serverID.isEmpty)
            Button("清理已完成任务…") { confirmCompleted = true }
                .disabled(!model.canClearQueue || model.summary.finished == 0)
            Divider()
            Button("清空队列…", role: .destructive) { confirmClear = true }
                .disabled(!model.canClearQueue)
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("队列操作")
        .help("停止或清空任务队列")
    }

    private var queueAction: some View {
        Group {
            if model.institutionBrowser?.request.jobID != nil {
                Button("暂停机构下载", action: model.pauseInstitution)
                    .buttonStyle(DeskButton(kind: .secondary))
            } else if model.batchActive {
                Button(model.cancelling ? "正在停止" : model.pauseRequested ? "本篇后暂停中" : "本篇后暂停") {
                    model.pauseQueue()
                }
                    .buttonStyle(DeskButton(kind: .secondary))
                    .disabled(model.pauseRequested || model.cancelling)
                    .help("完成当前论文后暂停，保留剩余任务")
            } else {
                Button {
                    if filter == .finished || filter == .action { filter = .all }
                    query = ""
                    model.runQueue()
                } label: {
                    Label(query.isEmpty && filter == .all ? "开始队列" : "开始全部", systemImage: "play.fill")
                }
                .buttonStyle(DeskButton(kind: .primary))
                .disabled(!model.canStartQueue || !model.queueProblem.isEmpty)
                .help("启动整个队列中的可执行任务，包括筛选外的任务")
            }
        }
        .fixedSize()
    }

    private func queueRow(_ job: QueueJob) -> some View {
        let institution = model.institutionBrowser.flatMap { $0.request.jobID == job.id ? $0 : nil }
        let tone = job.state == .failed ? colors.bad : [.interrupted, .needsFullText].contains(job.state) ? colors.warning
            : job.state == .running ? colors.accent : job.state == .done ? colors.good : colors.muted
        return HStack(alignment: .top, spacing: 9) {
            Image(systemName: jobIcon(job.state))
                .font(.system(size: 12, weight: .semibold))
                .frame(width: 24, height: 24)
                .foregroundStyle(tone)
                .background(tone.opacity(0.09), in: RoundedRectangle(cornerRadius: 6))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                if job.canSwitchSource, let options = job.sourceOptions, options.count > 1 {
                    Menu {
                        Button("自动尝试同一出版版") { Task { await model.switchSource(job.id, to: nil) } }
                        ForEach(options) { choice in
                            Button(choice.versionDescription) { Task { await model.switchSource(job.id, to: choice) } }
                        }
                    } label: {
                        Label(job.automaticSource == true ? "自动换源 · 同一出版版" : "下载来源 · " + (job.paper.source ?? job.paper.origin),
                              systemImage: "arrow.triangle.2.circlepath")
                    }
                    .menuStyle(.borderlessButton).fixedSize().disabled(model.working)
                } else if job.paper.pinned == true {
                    Label(job.paper.versionDescription, systemImage: "doc.badge.checkmark")
                        .font(.caption).foregroundStyle(colors.good).lineLimit(2)
                }
                Text(job.paper.title).font(.system(size: 13, weight: .semibold))
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true).help(job.paper.title)
                Text("\(job.collectionName) · \(job.modeLabel)")
                    .font(.caption2).foregroundStyle(colors.muted).lineLimit(1)
                    .help("\(job.collectionName) · \(job.modeLabel)")
                HStack(spacing: 6) {
                    Text(job.awaitingVerification == true && job.state == .waiting ? "核对中" : institution != nil && job.reason == nil ? "运行中" : job.state.label).foregroundStyle(tone)
                    if job.state != .done && job.state != .waiting, let phase = job.phase {
                        Text(phase.label).foregroundStyle(colors.muted)
                    }
                    if let reason = job.reason {
                        let accessLabel = job.paper.institution == .acm ? "需网页访问" : "需机构访问"
                        Text(reason == .access && job.paper.institution != nil ? accessLabel : reason.label)
                            .foregroundStyle(tone)
                    }
                }
                .font(.system(size: 11, weight: .semibold))
                if job.state != .running && !job.message.isEmpty {
                    Text(job.message).font(.caption).foregroundStyle(colors.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let issue = job.ieeeDirectIssue {
                    Text("IEEE 直连 · \(issue)").font(.caption2).foregroundStyle(colors.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let source = job.pdfSource, job.originalSaved {
                    Text("原文来源 · \(source)").font(.caption2).foregroundStyle(colors.muted)
                }
                if let institution {
                    InstitutionQueueProgress(browser: institution, showPage: model.showInstitution)
                } else if job.state == .running {
                    LiveJobProgress(activity: model.activity, snapshot: job)
                }
                if job.awaitingVerification == true {
                    if job.state == .failed {
                        Button("移除未核验任务") { Task { await model.remove(job.id) } }.disabled(model.working)
                    }
                } else if job.paper.isReferenceOnly && job.state != .done {
                    Text(job.paper.restriction).font(.caption).fixedSize(horizontal: false, vertical: true)
                } else if job.requiresLocalPDF == true {
                    Button("重新选择 PDF") { Task { await model.supplement(job.id) } }.disabled(model.working)
                } else if job.canSupplement && institution == nil {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 6) { supplementActions(job) }
                        VStack(alignment: .leading, spacing: 6) { supplementActions(job) }
                    }
                } else if [.failed, .interrupted].contains(job.state) {
                    if job.translationUncertain {
                        Text("恢复会先核对原任务。重新翻译可能再次计费。")
                            .font(.caption2).foregroundStyle(colors.warning)
                        Button("重新翻译…") { restart = job }
                            .buttonStyle(DeskButton(kind: .quiet)).disabled(model.working)
                    }
                    Button(!job.translationUncertain ? "重试" : "恢复任务") { Task { await model.retry(job.id) } }
                        .buttonStyle(DeskButton(kind: .secondary)).disabled(model.working)
                } else if job.canTryCampusDirect {
                    Button("校园网直连") { Task { await model.tryCampusDirect(job.id) } }
                        .buttonStyle(DeskButton(kind: .quiet)).disabled(model.working)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Menu {
                if job.state != .done && job.awaitingVerification != true {
                    Button("编辑任务") { onEdit(job) }.disabled(model.working || model.collections.isEmpty)
                }
                if !job.zoteroKey.isEmpty && job.serverID == model.serverID {
                    Button("查看 Zotero 条目") { Workspace.openZotero(job.zoteroKey) }
                }
                if let diagnostic = job.diagnostic {
                    Button("查看翻译诊断") { NSWorkspace.shared.open(URL(fileURLWithPath: diagnostic)) }
                }
                if job.paper.source == "中国知网" {
                    Button("在浏览器打开知网") { model.openPaperPage(job) }
                }
                if let url = Workspace.webURL(job.pdfURL ?? ""), job.originalSaved {
                    Button("查看 PDF 来源") { NSWorkspace.shared.open(url) }
                }
                if job.canSupplement && (job.paper.institution == nil || !job.localPDF.isEmpty) {
                    Button("重新排队") { Task { await model.retry(job.id) } }.disabled(model.working)
                }
                Button("从队列移除") { Task { await model.remove(job.id) } }.disabled(model.working)
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 13, weight: .semibold))
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("任务操作")
        }
        .padding(10)
        .background(job.state == .running ? colors.accentSoft : Color.clear, in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder
    private func supplementActions(_ job: QueueJob) -> some View {
        if let provider = job.paper.institution {
            Button(provider == .acm ? "打开 ACM 下载" : job.reason == .authentication ? "重新认证" : "机构访问并下载") {
                model.openInstitution(provider, job: job)
            }
                .buttonStyle(DeskButton(kind: .secondary)).disabled(model.working)
            Button("补传 PDF") { Task { await model.supplement(job.id) } }
                .buttonStyle(DeskButton(kind: .quiet)).disabled(model.working)
        } else {
            Button("补传 PDF") { Task { await model.supplement(job.id) } }
                .buttonStyle(DeskButton(kind: .secondary)).disabled(model.working)
        }
        if job.paper.institution != nil {
            if job.canTryCampusDirect {
                Button("校园网直连") { Task { await model.tryCampusDirect(job.id) } }
                    .buttonStyle(DeskButton(kind: .quiet)).disabled(model.working)
            }
        } else if job.state == .failed || job.state == .interrupted {
            Button("重试") { Task { await model.retry(job.id) } }
                .buttonStyle(DeskButton(kind: .quiet)).disabled(model.working)
        } else if Workspace.webURL(job.fullTextPage ?? job.paper.url) != nil {
            Button("打开出版页") { model.openPaperPage(job) }
                .buttonStyle(DeskButton(kind: .quiet))
        }
    }

    private func jobIcon(_ state: QueueState) -> String {
        switch state {
        case .waiting: "clock"
        case .running: "arrow.triangle.2.circlepath"
        case .done: "checkmark"
        case .failed: "exclamationmark"
        case .interrupted: "pause"
        case .needsFullText: "doc.badge.plus"
        }
    }
}

private struct InstitutionQueueProgress: View {
    @ObservedObject var browser: InstitutionBrowser
    let showPage: () -> Void

    var body: some View {
        if browser.downloading {
            if let progress = browser.progress {
                ProgressView(value: progress).accessibilityLabel("下载机构全文")
            } else {
                ProgressView().controlSize(.small).accessibilityLabel("下载机构全文")
            }
        }
        Button("查看机构页面", action: showPage)
            .buttonStyle(DeskButton(kind: .quiet))
    }
}

private struct LiveJobProgress: View {
    @ObservedObject var activity: QueueActivity
    let snapshot: QueueJob

    var body: some View {
        let job = activity.active.flatMap { $0.id == snapshot.id ? $0 : nil } ?? snapshot
        if !job.message.isEmpty {
            Text(job.message).font(.caption).foregroundStyle(DeskColors().muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        if let percent = job.progress {
            ProgressView(value: Double(percent), total: 100) {
                let label = job.phase == .translate ? "PDF2zh 进度" : job.phase?.label ?? "处理"
                Text("\(label) · \(percent)%").font(.caption2).monospacedDigit()
            }.tint(DeskColors().accent)
        } else {
            ProgressView().controlSize(.small).accessibilityLabel(job.phase?.label ?? "正在处理")
        }
    }
}
