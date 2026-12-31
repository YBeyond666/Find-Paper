import SwiftUI

struct CandidateRow: View {
    let paper: Paper
    let checked: Bool
    var compact = false
    var hint: LibraryHint? = nil
    @State private var showDOI = false
    let revision: ((String) -> Void)?
    let choose: (Paper) -> Void
    let action: () -> Void
    @State private var hovering = false
    private var colors: DeskColors { DeskColors() }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 4 : 7) {
            Button(action: action) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: paper.isReferenceOnly ? "book.closed" : checked ? "checkmark.square.fill" : "square")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(checked ? colors.accent : colors.muted)
                        .padding(.top, 1).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(paper.title).font(.system(size: 14, weight: .semibold))
                            .fixedSize(horizontal: false, vertical: true)
                        if !paper.subtitle.isEmpty {
                            Text(paper.subtitle).font(.system(size: 11.5)).foregroundStyle(colors.muted)
                                .lineLimit(2).help(paper.subtitle)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(paper.isReferenceOnly)
            .accessibilityAddTraits(checked ? .isSelected : [])
            HStack(spacing: 8) {
                if !paper.isReferenceOnly && (paper.choices.count > 1 || !paper.olderRevisions.isEmpty) {
                    Menu {
                        ForEach(paper.choices) { version in
                            Button { choose(version) } label: {
                                if version.id == paper.id {
                                    Label(version.versionDescription, systemImage: "checkmark")
                                } else {
                                    Text(version.versionDescription)
                                }
                            }
                            .disabled(version.isReferenceOnly)
                        }
                        if !paper.olderRevisions.isEmpty {
                            Divider()
                            Menu("查找早期 arXiv 版本") {
                                ForEach(paper.olderRevisions, id: \.self) { identifier in
                                    Button(identifier) { revision?(identifier) }
                                }
                            }.disabled(revision == nil)
                        }
                    } label: {
                        Label(paper.choices.count > 1 ? "\(paper.editionLabel) · \(paper.choices.count) 个选项" :
                                paper.editionLabel, systemImage: "doc.on.doc")
                    }
                    .menuStyle(.borderlessButton).fixedSize()
                    .foregroundStyle(colors.accent)
                    .accessibilityLabel("选择论文版本及来源")
                } else {
                    Text(paper.editionLabel).foregroundStyle(paper.withdrawn == true ? colors.bad : colors.muted)
                }
                Label(paper.pdfs.isEmpty ? "待查全文" : "有 PDF 链接",
                      systemImage: paper.pdfs.isEmpty ? "doc.text.magnifyingglass" : "doc.richtext")
                    .lineLimit(1).foregroundStyle(colors.muted)
                    .help("来源 · " + paper.origin + "。实际可用性以下载校验为准。")
                Spacer(minLength: 0)
                if checked && compact && !paper.doi.isEmpty {
                    Button("DOI") { showDOI.toggle() }
                        .buttonStyle(.plain).foregroundStyle(colors.accent)
                        .help(paper.doi)
                        .popover(isPresented: $showDOI) {
                            Text(paper.doi).font(.body.monospaced()).textSelection(.enabled)
                                .frame(maxWidth: 310).padding()
                        }
                }
                if let tag = paper.conferenceTag, !tag.isEmpty {
                    Text(tag).foregroundStyle(colors.good).fontWeight(.medium).help(paper.venueSource ?? "")
                }
            }
            .font(.system(size: 11)).padding(.leading, 25)
            if let hint {
                Group {
                    if let key = hint.itemKey {
                        Button { Workspace.openZotero(key) } label: {
                            Label(hint.title, systemImage: "arrow.up.right.square")
                        }
                        .buttonStyle(.plain).foregroundStyle(colors.good)
                    } else {
                        Text(hint.title).foregroundStyle(hint.state == .review ? colors.warning : colors.muted)
                    }
                }
                .font(.caption).padding(.leading, 25)
                .help("仅参考 Zotero 条目和附件元数据，未读取文件。未匹配仍可能已入库。入库时会再次核对。")
            }
            if !paper.isReferenceOnly && paper.choices.contains(where: { $0.withdrawn == true }) {
                Label("另有已撤回预印本，不参与下载", systemImage: "exclamationmark.triangle")
                    .font(.caption2).foregroundStyle(colors.warning).padding(.leading, 25)
            }
            if checked && !compact && !paper.doi.isEmpty {
                Text(paper.doi).textSelection(.enabled)
                    .font(.system(size: 10.5, design: .monospaced)).foregroundStyle(colors.muted)
                    .lineLimit(1).truncationMode(.middle).help(paper.doi).padding(.leading, 25)
            }
        }
        .padding(.horizontal, 11).padding(.vertical, compact ? 6 : 11)
        .background(checked ? colors.accentSoft : hovering ? colors.recess : Color.clear,
                    in: RoundedRectangle(cornerRadius: 9))
        .overlay(alignment: .leading) {
            if checked { Capsule().fill(colors.accent).frame(width: 3).padding(.vertical, 10) }
        }
        .onHover { hovering = $0 }
    }
}
