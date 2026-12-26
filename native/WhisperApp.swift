import AppKit
import CoreGraphics
import Foundation
import WebKit

final class DockPanelWindow: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

final class FirstMouseWebView: WKWebView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class AppDelegate: NSObject, NSApplicationDelegate, WKScriptMessageHandler, WKNavigationDelegate {
    private enum DockSide {
        case right
        case left
    }

    private var window: DockPanelWindow!
    private var effectView: NSVisualEffectView!
    private var webView: FirstMouseWebView!
    private var closeButton: NSButton!
    private var statusItem: NSStatusItem!
    private var pinMenuItem: NSMenuItem!
    private var isPinned = false
    private var manualHidden = false
    private var hasDockedToWeChatOnce = false
    private var isQuitting = false
    private var didBringFrontAfterLoad = false
    private var trackTimer: DispatchSourceTimer?
    private var lastFrame = NSRect.zero
    private var lastWeChatVisible = true
    private var currentDockSide: DockSide = .right
    private var pendingOrderFront = false
    private var lastWeChatRect = CGRect.zero
    private var lastMoveTime = CFAbsoluteTimeGetCurrent()
    private var lastPollTime = CFAbsoluteTimeGetCurrent()
    private var ownedServerProcess: Process?

    private let dockWidth: CGFloat = 312
    private let dockGap: CGFloat = 6
    private let serverURL = URL(string: "http://127.0.0.1:18666")!
    private let projectDir: String = {
        if let res = Bundle.main.resourcePath {
            let bundled = "\(res)/app"
            if FileManager.default.fileExists(atPath: "\(bundled)/server.mjs") {
                return bundled
            }
        }
        return "/Users/ovo/Desktop/ANT/wechat-wingman"
    }()
    private let expectedServerVersion = "2.0-7styles"
    private let reopenNotificationName = Notification.Name("com.ant.wechatwingman.reopen")

    func applicationDidFinishLaunching(_ notification: Notification) {
        let myPid = ProcessInfo.processInfo.processIdentifier
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: "com.ant.wechatwingman")
            .filter { $0.processIdentifier != myPid && !$0.isTerminated }
        if !others.isEmpty {
            DistributedNotificationCenter.default().postNotificationName(
                reopenNotificationName,
                object: nil,
                userInfo: nil,
                deliverImmediately: true
            )
            Thread.sleep(forTimeInterval: 0.05)
            exit(0)
        }
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(onDistributedReopen),
            name: reopenNotificationName,
            object: nil
        )

        NSApp.setActivationPolicy(.accessory)
        setupMenuBar()
        setupWindow()
        setupWorkspaceObservers()
        startMagneticTracking()
        ensureBackendsAndLoad()
    }

    @objc private func onDistributedReopen(_ notification: Notification) {
        DispatchQueue.main.async {
            self.bringPanelToFront(fallbackIfNoWeChat: true)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        bringPanelToFront(fallbackIfNoWeChat: true)
        return true
    }

    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let btn = statusItem.button {
            if let img = NSImage(systemSymbolName: "bubble.left.and.text.bubble.right.fill", accessibilityDescription: "微语参谋") {
                img.isTemplate = true
                btn.image = img
            } else {
                btn.title = "微语"
            }
        }

        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "显示 / 吸附到微信旁", action: #selector(onShowWindow), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "立即抓取当前微信", action: #selector(onTriggerCapture), keyEquivalent: "g"))
        pinMenuItem = NSMenuItem(title: "始终置顶（跨应用悬浮）", action: #selector(onTogglePin), keyEquivalent: "t")
        pinMenuItem.state = .off
        menu.addItem(pinMenuItem)
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "在浏览器中打开", action: #selector(onOpenInBrowser), keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "退出微语参谋", action: #selector(onQuit), keyEquivalent: "q"))

        menu.items.forEach { $0.target = self }
        statusItem.menu = menu
    }

    private func findWeChatWindowRect() -> (rect: CGRect, appHidden: Bool)? {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.tencent.xinWeChat")
        guard let wcApp = apps.first else { return nil }
        if wcApp.isHidden {
            return (CGRect.zero, true)
        }
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        let wcPid = wcApp.processIdentifier
        var bestRect: CGRect? = nil
        var bestScore: CGFloat = -1

        for info in list {
            let pid = info[kCGWindowOwnerPID as String] as? pid_t ?? -1
            let owner = info[kCGWindowOwnerName as String] as? String ?? ""
            if pid != wcPid && owner != "微信" && owner != "WeChat" { continue }
            let layer = info[kCGWindowLayer as String] as? Int ?? -1
            if layer != 0 { continue }
            guard let bDict = info[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: bDict as CFDictionary) else { continue }
            if rect.width < 360 || rect.height < 360 { continue }

            let name = info[kCGWindowName as String] as? String ?? ""
            let bonus: CGFloat = (name == "微信" || name == "WeChat") ? 1000 : 0
            let score = rect.width * rect.height + bonus
            if score > bestScore {
                bestScore = score
                bestRect = rect
            }
        }
        if let rect = bestRect {
            return (rect, false)
        }
        return (CGRect.zero, true)
    }

    private func isMousePressed() -> Bool {
        NSEvent.pressedMouseButtons != 0
    }

    private func computeDockedFrame(for cgRect: CGRect, allowSideFlip: Bool) -> NSRect {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 1080
        let appKitY = primaryHeight - cgRect.origin.y - cgRect.height
        let screen = NSScreen.screens.first(where: { $0.frame.intersects(NSRect(x: cgRect.origin.x, y: appKitY, width: cgRect.width, height: cgRect.height)) }) ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let rightX = cgRect.origin.x + cgRect.width + dockGap
        let leftX = cgRect.origin.x - dockWidth - dockGap
        let rightFits = (rightX + dockWidth <= visible.maxX - 4)
        let leftFits = (leftX >= visible.minX + 4)

        if allowSideFlip {
            switch currentDockSide {
            case .right:
                if !rightFits && leftFits {
                    currentDockSide = .left
                }
            case .left:
                if rightX + dockWidth <= visible.maxX - 44 {
                    currentDockSide = .right
                } else if !leftFits && rightFits {
                    currentDockSide = .right
                }
            }
        }

        let x: CGFloat
        switch currentDockSide {
        case .right:
            if rightFits {
                x = rightX
            } else if leftFits && allowSideFlip {
                currentDockSide = .left
                x = leftX
            } else if !allowSideFlip {
                x = min(rightX, visible.maxX - dockWidth - 4)
            } else {
                let rightRoom = visible.maxX - (cgRect.origin.x + cgRect.width)
                let leftRoom = cgRect.origin.x - visible.minX
                if leftRoom > rightRoom {
                    currentDockSide = .left
                    x = max(visible.minX + 4, leftX)
                } else {
                    x = min(rightX, visible.maxX - dockWidth - 4)
                }
            }
        case .left:
            if leftFits {
                x = leftX
            } else if rightFits && allowSideFlip {
                currentDockSide = .right
                x = rightX
            } else if !allowSideFlip {
                x = max(visible.minX + 4, leftX)
            } else {
                let rightRoom = visible.maxX - (cgRect.origin.x + cgRect.width)
                let leftRoom = cgRect.origin.x - visible.minX
                if rightRoom >= leftRoom {
                    currentDockSide = .right
                    x = min(rightX, visible.maxX - dockWidth - 4)
                } else {
                    x = max(visible.minX + 4, leftX)
                }
            }
        }

        let h = min(cgRect.height, visible.height - 8)
        let y = max(visible.minY + 4, min(appKitY, visible.maxY - h - 4))
        return NSRect(x: round(x), y: round(y), width: dockWidth, height: round(h))
    }

    private func fallbackFrame() -> NSRect {
        let visible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let h: CGFloat = min(640, visible.height - 40)
        return NSRect(x: visible.maxX - dockWidth - 20, y: visible.minY + (visible.height - h) / 2, width: dockWidth, height: h)
    }

    private func setupWindow() {
        let initial: NSRect
        if let found = findWeChatWindowRect(), !found.appHidden {
            initial = computeDockedFrame(for: found.rect, allowSideFlip: true)
            lastWeChatRect = found.rect
            hasDockedToWeChatOnce = true
            lastWeChatVisible = true
        } else {
            initial = fallbackFrame()
            hasDockedToWeChatOnce = false
            lastWeChatVisible = false
        }
        lastFrame = initial

        window = DockPanelWindow(
            contentRect: initial,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        window.title = "微语参谋"
        window.becomesKeyOnlyIfNeeded = true
        window.isFloatingPanel = false
        window.hidesOnDeactivate = false
        window.isOpaque = false
        window.backgroundColor = NSColor(calibratedWhite: 0.5, alpha: 0.001)
        window.ignoresMouseEvents = false
        window.hasShadow = true
        window.isReleasedWhenClosed = false
        window.level = .normal
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]

        effectView = NSVisualEffectView(frame: NSRect(origin: .zero, size: initial.size))
        effectView.autoresizingMask = [.width, .height]
        effectView.blendingMode = .behindWindow
        effectView.state = .active
        effectView.wantsLayer = true
        effectView.layer?.cornerRadius = 16
        effectView.layer?.masksToBounds = true
        effectView.layer?.borderWidth = 1

        let config = WKWebViewConfiguration()
        config.userContentController.add(self, name: "nativeHost")
        webView = FirstMouseWebView(frame: effectView.bounds, configuration: config)
        webView.autoresizingMask = [.width, .height]
        webView.navigationDelegate = self
        webView.setValue(false, forKey: "drawsBackground")
        effectView.addSubview(webView)

        closeButton = NSButton(frame: NSRect(x: initial.width - 37, y: initial.height - 37, width: 26, height: 26))
        closeButton.autoresizingMask = [.minXMargin, .minYMargin]
        closeButton.isBordered = false
        closeButton.title = ""
        closeButton.wantsLayer = true
        closeButton.layer?.cornerRadius = 13
        closeButton.layer?.borderWidth = 1
        closeButton.target = self
        closeButton.action = #selector(onCloseClicked)
        if let xImg = NSImage(systemSymbolName: "xmark", accessibilityDescription: "关闭") {
            let cfg = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold)
            closeButton.image = xImg.withSymbolConfiguration(cfg)
            closeButton.imagePosition = .imageOnly
        }
        effectView.addSubview(closeButton, positioned: .above, relativeTo: webView)

        applyTheme("light")
        window.contentView = effectView

        let loadingHTML = """
        <!doctype html><html><body style="background:transparent;color:#1C1917;font-family:-apple-system,PingFang SC,sans-serif;display:flex;align-items:center;justify-content:center;height:90vh;margin:0;">
        <div style="text-align:center;font-size:13px;color:#6E675F;">正在连接千问四</div></body></html>
        """
        webView.loadHTMLString(loadingHTML, baseURL: nil)
        orderFrontDeferredIfPressed()
    }

    private func applyTheme(_ theme: String) {
        if theme == "dark" {
            window.appearance = NSAppearance(named: .darkAqua)
            effectView.appearance = NSAppearance(named: .darkAqua)
            effectView.material = .hudWindow
            effectView.layer?.borderColor = NSColor(calibratedWhite: 1.0, alpha: 0.16).cgColor
            closeButton?.layer?.backgroundColor = NSColor(calibratedWhite: 1.0, alpha: 0.12).cgColor
            closeButton?.layer?.borderColor = NSColor(calibratedWhite: 1.0, alpha: 0.15).cgColor
            closeButton?.contentTintColor = NSColor(calibratedRed: 0.961, green: 0.961, blue: 0.969, alpha: 1.0)
        } else {
            window.appearance = NSAppearance(named: .aqua)
            effectView.appearance = NSAppearance(named: .aqua)
            effectView.material = .popover
            effectView.layer?.borderColor = NSColor(calibratedWhite: 0.0, alpha: 0.09).cgColor
            closeButton?.layer?.backgroundColor = NSColor(calibratedWhite: 1.0, alpha: 0.65).cgColor
            closeButton?.layer?.borderColor = NSColor(calibratedWhite: 0.0, alpha: 0.09).cgColor
            closeButton?.contentTintColor = NSColor(calibratedRed: 0.114, green: 0.114, blue: 0.122, alpha: 1.0)
        }
    }

    private func setupWorkspaceObservers() {
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self = self, !self.manualHidden else { return }
            if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
               app.bundleIdentifier == "com.tencent.xinWeChat" {
                if self.isMousePressed() {
                    self.pendingOrderFront = true
                    return
                }
                self.syncDockGeometry(forceShow: true)
            }
        }
    }

    @objc private func onCloseClicked() {
        performCloseWithFade()
    }

    private func performCloseWithFade() {
        isQuitting = true
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        window.orderOut(nil)
        if let proc = ownedServerProcess, proc.isRunning {
            proc.terminate()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
            NSApp.terminate(nil)
            exit(0)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        isQuitting = true
        if let proc = ownedServerProcess, proc.isRunning {
            proc.terminate()
        }
    }

    private func startMagneticTracking() {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 0.05, repeating: .milliseconds(33))
        timer.setEventHandler { [weak self] in
            self?.syncDockGeometry(forceShow: false)
        }
        timer.resume()
        trackTimer = timer
    }

    private func orderFrontDeferredIfPressed() {
        if isMousePressed() {
            pendingOrderFront = true
        } else {
            pendingOrderFront = false
            window.orderFrontRegardless()
        }
    }

    private func applyPanelFrame(_ target: NSRect) {
        let sameSize = abs(target.width - lastFrame.width) < 0.5 && abs(target.height - lastFrame.height) < 0.5
        lastFrame = target
        if sameSize {
            window.setFrameOrigin(target.origin)
        } else {
            window.setFrame(target, display: false, animate: false)
        }
    }

    private func bringPanelToFront(fallbackIfNoWeChat: Bool) {
        manualHidden = false
        let allowFlip = !isMousePressed()
        if let found = findWeChatWindowRect(), !found.appHidden {
            hasDockedToWeChatOnce = true
            lastWeChatVisible = true
            lastWeChatRect = found.rect
            lastMoveTime = CFAbsoluteTimeGetCurrent()
            let target = computeDockedFrame(for: found.rect, allowSideFlip: allowFlip)
            applyPanelFrame(target)
            orderFrontDeferredIfPressed()
        } else if fallbackIfNoWeChat {
            hasDockedToWeChatOnce = false
            lastWeChatVisible = false
            let target = fallbackFrame()
            applyPanelFrame(target)
            orderFrontDeferredIfPressed()
        }
    }

    private func syncDockGeometry(forceShow: Bool) {
        if forceShow {
            bringPanelToFront(fallbackIfNoWeChat: true)
            return
        }
        if manualHidden { return }

        let now = CFAbsoluteTimeGetCurrent()
        let mouseDown = isMousePressed()
        if pendingOrderFront && !mouseDown {
            pendingOrderFront = false
            if lastWeChatVisible {
                window.orderFrontRegardless()
            }
        }

        if !mouseDown && !pendingOrderFront && (now - lastMoveTime > 0.6) && (now - lastPollTime < 0.12) {
            return
        }
        lastPollTime = now

        guard let found = findWeChatWindowRect(), !found.appHidden else {
            if hasDockedToWeChatOnce && lastWeChatVisible && !isPinned {
                lastWeChatVisible = false
                pendingOrderFront = false
                window.orderOut(nil)
            }
            return
        }

        let wechatMoved = abs(found.rect.origin.x - lastWeChatRect.origin.x) > 0.5
            || abs(found.rect.origin.y - lastWeChatRect.origin.y) > 0.5
            || abs(found.rect.width - lastWeChatRect.width) > 0.5
            || abs(found.rect.height - lastWeChatRect.height) > 0.5
        if wechatMoved {
            lastWeChatRect = found.rect
            lastMoveTime = now
        }

        hasDockedToWeChatOnce = true
        let target = computeDockedFrame(for: found.rect, allowSideFlip: !mouseDown)
        let delta = abs(target.origin.x - lastFrame.origin.x)
            + abs(target.origin.y - lastFrame.origin.y)
            + abs(target.width - lastFrame.width)
            + abs(target.height - lastFrame.height)

        if delta > 0.5 {
            applyPanelFrame(target)
        }

        if !lastWeChatVisible {
            lastWeChatVisible = true
            orderFrontDeferredIfPressed()
        }
    }

    private func isURLReachable(_ urlString: String, timeout: TimeInterval = 1.2) -> Bool {
        guard let url = URL(string: urlString) else { return false }
        let sem = DispatchSemaphore(value: 0)
        var ok = false
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        URLSession.shared.dataTask(with: req) { _, resp, _ in
            if let http = resp as? HTTPURLResponse, (200...399).contains(http.statusCode) {
                ok = true
            }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + timeout + 0.3)
        return ok
    }

    private func fetchHealthJSON(timeout: TimeInterval = 1.5) -> [String: Any]? {
        guard let url = URL(string: "http://127.0.0.1:18666/api/health") else { return nil }
        let sem = DispatchSemaphore(value: 0)
        var result: [String: Any]? = nil
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        req.cachePolicy = .reloadIgnoringLocalCacheData
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            if let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
               let data = data,
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                result = json
            }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + timeout + 0.3)
        return result
    }

    private func stopStaleServer(pid: Int?) {
        if let url = URL(string: "http://127.0.0.1:18666/api/shutdown") {
            let sem = DispatchSemaphore(value: 0)
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 1.0
            URLSession.shared.dataTask(with: req) { _, _, _ in
                sem.signal()
            }.resume()
            _ = sem.wait(timeout: .now() + 1.1)
        }
        if let pid = pid, pid > 1 {
            kill(pid_t(pid), SIGTERM)
        }
        for _ in 0..<10 {
            if !isURLReachable("http://127.0.0.1:18666/api/health", timeout: 0.25) {
                break
            }
            Thread.sleep(forTimeInterval: 0.2)
        }
    }

    private func ensureBackendsAndLoad() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            if !self.isURLReachable("http://127.0.0.1:8000/v1/models") &&
               !self.isURLReachable("http://127.0.0.1:18888/v1/models") {
                let omlxPath = "/Applications/oMLX.app"
                if FileManager.default.fileExists(atPath: omlxPath) {
                    let proc = Process()
                    proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                    proc.arguments = ["-g", omlxPath]
                    try? proc.run()
                }
            }

            let currentSessionId = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"] ?? ""
            var needStartServer = true

            if let health = self.fetchHealthJSON(timeout: 1.5) {
                let serverSession = health["sessionId"] as? String ?? ""
                let serverVersion = health["version"] as? String ?? ""
                let wechatDict = health["wechat"] as? [String: Any]
                let serverSeesWeChat = (wechatDict?["wechatRunning"] as? Bool) ?? false
                let uiSeesWeChat = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.tencent.xinWeChat").isEmpty

                let staleSession = !currentSessionId.isEmpty && serverSession != currentSessionId
                let staleVersion = serverVersion != self.expectedServerVersion
                let brokenWeChatVisibility = uiSeesWeChat && !serverSeesWeChat

                if staleSession || staleVersion || brokenWeChatVisibility {
                    self.stopStaleServer(pid: health["pid"] as? Int)
                    needStartServer = true
                } else {
                    needStartServer = false
                }
            }

            if needStartServer {
                let nodePath = FileManager.default.fileExists(atPath: "/usr/local/bin/node")
                    ? "/usr/local/bin/node"
                    : "/opt/homebrew/bin/node"
                let serverScript = "\(self.projectDir)/server.mjs"
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: nodePath)
                proc.arguments = [serverScript]
                proc.currentDirectoryURL = URL(fileURLWithPath: self.projectDir)
                var env = ProcessInfo.processInfo.environment
                if !currentSessionId.isEmpty {
                    env["WINGMAN_SESSION_ID"] = currentSessionId
                }
                proc.environment = env
                let logURL = URL(fileURLWithPath: "\(self.projectDir)/data/server.log")
                FileManager.default.createFile(atPath: logURL.path, contents: nil)
                if let fh = try? FileHandle(forWritingTo: logURL) {
                    proc.standardOutput = fh
                    proc.standardError = fh
                }
                proc.terminationHandler = { [weak self] _ in
                    guard let self = self, !self.isQuitting else { return }
                    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 1.5) {
                        if !self.isQuitting {
                            self.ensureBackendsAndLoad()
                        }
                    }
                }
                try? proc.run()
                self.ownedServerProcess = proc

                for _ in 0..<40 {
                    if self.isURLReachable("http://127.0.0.1:18666/api/health", timeout: 0.8) {
                        break
                    }
                    Thread.sleep(forTimeInterval: 0.25)
                }
            }

            DispatchQueue.main.async {
                self.webView.load(URLRequest(url: self.serverURL))
            }
        }
    }

    // MARK: - Menu Actions
    @objc private func onShowWindow() {
        bringPanelToFront(fallbackIfNoWeChat: true)
    }

    @objc private func onTriggerCapture() {
        manualHidden = false
        syncDockGeometry(forceShow: true)
        webView.evaluateJavaScript("document.getElementById('btnCaptureNow')?.click();", completionHandler: nil)
    }

    @objc private func onTogglePin() {
        isPinned.toggle()
        window.level = isPinned ? .floating : .normal
        pinMenuItem.state = isPinned ? .on : .off
    }

    @objc private func onOpenInBrowser() {
        NSWorkspace.shared.open(serverURL)
    }

    @objc private func onQuit() {
        NSApp.terminate(nil)
    }

    // MARK: - JS Bridge
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let dict = message.body as? [String: Any],
              let action = dict["action"] as? String else { return }

        switch action {
        case "popup":
            manualHidden = false
            syncDockGeometry(forceShow: true)
        case "hidePanel":
            manualHidden = true
            window.orderOut(nil)
        case "setPin":
            if let v = dict["value"] as? Bool {
                isPinned = v
                window.level = isPinned ? .floating : .normal
                pinMenuItem.state = isPinned ? .on : .off
            }
        case "haptic":
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        case "setTheme":
            if let theme = dict["value"] as? String {
                DispatchQueue.main.async {
                    self.applyTheme(theme)
                }
            }
        case "closeApp":
            performCloseWithFade()
        case "openPrivacy":
            let target = dict["target"] as? String ?? "screen"
            let urlStr = target == "accessibility"
                ? "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
                : "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
            if let url = URL(string: urlStr) {
                NSWorkspace.shared.open(url)
            }
        default:
            break
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if !didBringFrontAfterLoad && !manualHidden {
            didBringFrontAfterLoad = true
            orderFrontDeferredIfPressed()
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            self.webView.load(URLRequest(url: self.serverURL))
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
withExtendedLifetime(delegate) {
    app.run()
}
