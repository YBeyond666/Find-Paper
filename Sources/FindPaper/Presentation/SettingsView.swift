import AppKit
import SwiftUI

struct FindPaperSettings: View {
    @ObservedObject var model: Workspace
    @State private var endpoint = ""
    @State private var institution: InstitutionProvider = .cnki
    @State private var institutionEntry = ""
    @State private var ieeeTemplate = ""
    @State private var openAlexKey = ""
    @State private var keyStatus = ""
    @State private var keySaved = false
    @State private var pdf2zhPath = ""

    private var colors: DeskColors { DeskColors() }
    private var validAddress: String? { Workspace.normalizeZoteroEndpoint(endpoint) }
    private var report: ZoteroConnectionReport? {
        guard let result = model.connectionReport, result.endpoint == validAddress else { return nil }
        return result
    }

    var body: some View {
        TabView {
            appearancePane
                .tabItem { Label("外观", systemImage: "circle.lefthalf.filled") }
            zoteroPane
                .tabItem { Label("Zotero 连接", systemImage: "link") }
            pdf2zhPane
                .tabItem { Label("PDF2zh", systemImage: "doc.text") }
            sourcesPane
                .tabItem { Label("学术来源", systemImage: "books.vertical") }
        }
        .frame(width: 508, height: 399)
        .tint(colors.accent)
        .onAppear {
            endpoint = model.zoteroEndpoint
            institutionEntry = model.entry(for: institution)
            ieeeTemplate = model.ieeeDirectTemplate
            pdf2zhPath = model.pdf2zhDirectory
        }
        .onChange(of: model.zoteroEndpoint) { endpoint = $0 }
    }

    private var pdf2zhPane: some View {
        let directory = PDF2zhDirectory.resolve(pdf2zhPath)
        let report = model.pdf2zhEnvironmentReport
        return VStack(alignment: .leading, spacing: 12) {
            Text("PDF2zh 翻译环境")
                .font(.system(size: 20, weight: .semibold, design: .serif))
                .accessibilityAddTraits(.isHeader)
            Text("服务目录").font(.system(size: 12, weight: .semibold))
            HStack {
                TextField("~/zotero-pdf2zh/server", text: $pdf2zhPath)
                    .font(.system(size: 13, design: .monospaced))
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("PDF2zh 服务目录")
                Button("选择文件夹…") { choosePDF2zhDirectory(startingAt: directory) }
                    .buttonStyle(DeskButton(kind: .secondary))
            }
            Text("支持填写绝对路径、以 ~/ 开头的路径，或选择包含 server.py 的文件夹。")
                .font(.caption).foregroundStyle(colors.muted).fixedSize(horizontal: false, vertical: true)
            if let report, report.directory == directory?.path {
                HStack(alignment: .top, spacing: 8) {
                    if report.state == .checking {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: report.state == .ready ? "checkmark.circle" : "exclamationmark.circle")
                            .accessibilityHidden(true)
                    }
                    ScrollView {
                        Text(report.message).frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                }
                .font(.caption)
                .foregroundStyle(report.state == .ready ? colors.good : report.state == .incomplete ? colors.bad : report.state == .warning ? colors.warning : colors.muted)
            } else {
                if model.pdf2zhDirectory.isEmpty {
                    Text("暂未发现已有安装。你可以先检索论文并选择「仅原文」入库。")
                        .font(.caption).foregroundStyle(colors.muted)
                }
                Spacer(minLength: 0)
            }
            HStack {
                Button("恢复自动识别") {
                    model.detectPDF2zhDirectory()
                    pdf2zhPath = model.pdf2zhDirectory
                }
                .buttonStyle(DeskButton(kind: .quiet))
                Spacer()
                Button("检测环境") {
                    if let directory { model.checkPDF2zh(directory) }
                }
                .buttonStyle(DeskButton(kind: .secondary))
                .disabled(directory == nil)
                Button("保存目录") {
                    if let directory {
                        model.savePDF2zhDirectory(directory)
                        pdf2zhPath = directory.path
                    }
                }
                .buttonStyle(DeskButton(kind: .primary))
                .disabled(directory == nil || directory?.path == model.pdf2zhDirectory)
            }
            .disabled(model.working)
        }
        .padding(19)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func choosePDF2zhDirectory(startingAt directory: URL?) {
        let picker = NSOpenPanel()
        picker.title = "选择 PDF2zh 服务目录"
        picker.canChooseDirectories = true
        picker.canChooseFiles = false
        picker.directoryURL = directory
        if picker.runModal() == .OK, let selected = picker.url {
            pdf2zhPath = PDF2zhDirectory.resolve(selected.path)?.path ?? selected.path
        }
    }

    private var sourcesPane: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("机构访问").font(.system(size: 17, weight: .semibold))
                Spacer()
                Picker("数据库", selection: $institution) {
                    ForEach([InstitutionProvider.cnki, .ieee]) { provider in Text(provider.name).tag(provider) }
                }
                .labelsHidden()
                .frame(width: 155)
                .onChange(of: institution) { institutionEntry = model.entry(for: $0) }
            }
            HStack(spacing: 7) {
                TextField(institution.defaultEntry, text: $institutionEntry)
                    .textFieldStyle(.roundedBorder).accessibilityLabel("机构入口地址")
                Button("保存") { model.saveInstitutionEntry(institutionEntry, for: institution) }
                    .buttonStyle(DeskButton(kind: .primary))
                    .disabled(Workspace.secureEntry(institutionEntry) == nil || institutionEntry == model.entry(for: institution))
            }
            Text("可填写学校的 CARSI、WebVPN 或图书馆代理链接。校园网或系统 VPN 已连接时，可以直接在队列尝试下载。")
                .font(.caption).foregroundStyle(colors.muted).fixedSize(horizontal: false, vertical: true)
            if Workspace.secureEntry(institutionEntry) == nil {
                Text("请填写学校提供的 HTTPS 入口，地址中不要包含账号或密码。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Button("使用默认入口") {
                institutionEntry = institution.defaultEntry
                model.saveInstitutionEntry(institutionEntry, for: institution)
            }
                .buttonStyle(DeskButton(kind: .quiet))
                .disabled(institutionEntry == institution.defaultEntry && model.entry(for: institution) == institution.defaultEntry)
            if institution == .ieee {
                Text("IEEE 论文直达入口").font(.system(size: 15, weight: .semibold))
                HStack(spacing: 7) {
                    TextField("https://图书馆代理/login?url={url}", text: $ieeeTemplate)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("IEEE 论文直达入口")
                    Button("保存") {
                        model.saveIEEEDirectTemplate(ieeeTemplate)
                        ieeeTemplate = model.ieeeDirectTemplate
                    }
                        .buttonStyle(DeskButton(kind: .primary))
                        .disabled(ieeeTemplate == model.ieeeDirectTemplate ||
                                  (!ieeeTemplate.isEmpty && !IEEEInstitutionTarget.isValidTemplate(ieeeTemplate)))
                }
                Text("用 {url} 代替论文地址，或用 {articleNumber} 代替 IEEE 文档号。留空时，队列从 IEEE 官方论文页开始。")
                    .font(.caption).foregroundStyle(colors.muted).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            Text("OpenAlex API Key").font(.system(size: 17, weight: .semibold))
            HStack(spacing: 7) {
                SecureField("可选，输入新密钥", text: $openAlexKey)
                    .textFieldStyle(.roundedBorder)
                Button("保存") { updateOpenAlexKey(openAlexKey) }
                    .buttonStyle(DeskButton(kind: .primary))
                    .disabled(openAlexKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("删除密钥") { updateOpenAlexKey("") }
                    .buttonStyle(DeskButton(kind: .quiet))
            }
            Text(keyStatus.isEmpty ? "密钥保存在本机钥匙串。未配置时使用 OpenAlex 的匿名查询额度。" : keyStatus)
                .font(.caption).foregroundStyle(keyStatus.isEmpty ? colors.muted : keySaved ? colors.good : colors.bad)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(19)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .foregroundStyle(colors.ink)
        .background(colors.canvas)
    }

    private func updateOpenAlexKey(_ value: String) {
        keySaved = OpenAlexCredentials.saveOpenAlexKey(value)
        keyStatus = keySaved ? (value.isEmpty ? "已删除存储的密钥。" : "已保存到钥匙串。") : "无法更新钥匙串。请核对密钥和钥匙串权限。"
        if keySaved { openAlexKey = "" }
    }

    private var appearancePane: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("窗口外观")
                .font(.system(size: 20, weight: .semibold, design: .serif))
                .accessibilityAddTraits(.isHeader)
            HStack(spacing: 10) {
                ForEach(FindPaperAppearance.allCases) { option in
                    appearanceOption(option)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(19)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .foregroundStyle(colors.ink)
        .background(colors.canvas)
    }

    private func appearanceOption(_ option: FindPaperAppearance) -> some View {
        let selected = option == model.appearance
        return Button { model.appearance = option } label: {
            VStack(spacing: 9) {
                appearancePreview(option)
                Text(option.title).font(.system(size: 12, weight: selected ? .semibold : .medium))
                    .foregroundStyle(selected ? colors.accent : colors.ink)
            }
            .padding(9)
            .frame(maxWidth: .infinity)
            .background(colors.surface, in: RoundedRectangle(cornerRadius: 10))
            .overlay {
                RoundedRectangle(cornerRadius: 10).strokeBorder(selected ? colors.accent : colors.border,
                                                                 lineWidth: selected ? 1.5 : 1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func appearancePreview(_ option: FindPaperAppearance) -> some View {
        HStack(spacing: 0) {
            if option != .dark { sampleWindow(DeskColors(dark: false)) }
            if option != .light { sampleWindow(DeskColors(dark: true)) }
        }
        .frame(height: 57)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(colors.border) }
        .accessibilityHidden(true)
    }

    private func sampleWindow(_ palette: DeskColors) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            RoundedRectangle(cornerRadius: 2).fill(palette.accent).frame(width: 19, height: 4)
            RoundedRectangle(cornerRadius: 2).fill(palette.border).frame(height: 4)
            RoundedRectangle(cornerRadius: 2).fill(palette.border).frame(height: 4)
        }
        .padding(9)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.canvas)
    }

    private var zoteroPane: some View {
        VStack(alignment: .leading, spacing: 11) {
            Text("本地 Zotero 连接")
                .font(.system(size: 20, weight: .semibold, design: .serif))
                .accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 5) {
                Text("本机 API 地址").font(.system(size: 12, weight: .semibold))
                HStack {
                    TextField(Workspace.defaultZoteroEndpoint, text: $endpoint)
                        .font(.system(size: 13, design: .monospaced))
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("Zotero 本机 API 地址")
                    Button("恢复默认") { endpoint = Workspace.defaultZoteroEndpoint }
                        .buttonStyle(DeskButton(kind: .quiet))
                        .disabled(endpoint == Workspace.defaultZoteroEndpoint)
                }
            }
            if validAddress == nil {
                Text("请输入本机 HTTP 地址，例如 http://127.0.0.1:23119。")
                    .font(.caption).foregroundStyle(colors.bad)
            } else if let report {
                connectionStatus(report)
            } else {
                Text("当前使用 \(model.zoteroEndpoint)")
                    .font(.caption).foregroundStyle(colors.muted)
            }
            Text("在 Zotero 的「设置 → 高级」中允许本机应用通信。首次入库时，Zotero 会请求写入授权。")
                .font(.caption).foregroundStyle(colors.muted)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            HStack(spacing: 8) {
                Spacer()
                Button("测试连接") { model.checkZotero(endpoint) }
                    .buttonStyle(DeskButton(kind: .secondary))
                    .disabled(model.working || validAddress == nil)
                Button("保存并连接") { model.applyZotero(endpoint) }
                    .buttonStyle(DeskButton(kind: .primary))
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.working || validAddress == nil)
            }
        }
        .padding(19)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .foregroundStyle(colors.ink)
        .background(colors.canvas)
    }

    private func connectionStatus(_ report: ZoteroConnectionReport) -> some View {
        HStack(alignment: .top, spacing: 6) {
            if report.state == .checking {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: report.state == .ready ? "checkmark.circle" : "exclamationmark.circle")
                    .accessibilityHidden(true)
            }
            Text(report.message).fixedSize(horizontal: false, vertical: true)
        }
        .font(.caption)
        .foregroundStyle(report.state == .ready ? colors.good : (report.state == .failed || report.state == .denied) ? colors.bad : report.state == .readOnly ? colors.warning : colors.muted)
    }
}
