import AppKit
import SwiftUI
import PDFKit

private enum DeskPage { case discover, bulk, queue, repair }

struct MainView: View {
    @ObservedObject var model: Workspace
    @StateObject private var library = LibraryProbe()
    @FocusState private var searchFocused: Bool
    @State private var page: DeskPage = .discover
    @State private var queueQuery = ""
    @State private var filter: QueueFilter = .all
    @State private var showHints = false
    @State private var showCollectionPath = false
    @State private var editingJob: QueueJob?

    private var colors: DeskColors { DeskColors() }
    private var unfinished: Int { model.jobs.count - model.summary.finished }
    private var canSearch: Bool {
        model.canLookup && !model.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        let target = page == .discover ? LibraryProbe.Target(model) : nil
        return GeometryReader { geometry in
            let width = geometry.size.width
            let compact = width < 660
            let short = geometry.size.height < 620
            let split = width >= 1020 && page == .discover
            let gutter: CGFloat = compact ? 14 : 24
            VStack(spacing: 0) {
                header(compact: width < 820)
                Rectangle().fill(colors.border).frame(height: 1)
                Group {
                    if split {
                        HStack(alignment: .top, spacing: 18) {
                            discovery(compact: false, short: short)
                            queuePanel(inSidebar: true)
                                .frame(width: min(368, max(316, width * 0.31)))
                        }
                    } else if page == .discover {
                        discovery(compact: compact, short: short)
                            .frame(maxWidth: 930)
                    } else if page == .bulk {
                        BulkPanel(model: model, lookup: model.bulk) { page = .queue }
                            .frame(maxWidth: 930)
                    } else if page == .repair {
                        RepairCenter(model: model, edit: { editingJob = $0 }) { title in
                            model.query = title
                            page = .discover
                            searchFocused = true
                        }.frame(maxWidth: 930)
                    } else {
                        queuePanel(inSidebar: false)
                            .frame(maxWidth: 930)
                    }
                }
                .frame(maxWidth: 1500, maxHeight: .infinity)
                .padding(.horizontal, gutter)
                .padding(.vertical, compact ? 12 : 19)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                Rectangle().fill(colors.border).frame(height: 1)
                statusBar(compact: compact)
            }
            .background(colors.canvas)
        }
        .frame(minWidth: 448, minHeight: 530)
        .foregroundStyle(colors.ink)
        .tint(colors.accent)
        .task { if model.collections.isEmpty { model.reload() } }
        .onChange(of: model.query) { _ in model.queryChanged() }
        .task(id: target) { await library.refresh(target, papers: model.matching) }
        .onDisappear { library.stop(); model.bulk.cancel(); model.cancelLookup(); model.cancel() }
        .sheet(item: $model.pdfReview) { review in
            VStack(alignment: .leading, spacing: 12) {
                Text(review.existingItem == nil ? "请核对 PDF 与题录" : "仅题名相同，请确认 Zotero 条目").font(.headline)
                if let existing = review.existingItem {
                    Text("已有条目 · " + existing).textSelection(.enabled)
                    Text("待入库论文").font(.caption)
                }
                Text(review.title).textSelection(.enabled)
                if !review.doi.isEmpty { Text(review.doi).font(.caption).textSelection(.enabled) }
                if review.hasPreview { PDFPreview(file: review.file) }
                else { Spacer() }
                HStack {
                    Button("跳过此文件") { model.confirmPDF(review, accept: false) }
                        .keyboardShortcut(.cancelAction)
                    Spacer()
                    if review.allowNew {
                        Button("新建独立条目") { model.confirmPDF(review, accept: false, create: true) }
                    }
                    Button(review.existingItem == nil ? "确认是这篇论文" : "使用已有条目") { model.confirmPDF(review, accept: true) }
                        .buttonStyle(.borderedProminent)
                }
            }
            .padding().frame(width: 630, height: review.hasPreview ? 600 : 260)
            .interactiveDismissDisabled()
        }
        .sheet(item: $model.restorePlan) { plan in
            QueueRestoreView(plan: plan) {
                Task { await model.mergeBackup(plan) }
            }
        }
        .sheet(item: $editingJob) { job in
            QueueEdit(job: job, serverID: model.serverID, collections: model.collections, save: model.edit)
        }
        .sheet(item: $model.presentedInstitution) { browser in
            InstitutionAccessSheet(browser: browser, close: model.pauseInstitution, deferJob: model.deferInstitution)
        }
        .alert("PDF2zh Server 有新版本", isPresented: $model.showsPDF2zhUpdate,
               presenting: model.pdf2zhUpdate) { _ in
            Button("现在更新") { model.answerPDF2zhUpdate(install: true) }
            Button("暂用当前版本", role: .cancel) { model.answerPDF2zhUpdate(install: false) }
        } message: { update in
            Text("当前为 \(update.current)，可更新至 \(update.latest)。选择后继续翻译。")
        }
    }

    private func header(compact: Bool) -> some View {
        HStack(spacing: compact ? 8 : 18) {
            HStack(spacing: 8) {
                if let mark = NSImage(named: "AppMark") {
                    Image(nsImage: mark).resizable().interpolation(.high)
                        .frame(width: 27, height: 27).accessibilityHidden(true)
                }
                if !compact {
                    Text("Find Paper").font(.system(size: 18, weight: .semibold, design: .serif)).fixedSize()
                }
            }
            Spacer(minLength: 0)
            HStack(spacing: 3) {
                pageButton("查找", icon: "magnifyingglass", target: .discover)
                    .keyboardShortcut("f", modifiers: .command)
                pageButton("批量检索", icon: "text.badge.plus", target: .bulk)
                pageButton("任务队列", icon: "tray.full", target: .queue)
                pageButton("修复中心", icon: "wrench.and.screwdriver", target: .repair)
            }
            .labelStyle(NavigationLabel(compact: compact))
            .padding(3)
            .background(colors.recess, in: RoundedRectangle(cornerRadius: 10))
            Spacer(minLength: 0)
            Button { model.reload() } label: {
                HStack(spacing: 6) {
                    Circle().fill(model.serverID.isEmpty ? colors.warning : colors.good)
                        .frame(width: 6, height: 6).accessibilityHidden(true)
                    Text(compact ? "Zotero" : model.readOnlyLibrary ? "Zotero 只读" : model.serverID.isEmpty ? "连接 Zotero" : "Zotero 已连接")
                    if !compact { Image(systemName: "arrow.clockwise").font(.system(size: 10)) }
                }
            }
            .buttonStyle(DeskButton(kind: .quiet))
            .disabled(model.working)
            .accessibilityLabel(model.serverID.isEmpty ? "连接 Zotero" : "Zotero 已连接，刷新分类")
            .help("刷新 Zotero 分类")
        }
        .padding(.horizontal, compact ? 14 : 24)
        .padding(.vertical, 10)
        .background(colors.surface)
    }

    private struct NavigationLabel: LabelStyle {
        let compact: Bool
        func makeBody(configuration: Configuration) -> some View {
            HStack(spacing: 5) {
                configuration.icon
                if !compact { configuration.title }
            }
        }
    }

    private func pageButton(_ title: String, icon: String, target: DeskPage) -> some View {
        let selected = target == page
        return Button {
            let alreadyOnPage = page == target
            page = target
            if target == .discover && alreadyOnPage { searchFocused = true }
        } label: {
            HStack(spacing: 6) {
                Label(title, systemImage: icon)
                if target == .queue && unfinished > 0 {
                    Text(unfinished.formatted())
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(colors.accentSoft, in: Capsule())
                        .foregroundStyle(colors.accent)
                }
            }
            .font(.system(size: 12, weight: selected ? .semibold : .medium))
            .foregroundStyle(selected ? colors.ink : colors.muted)
            .fixedSize()
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(selected ? colors.surface : Color.clear, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(title).accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func discovery(compact: Bool, short: Bool) -> some View {
        VStack(spacing: short ? 7 : 13) {
            searchForm(compact: compact, short: short)
            candidatePanel(short: short)
            if model.referenceOnlyResults {
                Label(model.matching.first?.restriction ?? SourcePolicy.reviewNotice, systemImage: "info.circle")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            } else if !model.matching.isEmpty {
                archiveBar(compact: compact)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func searchForm(compact: Bool, short: Bool) -> some View {
        VStack(alignment: .leading, spacing: short ? 5 : compact ? 9 : 12) {
            if !short {
                HStack(alignment: .center) {
                    Text("查找论文").font(.system(size: compact ? 24 : 30, weight: .semibold, design: .serif))
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    if model.batchActive {
                        Label("后台处理中", systemImage: "tray.full").foregroundStyle(colors.good)
                            .font(.caption)
                    }
                }
            }
            HStack(spacing: 8) {
                HStack(spacing: 9) {
                    Image(systemName: "magnifyingglass").foregroundStyle(colors.muted)
                        .accessibilityHidden(true)
                    SearchInput(prompt: "论文标题、DOI 或链接", text: $model.query)
                        .font(.system(size: 14))
                        .focused($searchFocused)
                        .onSubmit { if canSearch { model.search() } }
                    if !model.query.isEmpty {
                        Button { model.query = ""; searchFocused = true } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(colors.muted)
                        }
                        .buttonStyle(.borderless)
                        .help("清空查找")
                        .accessibilityLabel("清空查找")
                    }
                }
                .padding(.horizontal, 12)
                .disabled(model.searchRunning)
                .frame(height: 38)
                .background(colors.surface, in: RoundedRectangle(cornerRadius: 9))
                .overlay {
                    RoundedRectangle(cornerRadius: 9).strokeBorder(searchFocused ? colors.accent : colors.border)
                }
                if model.searchRunning {
                    Button("停止查找") { model.cancelLookup() }
                        .buttonStyle(DeskButton(kind: .secondary))
                } else {
                    Button("查找") { model.search() }
                        .buttonStyle(DeskButton(kind: .primary))
                        .disabled(!canSearch)
                }
            }
            HStack(spacing: 6) {
                if model.searchSource == .cnki {
                    Button { model.openInstitution(.cnki) } label: {
                        Label("知网机构入口", systemImage: "building.columns")
                    }
                    .buttonStyle(DeskButton(kind: .quiet))
                } else {
                    Button {
                        showHints.toggle()
                    } label: {
                        Label("会议和年份", systemImage: "line.3.horizontal.decrease")
                    }
                    .buttonStyle(DeskButton(kind: .quiet))
                    .accessibilityValue(showHints ? "已展开" : "已折叠")
                }
                Spacer(minLength: 1)
                if let pdf = model.localPDF {
                    Text(model.localPDFDisplayName ?? pdf.lastPathComponent)
                        .font(.caption)
                        .foregroundStyle(colors.muted)
                        .lineLimit(1).truncationMode(.middle)
                        .help(pdf.path)
                    Button { model.localPDF = nil } label: { Image(systemName: "xmark.circle") }
                        .buttonStyle(DeskButton(kind: .quiet)).accessibilityLabel("移除本地 PDF")
                }
                Button { model.choosePDF() } label: {
                    Label(model.localPDF == nil ? "选择本地 PDF" : "更换 PDF", systemImage: "paperclip")
                }
                .buttonStyle(DeskButton(kind: .quiet))
                .disabled(model.checked.count > 1 || model.referenceOnlyResults)
                .fixedSize()
            }
            if showHints && model.searchSource != .cnki {
                HStack(spacing: 10) {
                    TextField("会议提示（可选）", text: $model.venue)
                    TextField("年份提示（可选）", text: $model.year).frame(maxWidth: 148)
                }
                .textFieldStyle(.roundedBorder)
                .controlSize(short ? .regular : .large)
                .disabled(model.searchRunning)
                .onSubmit { if canSearch { model.search() } }
            }
        }
        .disabled(model.institutionBrowser != nil || model.cancelling)
    }

    private func candidatePanel(short: Bool) -> some View {
        let hints = library.current == LibraryProbe.Target(model) ? library.hints : [:]
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("候选论文")
                    .font(.system(size: 15, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                if !model.matching.isEmpty {
                    Text(model.matching.count.formatted())
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(colors.muted)
                }
                Spacer()
                Picker("检索网站", selection: $model.searchSource) {
                    ForEach(PaperSearchSource.allCases) { source in
                        Text(source.label).tag(source)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(width: 175)
                .accessibilityLabel("检索网站")
                .help("选择检索网站")
                .disabled(model.searchRunning || model.institutionBrowser != nil)
            }
            .padding(.horizontal, 15)
            .padding(.vertical, short ? 5 : 12)
            if !model.matching.isEmpty && (model.searchRunning || !model.searchNote.isEmpty) {
                HStack(spacing: 7) {
                    if model.searchRunning { ProgressView().controlSize(.small) }
                    else { Image(systemName: "info.circle") }
                    Text(model.searchRunning && model.canEnqueue ? "可先入队，来源核对完成后执行" : model.searchNote)
                        .font(.caption).lineLimit(2).help(model.searchNote)
                    Spacer()
                }
                .foregroundStyle(colors.muted)
                .padding(.horizontal, 15).padding(.bottom, 8)
            }
            Divider().overlay(colors.border)
            if model.matching.isEmpty {
                candidateFeedback
            } else {
                ScrollView {
                    LazyVStack(spacing: 3) {
                        ForEach(model.matching) { paper in
                            CandidateRow(paper: paper, checked: model.checked.contains(paper.id), compact: short,
                                         hint: hints[paper.id],
                                         revision: model.canLookup ? { model.loadRevision($0, for: paper) } : nil,
                                         choose: { model.selectVersion($0, of: paper) },
                                         action: { model.toggle(paper) })
                        }
                    }
                    .padding(6)
                }
                .accessibilityLabel("候选论文列表")
                .id(model.query)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .modifier(PaperSurface())
    }

    @ViewBuilder
    private var candidateFeedback: some View {
        switch model.searchStatus {
        case .searching:
            ProgressView("正在查找论文…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .empty(let warning):
            DeskEmptyState(title: "未找到匹配论文", icon: "doc.text.magnifyingglass",
                           detail: warning.isEmpty ? "试试缩短标题、切换检索来源，或输入论文 DOI。"
                               : "可用来源未找到匹配论文。\n\(warning)")
        case .failed(let message):
            DeskEmptyState(title: "搜索失败", icon: "exclamationmark.triangle",
                           detail: message, retry: { model.search() })
                .disabled(!canSearch)
        case .cancelled:
            DeskEmptyState(title: "已取消查找", icon: "doc.text.magnifyingglass")
        case .idle, .results:
            DeskEmptyState(title: model.searchSource == .cnki ? "在应用内查找知网论文并核对题名" : "查找结果将在这里显示",
                           icon: "doc.text.magnifyingglass")
        }
    }

    private func archiveBar(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Zotero 归档", systemImage: "tray.and.arrow.down")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                if !model.checked.isEmpty {
                    Text("已选 \(model.checked.count) 篇")
                        .font(.system(size: 11, weight: .medium)).foregroundStyle(colors.accent)
                }
            }
            if let paper = model.selected {
                HStack(spacing: 8) {
                    TextField("入库题名", text: $model.paperTitle, axis: .horizontal)
                        .lineLimit(1)
                        .textFieldStyle(.roundedBorder)
                        .help("编辑入库题名")
                    if let tag = paper.conferenceTag, !tag.isEmpty {
                        Text(tag)
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(colors.good)
                            .lineLimit(1)
                            .help(paper.venueSource ?? "发表记录")
                    }
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    archivePickers
                    Spacer(minLength: 4)
                    archiveActions
                }
                VStack(alignment: .leading, spacing: 7) {
                    archivePickers
                    HStack {
                        Spacer(minLength: 0)
                        archiveActions
                    }
                }
            }
        }
        .padding(compact ? 10 : 13)
        .modifier(PaperSurface())
        .disabled(model.institutionBrowser != nil || model.cancelling)
    }

    private var archivePickers: some View {
        HStack(spacing: 8) {
            Picker("分类", selection: $model.target) {
                Text("选择分类").tag("")
                ForEach(model.collections) { Text($0.name).tag($0.id) }
            }
            .labelsHidden().frame(maxWidth: 198).accessibilityLabel("Zotero 分类")
            .help(model.collections.first { $0.id == model.target }?.name ?? "选择 Zotero 分类")
            if let path = model.collections.first(where: { $0.id == model.target })?.name {
                Button { showCollectionPath.toggle() } label: { Image(systemName: "info.circle") }
                    .buttonStyle(.plain).accessibilityLabel("查看完整分类路径")
                    .popover(isPresented: $showCollectionPath) {
                        Text(path).textSelection(.enabled).frame(maxWidth: 320, alignment: .leading).padding()
                    }
            }
            outputPicker($model.mode)
                .labelsHidden().frame(maxWidth: 156).accessibilityLabel("译文类型")
        }
        .frame(maxWidth: 362)
    }

    private var archiveActions: some View {
        HStack(spacing: 6) {
            if model.checked.count == 1 && (model.selected?.institution != .cnki ||
                                           model.localPDF != nil || model.selected?.hasDirectLocator == true) {
                Button("立即处理") { Task { await model.importPaper() } }
                    .buttonStyle(DeskButton(kind: .quiet)).disabled(!model.canImport)
                    .help(model.mode == "none" ? "立即下载并入库" : "立即下载、入库并翻译")
            }
            Button {
                if filter == .finished || filter == .action { filter = .all }
                queueQuery = ""
                Task { await model.enqueue() }
            } label: {
                Label(model.savingQueue ? "保存中…" : model.searchRunning ? "先加入队列" : "加入队列", systemImage: "plus")
            }
            .buttonStyle(DeskButton(kind: .primary))
            .disabled(!model.canEnqueue)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func queuePanel(inSidebar: Bool) -> some View {
        QueuePanel(model: model, filter: $filter, query: $queueQuery, inSidebar: inSidebar,
                   onDiscover: { page = .discover }, onEdit: { editingJob = $0 })
    }

    private func statusBar(compact: Bool) -> some View {
        let active = model.batchActive ? model.runningJob : nil
        let message = model.batchActive && !model.pauseRequested && !model.cancelling ? active?.message ?? model.stage :
            model.savingQueue ? "正在保存任务…" : model.clearingQueue ? "正在移除任务…" : model.stage
        return HStack(spacing: 8) {
            if model.working {
                ProgressView().controlSize(.small).frame(width: 14, height: 14)
            } else {
                let success = model.outcome == "done"
                let problem = model.outcome == "error" || model.outcome == "missing"
                Image(systemName: success ? "checkmark.circle" : problem ? "exclamationmark.circle" : "info.circle")
                    .foregroundStyle(success ? colors.good : problem ? colors.bad : colors.muted)
                    .accessibilityHidden(true)
            }
            ActivityText(activity: model.activity, jobID: model.batchActive && !model.pauseRequested && !model.cancelling ? active?.id : nil,
                         fallback: message).font(.system(size: 11)).foregroundStyle(colors.muted)
                .lineLimit(compact ? 2 : 1).help(message)
                .layoutPriority(1)
            Spacer(minLength: 0)
            if !model.tag.isEmpty && !compact {
                Text(model.tag).font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(colors.good).fixedSize()
            }
            if let path = model.diagnosticURL {
                Button { NSWorkspace.shared.open(path) } label: {
                    if compact { Image(systemName: "doc.text") } else { Text("翻译诊断") }
                }
                .buttonStyle(DeskButton(kind: .quiet)).help("查看翻译诊断").accessibilityLabel("查看翻译诊断")
            }
            if !model.zoteroKey.isEmpty {
                Button { model.openZotero() } label: {
                    if compact { Image(systemName: "arrow.up.right.square") } else { Text("Zotero 条目") }
                }
                .buttonStyle(DeskButton(kind: .quiet)).help("查看 Zotero 条目").accessibilityLabel("查看 Zotero 条目")
            }
            if ((model.primaryBusy || model.searchRunning) && !model.batchActive) || model.institutionBrowser?.request.searchesCNKI == true {
                Button("取消") { model.cancel() }.buttonStyle(DeskButton(kind: .quiet))
            }
        }
        .padding(.horizontal, compact ? 14 : 24)
        .frame(minHeight: 38)
        .background(colors.surface)
    }
}

private struct PDFPreview: NSViewRepresentable {
    let file: URL

    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.document = PDFDocument(url: file)
        return view
    }

    func updateNSView(_ view: PDFView, context: Context) {}
}

private struct ActivityText: View {
    @ObservedObject var activity: QueueActivity
    let jobID: UUID?
    let fallback: String
    var body: some View {
        if let job = activity.active, job.id == jobID {
            Text(job.message + (job.progress.map { " · \($0)%" } ?? ""))
        } else { Text(fallback) }
    }
}
