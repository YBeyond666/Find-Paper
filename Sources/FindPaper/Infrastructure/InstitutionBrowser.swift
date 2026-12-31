import AppKit
import Combine
import WebKit

@MainActor
final class InstitutionBrowser: NSObject, ObservableObject, Identifiable, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
    enum Event {
        case progress(String)
        case needsUser(String, QueueReason)
        case failed(String, QueueReason)
        case searchResults([Paper])
    }

    nonisolated let id: UUID
    let request: InstitutionAccessRequest
    let webView: WKWebView
    private let accept: (URL) async -> Bool
    private let report: (Event) -> Void
    @Published private(set) var message = ""
    @Published private(set) var site = ""
    @Published private(set) var progress: Double?
    @Published private(set) var pendingPDF: URL?
    @Published private(set) var downloading = false

    private var download: WKDownload?
    private var observation: NSKeyValueObservation?
    private var directory: URL?
    private var destination: URL?
    private var popups: [WKWebView: NSWindow] = [:]
    private var started = false
    private var closed = false
    private var inspection: Task<Void, Never>?
    private var validation: Task<Void, Never>?
    private var pageTimeout: Task<Void, Never>?
    private var linkAttempts: [URL: Int] = [:]
    @Published private(set) var awaitingLogin = false
    private var needsAuthentication: Bool {
        get { awaitingLogin }
        set { awaitingLogin = newValue }
    }
    private var watchdog: Task<Void, Never>?
    private var redirects = 0
    private var returnedAfterLogin = false
    private var blockedPage: URL?

    init(request: InstitutionAccessRequest, report: @escaping (Event) -> Void,
         accept: @escaping (URL) async -> Bool) {
        self.id = request.id
        self.request = request
        self.accept = accept
        self.report = report
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        if #available(macOS 14, *) { config.preferences.inactiveSchedulingPolicy = .none }
        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 960, height: 680), configuration: config)
        super.init()
        connect(webView)
        message = request.acceptsDownload ? "在官方页面登录并点击 PDF。下载完成后会用当前任务入库。" : "可以在这里完成机构登录。若需下载入库，请从论文任务打开。"
    }

    private func connect(_ view: WKWebView) {
        view.navigationDelegate = self
        view.uiDelegate = self
        view.allowsBackForwardNavigationGestures = true
    }

    func start(preferEntry: Bool) {
        guard !started, !closed else { return }
        started = true
        if request.searchesCNKI, let page = request.paperPage {
            update(.progress("正在打开知网检索…"))
            open(page)
            return
        }
        let customEntry = request.entry.absoluteString != request.provider.defaultEntry
        let hasDirectTemplate = request.ieeeTarget.map { !$0.template.isEmpty } ?? false
        if let article = request.articleURL, !preferEntry || !customEntry || hasDirectTemplate {
            let message = request.provider == .acm ? "正在打开 ACM 论文页…" :
                "正在通过 \(request.provider.name) 机构会话打开目标论文…"
            update(.progress(message))
            open(article)
            return
        }
        open(customEntry ? request.entry : request.paperPage ?? request.entry)
    }

    func resumeAfterLogin() {
        guard !closed, !downloading, let target = request.articleURL ?? request.paperPage else { return }
        blockedPage = nil
        returnedAfterLogin = true
        linkAttempts.removeAll()
        needsAuthentication = false
        update(.progress("正在核对认证后的论文页面…"))
        open(target)
    }

    func open(_ url: URL) {
        guard !closed else { return }
        guard InstitutionPolicy.secure(url) else {
            update(.needsUser("仅可在安全的 HTTPS 页面进行机构访问。", .access))
            return
        }
        inspection?.cancel()
        site = url.host ?? ""
        watchPage()
        webView.load(URLRequest(url: url))
    }

    private func watchPage() {
        pageTimeout?.cancel()
        guard request.articleURL != nil || request.searchesCNKI else { return }
        pageTimeout = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            guard !Task.isCancelled, let self else { return }
            self.update(.needsUser("页面尚未完成加载。可在此查看页面或重试。", .network))
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        inspection?.cancel()
        validation?.cancel()
        pageTimeout?.cancel()
        watchdog?.cancel()
        observation = nil
        download?.cancel(nil)
        download = nil
        webView.stopLoading()
        for (view, window) in popups {
            view.stopLoading()
            window.close()
        }
        popups.removeAll()
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    func confirmPDF() {
        guard let pendingPDF, validation == nil else { return }
        validation = Task { [weak self] in
            guard let self else { return }
            defer { self.validation = nil }
            if !(await self.accept(pendingPDF)) && !self.closed {
                self.update(.needsUser("未能保存到当前任务。请检查队列或磁盘空间后重试。", .localFile))
            }
        }
    }

    func discardPDF() {
        guard let pendingPDF else { return }
        try? FileManager.default.removeItem(at: pendingPDF)
        self.pendingPDF = nil
        update(.needsUser("请选择对应论文的 PDF。", .access))
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        if webView == self.webView, !closed {
            inspection?.cancel()
            site = webView.url?.host ?? ""
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !closed, !downloading, validation == nil, pendingPDF == nil,
              let url = webView.url, url != blockedPage else { return }
        let path = url.path.lowercased()
        if request.provider == .cnki, path.hasPrefix("/verify/"), InstitutionAccessRequest.isCNKIHost(url) {
            requireAuthentication(challenge: true)
            return
        }
        let loginPage = url.host == "fsso.cnki.net" || path.contains("/login") || path.contains("/idp/")
            || path.contains("/sso/") || path.contains("/signin") || path.contains("/shibboleth")
        if request.searchesCNKI, webView == self.webView {
            if loginPage || !InstitutionAccessRequest.isCNKIHost(url) {
                requireAuthentication()
            } else {
                inspectCNKISearch(url)
            }
            return
        }
        if webView != self.webView, needsAuthentication, !returnedAfterLogin, !loginPage,
           isPublisherPage(url), let article = request.articleURL {
            returnedAfterLogin = true
            open(article)
            return
        }
        guard webView == self.webView, let article = request.articleURL else {
            if loginPage { requireAuthentication() }
            return
        }
        if loginPage || !isPublisherPage(url) {
            requireAuthentication()
            return
        }
        if let target = request.ieeeTarget, IEEEInstitutionTarget.articleNumber(url) != target.number {
            if needsAuthentication, !returnedAfterLogin, (path == "/" || path == "/xplore/home.jsp"),
               url.host == "ieeexplore.ieee.org" {
                returnedAfterLogin = true
                open(article)
            } else {
                update(.needsUser("机构入口已打开。可点击「论文页面」返回原任务。", .access))
            }
            return
        }
        inspectPublisherPage(url)
    }

    private func isPublisherPage(_ page: URL) -> Bool {
        guard page.scheme == "https", page.user == nil, page.password == nil else { return false }
        if request.provider == .acm { return InstitutionAccessRequest.isACMHost(page) }
        return request.ieeeTarget?.isPublisherPage(page) ?? InstitutionAccessRequest.isCNKIHost(page)
    }

    private func inspectCNKISearch(_ url: URL) {
        inspection?.cancel()
        inspection = Task { @MainActor [weak self] in
            for attempt in 0..<80 {
                if attempt > 0 { try? await Task.sleep(nanoseconds: attempt < 10 ? 350_000_000 : 2_000_000_000) }
                guard !Task.isCancelled, let self, !self.closed, self.webView.url == url else { return }
                guard let snapshot = try? await self.webView.evaluateJavaScript(CNKISearchPage.script) as? [String: Any],
                      !Task.isCancelled, self.webView.url == url else { continue }
                if snapshot["challenge"] as? Bool == true {
                    self.requireAuthentication(challenge: true)
                    continue
                }
                if snapshot["login"] as? Bool == true {
                    self.requireAuthentication()
                    continue
                }
                let papers = CNKISearchPage.papers(from: snapshot, page: url)
                if !papers.isEmpty || snapshot["empty"] as? Bool == true {
                    self.pageTimeout?.cancel()
                    self.report(.searchResults(papers))
                    return
                }
                if attempt == 12 {
                    self.update(.needsUser("尚未读到结果。可在知网页面执行检索，或打开目标论文详情页。", .access))
                }
            }
        }
    }

    private func requireAuthentication(challenge: Bool = false) {
        needsAuthentication = true
        let text = challenge ? "站点要求人机验证。请在当前页面完成验证，任务会继续。" :
            "需要机构认证。请在学校页面登录，认证后会继续当前任务。"
        update(.needsUser(text, .authentication))
    }

    private func update(_ event: Event) {
        guard !closed else { return }
        let text: String
        switch event {
        case let .progress(value):
            text = value
        case let .needsUser(value, _), let .failed(value, _):
            text = value
            pageTimeout?.cancel()
        case .searchResults:
            return
        }
        guard text != message else { return }
        message = text
        report(event)
    }

    private func inspectPublisherPage(_ url: URL) {
        inspection?.cancel()
        inspection = Task { @MainActor [weak self] in
            let script = """
                (() => {
                  const citation = document.querySelector('meta[name="citation_pdf_url"]')?.content;
                  const doi = document.querySelector('meta[name="citation_doi"], meta[name="DC.Identifier"]')?.content ?? '';
                  const title = document.querySelector('meta[name="citation_title"], meta[name="DC.Title"]')?.content ??
                    document.querySelector('h1')?.innerText ?? '';
                  const links = [...document.querySelectorAll('a[href]')].filter(a =>
                    [a.textContent, a.getAttribute('aria-label'), a.title].some(t =>
                      /^(pdf|download pdf|view pdf|full text pdf|pdf\\s*下载|下载\\s*pdf|pdf全文)$/i.test(t?.trim() ?? '')
                    )).map(a => a.href);
                  if (location.hostname === 'dl.acm.org') {
                    links.unshift(...[...document.querySelectorAll('a[href*="/doi/pdf/"]')].map(a => a.href));
                  }
                  if (location.pathname.toLowerCase().includes('/stamp')) {
                    links.unshift(...[...document.querySelectorAll('iframe[src], embed[src]')].map(a => a.src));
                  }
                  if (citation) links.push(new URL(citation, document.baseURI).href);
                  return { doi, title, links, signIn: Boolean(document.querySelector('input[type="password"]')) ||
                    /institutional sign in|access through your institution|机构登录|请先登录/i.test(
                    document.body?.innerText?.slice(0, 4500) ?? ''
                  ), challenge: /just a moment|verify (you are|that you are) human|checking your browser|人机验证|请完成验证|请输入验证码/i.test(
                    document.title + ' ' + (document.body?.innerText?.slice(0, 1000) ?? '')
                  ) };
                })()
                """
            // Observe the current page after authentication in case it updates without navigating.
            for attempt in 0..<120 {
                if attempt > 0 {
                    try? await Task.sleep(nanoseconds: attempt < 5 ? 650_000_000 : 2_500_000_000)
                }
                guard !Task.isCancelled, let self, !self.closed, self.webView.url == url,
                      !self.downloading, self.validation == nil, self.pendingPDF == nil else { return }
                guard let result = try? await self.webView.evaluateJavaScript(script) as? [String: Any],
                      self.webView.url == url, !Task.isCancelled else { continue }
                if result["challenge"] as? Bool == true {
                    self.requireAuthentication(challenge: true)
                    continue
                }
                guard self.blockedPage != url else { return }
                let doi = self.pageDOI(result["doi"] as? String ?? "")
                let expected = self.request.doi.isEmpty
                    ? self.request.articleURL.flatMap(InstitutionAccessRequest.acmDOI) ?? ""
                    : self.request.doi.lowercased()
                if !doi.isEmpty, !expected.isEmpty, doi != expected {
                    self.update(.needsUser("页面 DOI 与任务不符，请检查机构入口或返回论文页面。", .access))
                    return
                }
                let matchingPaper = self.request.ieeeTarget != nil ||
                    (self.request.provider == .acm && InstitutionAccessRequest.acmDOI(url) == expected) ||
                    (!doi.isEmpty && doi == expected) ||
                    self.matchesTitle(result["title"] as? String ?? "")
                let links = result["links"] as? [String] ?? []
                if matchingPaper, let link = links.compactMap({ URL(string: $0) }).compactMap({ self.pdfLink($0, from: url) })
                    .first(where: { $0 != url && self.linkAttempts[$0, default: 0] < (self.needsAuthentication ? 2 : 1) }) {
                    self.needsAuthentication = false
                    guard self.linkAttempts.count < 5 || self.linkAttempts[link] != nil else {
                        self.update(.needsUser("论文提供了多个全文入口，请在页面上选择 PDF。", .access))
                        return
                    }
                    self.linkAttempts[link, default: 0] += 1
                    self.update(.progress("已找到该篇论文的 PDF 入口，正在下载…"))
                    self.open(link)
                    return
                }
                if attempt >= 4 {
                    if result["signIn"] as? Bool == true {
                        self.requireAuthentication()
                    } else if attempt == 4 || self.needsAuthentication {
                        self.update(.needsUser("站点暂未给出可自动下载的 PDF。可在页面查看全文权限或选择 PDF。", .access))
                    }
                }
            }
        }
    }

    private func pageDOI(_ value: String) -> String {
        let doi = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: #"^(https?://(dx\.)?doi\.org/|doi:\s*)"#, with: "", options: .regularExpression)
        return doi.hasPrefix("10.") ? doi : ""
    }

    private func matchesTitle(_ title: String) -> Bool {
        func normalized(_ value: String) -> String {
            value.folding(options: [.caseInsensitive, .widthInsensitive, .diacriticInsensitive], locale: nil)
                .filter { $0.isLetter || $0.isNumber }
        }
        return !title.isEmpty && normalized(title) == normalized(request.title)
    }

    private func pdfLink(_ link: URL, from page: URL) -> URL? {
        if let target = request.ieeeTarget { return target.pdfLink(link, from: page) }
        if request.provider == .acm {
            guard let doi = InstitutionAccessRequest.acmDOI(link),
                  doi == request.articleURL.flatMap(InstitutionAccessRequest.acmDOI) else { return nil }
        }
        return isPublisherPage(link) ? link : nil
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        navigationFailed(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        navigationFailed(error)
    }

    private func navigationFailed(_ error: Error) {
        let failure = error as NSError
        if failure.code == NSURLErrorCancelled || (failure.domain == "WebKitErrorDomain" && failure.code == 102) { return }
        update(.failed("页面无法打开。可检查网络，或在浏览器中打开机构入口。", .network))
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if SourcePolicy.isOpenReview(action.request.url) {
            decisionHandler(.cancel)
            update(.failed(SourcePolicy.reviewNotice, .unavailable))
            return
        }
        guard InstitutionPolicy.permits(action.request.url, download: action.shouldPerformDownload) else {
            if action.targetFrame?.isMainFrame != false { update(.needsUser("已阻止不安全的机构跳转。请使用 HTTPS 入口。", .access)) }
            decisionHandler(.cancel)
            return
        }
        decisionHandler(action.shouldPerformDownload ? .download : .allow)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigation: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if SourcePolicy.isOpenReview(navigation.response.url) {
            decisionHandler(.cancel)
            update(.failed(SourcePolicy.reviewNotice, .unavailable))
            return
        }
        let response = navigation.response
        guard InstitutionPolicy.permits(response.url) else {
            decisionHandler(.cancel)
            if navigation.isForMainFrame { update(.needsUser("机构入口未返回安全页面，请检查 HTTPS 配置。", .access)) }
            return
        }
        if navigation.isForMainFrame, let http = response as? HTTPURLResponse {
            let challenge = ["captcha", "challenge"].contains(http.value(forHTTPHeaderField: "x-amzn-waf-action")?.lowercased() ?? "")
                || http.value(forHTTPHeaderField: "cf-mitigated")?.lowercased() == "challenge"
            if webView == self.webView { blockedPage = http.statusCode >= 400 || challenge ? response.url : nil }
            if challenge || http.statusCode >= 400 {
                decisionHandler(.allow)
                if challenge {
                    requireAuthentication(challenge: true)
                } else if [401, 403].contains(http.statusCode) {
                    needsAuthentication = true
                    let message = request.provider == .acm
                        ? "ACM 暂未允许当前访问（HTTP \(http.statusCode)）。可在 ACM 页面查看是否要求验证。"
                        : "站点拒绝访问（HTTP \(http.statusCode)）。请认证并核对学校订购范围。"
                    update(.needsUser(message, .authentication))
                } else if http.statusCode == 429 {
                    update(.failed("站点暂时限流（HTTP 429），请稍后再试。", .rateLimit))
                } else {
                    update(.failed("站点未提供此资源（HTTP \(http.statusCode)）。", .unavailable))
                }
                return
            }
        }
        let extensionName = response.suggestedFilename.map { ($0 as NSString).pathExtension.lowercased() }
        let shouldDownload = !navigation.canShowMIMEType || response.mimeType == "application/pdf" || extensionName == "pdf"
        decisionHandler(shouldDownload ? .download : .allow)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        begin(download)
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        begin(download)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard action.targetFrame == nil, !closed, InstitutionPolicy.permits(action.request.url), popups.count < 3 else { return nil }
        let popup = WKWebView(frame: .zero, configuration: configuration)
        connect(popup)
        if request.articleURL != nil {
            needsAuthentication = true
            update(.needsUser("站点打开了机构访问窗口。请在该窗口继续。", .authentication))
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 780, height: 570),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = request.provider.name + " · 机构登录"
        window.contentView = popup
        window.isReleasedWhenClosed = false
        popups[popup] = window
        window.center()
        window.makeKeyAndOrderFront(nil)
        return popup
    }

    func webViewDidClose(_ webView: WKWebView) {
        popups.removeValue(forKey: webView)?.close()
        if !closed, needsAuthentication, !returnedAfterLogin, !downloading, let target = request.articleURL {
            returnedAfterLogin = true
            open(target)
        }
    }

    private func begin(_ candidate: WKDownload) {
        guard request.acceptsDownload, !closed, download == nil, validation == nil, pendingPDF == nil else {
            candidate.cancel(nil)
            if !request.acceptsDownload { message = "请从论文任务打开，下载文件才能进入队列。" }
            return
        }
        download = candidate
        redirects = 0
        watchdog = Task { @MainActor [weak self, weak candidate] in
            var budget = TransferBudget(now: ProcessInfo.processInfo.systemUptime)
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard !Task.isCancelled, let self, let candidate, self.download == candidate else { return }
                let fileSize = self.destination.flatMap { try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize } ?? 0
                let count = max(candidate.progress.completedUnitCount, Int64(fileSize))
                if let failure = budget.check(now: ProcessInfo.processInfo.systemUptime, bytes: count,
                                              expected: candidate.progress.totalUnitCount) {
                    self.stopTransfer(candidate)
                    if failure == .size {
                        self.update(.failed("机构下载超过 100 MB，已停止。", .invalidPDF))
                    } else {
                        self.update(.failed("机构下载长时间没有响应或超过 3 分钟，已停止。", .network))
                    }
                    return
                }
            }
        }
        inspection?.cancel()
        pageTimeout?.cancel()
        candidate.delegate = self
        if let view = candidate.webView { popups[view]?.orderOut(nil) }
        downloading = true
        progress = nil
        update(.progress("正在下载机构全文…"))
        observation = candidate.progress.observe(\.fractionCompleted, options: [.new]) { [weak self] status, _ in
            let fraction = status.totalUnitCount > 0 ? status.fractionCompleted : nil
            Task { @MainActor [weak self] in
                if self?.downloading == true { self?.progress = fraction }
            }
        }
    }

    func download(_ download: WKDownload, willPerformHTTPRedirection response: HTTPURLResponse,
                  newRequest request: URLRequest, decisionHandler: @escaping (WKDownload.RedirectPolicy) -> Void) {
        guard self.download == download, !closed else { decisionHandler(.cancel); return }
        redirects += 1
        guard redirects <= 5, InstitutionPolicy.secure(request.url) else {
            decisionHandler(.cancel)
            finish()
            update(.failed("机构下载跳转过多或地址不安全，已停止。", .access))
            return
        }
        decisionHandler(.allow)
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String, completionHandler: @escaping (URL?) -> Void) {
        guard self.download == download, !closed else { completionHandler(nil); return }
        if !InstitutionPolicy.permits(response.url, download: true) {
            finish()
            completionHandler(nil)
            update(.failed(SourcePolicy.isOpenReview(response.url) ? SourcePolicy.reviewNotice : "机构下载地址不安全。", .unavailable))
            return
        }
        let ext = (suggestedFilename as NSString).pathExtension.lowercased()
        if ext == "caj" || response.expectedContentLength > InstitutionPDF.limit {
            finish()
            completionHandler(nil)
            let text = ext == "caj" ? "该入口提供的是 CAJ。请在站点选择 PDF 版本。" : "PDF 超过 100 MB。"
            update(.needsUser(text, .invalidPDF))
            return
        }
        do {
            let folder = directory ?? FileManager.default.temporaryDirectory.appendingPathComponent("FindPaper-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            directory = folder
            let file = folder.appendingPathComponent(UUID().uuidString + ".pdf")
            destination = file
            completionHandler(file)
        } catch {
            finish()
            completionHandler(nil)
            update(.failed("无法创建下载文件，请检查本机存储。", .localFile))
        }
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard self.download == download, let file = destination, !closed else { return }
        finish(keepFile: true)
        let title = request.title
        let doi = request.doi
        update(.progress("正在校验 PDF…"))
        validation = Task { @MainActor [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                Result { try InstitutionPDF.validate(file, title: title, doi: doi) }
            }.value
            guard !Task.isCancelled, let self, !self.closed else { return }
            self.validation = nil
            switch result {
            case .success(let matches):
                self.pendingPDF = file
                // The Worker checks the staged bytes and owns the single review prompt.
                self.message = matches ? "正在继续当前任务。" : "正在进一步核对论文身份…"
                self.confirmPDF()
            case .failure(let error):
                try? FileManager.default.removeItem(at: file)
                self.update(.failed(error.localizedDescription, .invalidPDF))
            }
        }
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        guard self.download == download, !closed else { return }
        finish()
        let code = (error as NSError).code
        if code == NSURLErrorTimedOut {
            update(.failed("下载超时。请检查网络后重试。", .network))
        } else {
            update(.needsUser("站点未完成下载。请检查登录状态，或通过浏览器获取后补传。", .access))
        }
    }

    private func stopTransfer(_ candidate: WKDownload) {
        candidate.cancel(nil)
        finish()
    }

    private func finish(keepFile: Bool = false) {
        watchdog?.cancel()
        watchdog = nil
        if !keepFile, let destination { try? FileManager.default.removeItem(at: destination) }
        observation = nil
        download = nil
        destination = nil
        progress = nil
        downloading = false
    }
}
