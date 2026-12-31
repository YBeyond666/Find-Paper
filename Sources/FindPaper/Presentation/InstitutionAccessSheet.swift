import AppKit
import SwiftUI
import WebKit

struct InstitutionAccessSheet: View {
    @ObservedObject var browser: InstitutionBrowser
    let close: () -> Void
    let deferJob: () -> Void

    var body: some View {
        let request = browser.request
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Text(request.searchesCNKI ? "中国知网 · 检索" : request.provider.name + " · 网页访问").font(.headline)
                    Spacer()
                    if request.jobID != nil {
                        if browser.awaitingLogin {
                            Button("认证后继续", action: browser.resumeAfterLogin)
                                .disabled(browser.downloading)
                        }
                        Button("暂缓本篇", action: deferJob)
                    }
                    Button(request.jobID == nil ? "关闭" : "暂停队列", action: close)
                }
                if !request.title.isEmpty {
                    Text(request.title).font(.caption).lineLimit(2)
                }
                HStack(spacing: 8) {
                    Button { browser.webView.goBack() } label: { Image(systemName: "chevron.left") }
                        .accessibilityLabel("返回上一页")
                    Button(request.provider == .acm ? "ACM 首页" : "机构入口") { browser.open(request.entry) }
                    if let page = request.articleURL ?? request.paperPage {
                        Button(request.searchesCNKI ? "返回检索" : "论文页面") { browser.open(page) }
                    }
                    Text(browser.site).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                    Menu("浏览器打开") {
                        Button(request.provider == .acm ? "ACM 首页" : "机构入口") { NSWorkspace.shared.open(request.entry) }
                        if let page = request.articleURL ?? request.paperPage {
                            Button(request.searchesCNKI ? "知网检索" : "论文页面") { NSWorkspace.shared.open(page) }
                        }
                    }
                    .fixedSize()
                }
            }
            .padding(12)
            Divider()
            EmbeddedInstitutionPage(webView: browser.webView)
            Divider()
            VStack(alignment: .leading, spacing: 7) {
                if let progress = browser.progress { ProgressView(value: progress) }
                else if browser.downloading { ProgressView().controlSize(.small) }
                HStack {
                    Text(browser.message).font(.caption).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    if browser.pendingPDF != nil {
                        Button("重新选择") { browser.discardPDF() }
                        Button("使用此 PDF") { browser.confirmPDF() }.buttonStyle(.borderedProminent)
                    }
                }
            }
            .padding(12)
        }
        .frame(minWidth: 680, idealWidth: 880, minHeight: 490, idealHeight: 670)
        .interactiveDismissDisabled()
    }
}

private struct EmbeddedInstitutionPage: NSViewRepresentable {
    let webView: WKWebView
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ container: NSView, context: Context) {
        guard webView.superview !== container else { return }
        webView.removeFromSuperview()
        webView.frame = container.bounds
        webView.autoresizingMask = [.width, .height]
        container.addSubview(webView)
    }
}
