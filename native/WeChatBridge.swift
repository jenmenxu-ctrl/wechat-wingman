import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import ImageIO
import Vision

struct WindowBounds: Codable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double
}

struct StatusOutput: Codable {
    let wechatRunning: Bool
    let windowFound: Bool
    let windowId: Int
    let captureProtected: Bool
    let bounds: WindowBounds?
    let screenCaptureGranted: Bool
    let accessibilityGranted: Bool
}

struct ChatMessage: Codable {
    let sender: String
    let text: String
    let minX: Double
    let maxX: Double
    let midX: Double
    let midY: Double
}

struct CaptureOutput: Codable {
    let ok: Bool
    let error: String?
    let contactName: String
    let messages: [ChatMessage]
    let lastHerMessage: String
    let herSignatureHash: String
    let windowBounds: WindowBounds?
    let layout: String?
    let paneImageBase64: String?
    let paneVisualHash: String?
    let lastAvatarSide: String?
}

struct PasteOutput: Codable {
    let ok: Bool
    let pasted: Bool
    let sent: Bool
    let error: String?
}

struct RecognizedLine {
    let text: String
    let minX: Double
    let maxX: Double
    let minY: Double
    let maxY: Double
    let midX: Double
    let midY: Double
}

func jsonString<T: Encodable>(_ value: T) -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.withoutEscapingSlashes]
    if let data = try? encoder.encode(value),
       let str = String(data: data, encoding: .utf8) {
        return str
    }
    return "{}"
}

func findWeChatApp() -> NSRunningApplication? {
    let apps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.tencent.xinWeChat")
    if let primary = apps.first { return primary }
    return NSWorkspace.shared.runningApplications.first { app in
        let name = app.localizedName ?? ""
        let bid = app.bundleIdentifier ?? ""
        if bid.contains("Helper") || bid.contains("AppEx") || bid.contains("xplayer") { return false }
        return name == "微信" || name == "WeChat"
    }
}

func isExcludedWeChatPopup(_ name: String) -> Bool {
    let blocked = ["设置", "微信设置", "偏好设置", "关于微信", "账号与存储", "通讯录", "聊天记录",
                   "聊天信息", "收藏", "文件管理", "聊天文件", "视频号", "服务", "搜索", "添加朋友",
                   "Settings", "WeChat Settings", "Preferences", "General", "Chat History",
                   "Moments", "Contacts", "Search", "Favorites", "File Manager"]
    let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
    return blocked.contains(title) || ["图片", "视频预览", "预览", "朋友圈", "搜一搜", "小程序", "看一看", "浏览器"].contains { title.contains($0) }
}

struct WeChatWindow {
    let wid: CGWindowID
    let bounds: WindowBounds
    let windowName: String
    let captureProtected: Bool
    var standalone: Bool { !windowName.isEmpty && windowName != "微信" && windowName != "WeChat" }
}

func selectWindow(_ list: [[String: Any]], pid: pid_t) -> WeChatWindow? {
    for info in list {
        guard info[kCGWindowOwnerPID as String] as? pid_t == pid,
              info[kCGWindowLayer as String] as? Int == 0,
              let id = info[kCGWindowNumber as String] as? CGWindowID, id != 0,
              let dict = info[kCGWindowBounds as String] as? [String: Any],
              let r = CGRect(dictionaryRepresentation: dict as CFDictionary),
              r.width >= 360, r.height >= 360 else { continue }
        let name = info[kCGWindowName as String] as? String ?? ""
        if isExcludedWeChatPopup(name) { continue }
        let bounds = WindowBounds(x: r.minX, y: r.minY, width: r.width, height: r.height)
        let sharingProtected = CGPreflightScreenCaptureAccess() && (info[kCGWindowSharingState as String] as? Int == 0)
        return WeChatWindow(wid: id, bounds: bounds, windowName: name,
                            captureProtected: sharingProtected)
    }
    return nil
}

func findWeChatMainWindow() -> WeChatWindow? {
    guard let app = findWeChatApp(), !app.isHidden,
          let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
    return selectWindow(windows, pid: app.processIdentifier)
}

func downscaleIfNeeded(_ image: CGImage, maxWidth: Int = 900) -> CGImage {
    if image.width <= maxWidth { return image }
    let ratio = Double(maxWidth) / Double(image.width)
    let newW = maxWidth
    let newH = max(1, Int(Double(image.height) * ratio))
    let cs = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: nil,
        width: newW,
        height: newH,
        bitsPerComponent: 8,
        bytesPerRow: newW * 4,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return image }
    ctx.interpolationQuality = .medium
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: newW, height: newH))
    return ctx.makeImage() ?? image
}

struct DesktopChatGeometry {
    let startX: Double
    let headerNormY: Double
    let composerNormY: Double
    let paneLeftPt: Double
}

func encodeJPEG(_ image: CGImage, maxWidth: Int = 512, quality: Double = 0.72) -> String? {
    let scaled = downscaleIfNeeded(image, maxWidth: maxWidth)
    let rep = NSBitmapImageRep(cgImage: scaled)
    guard let data = rep.representation(using: .jpeg, properties: [.compressionFactor: quality]) else {
        return nil
    }
    return data.base64EncodedString()
}

func computePaneVisualHash(_ chatImage: CGImage) -> String {
    let w = 16
    let h = 12
    var buf = [UInt8](repeating: 0, count: w * h)
    guard let ctx = CGContext(
        data: &buf,
        width: w,
        height: h,
        bitsPerComponent: 8,
        bytesPerRow: w,
        space: CGColorSpaceCreateDeviceGray(),
        bitmapInfo: CGImageAlphaInfo.none.rawValue
    ) else { return "" }
    ctx.interpolationQuality = .medium
    ctx.draw(chatImage, in: CGRect(x: 0, y: 0, width: w, height: h))
    // Hash the newest rows at the bottom of the bitmap.
    var hex = ""
    for y in (h - 7)..<h {
        for x in 0..<w {
            let q = Int(buf[y * w + x]) >> 4
            hex += String(format: "%x", q)
        }
    }
    return hex
}

func detectLastAvatarSide(_ chatImage: CGImage) -> String? {
    let w = 120
    let h = 90
    var buf = [UInt8](repeating: 0, count: w * h)
    guard let ctx = CGContext(
        data: &buf,
        width: w,
        height: h,
        bitsPerComponent: 8,
        bytesPerRow: w,
        space: CGColorSpaceCreateDeviceGray(),
        bitmapInfo: CGImageAlphaInfo.none.rawValue
    ) else { return nil }
    ctx.interpolationQuality = .low
    ctx.draw(chatImage, in: CGRect(x: 0, y: 0, width: w, height: h))

    // Estimate background luminance from center strip
    var bgSamples: [Int] = []
    for y in 5..<20 {
        bgSamples.append(Int(buf[y * w + w / 2]))
    }
    bgSamples.sort()
    let bg = bgSamples[bgSamples.count / 2]

    // In CGContext CGBitmap, row 0 is at the bottom (or top depending on memory layout - wait: buf[0] is top-left in raw bytes!)
    // Actually CGContext memory row 0 corresponds to top of image in Quartz! Let's scan from bottom (h-4 down to 20).
    for y in stride(from: h - 4, through: 20, by: -1) {
        var leftDiff = 0
        for x in 2..<14 {
            leftDiff += abs(Int(buf[y * w + x]) - bg)
        }
        var rightDiff = 0
        for x in (w - 14)..<(w - 2) {
            rightDiff += abs(Int(buf[y * w + x]) - bg)
        }
        if leftDiff > 160 || rightDiff > 160 {
            return leftDiff >= rightDiff ? "her" : "me"
        }
    }
    return nil
}

/// Detect exact header divider, bottom composer top border, and right chat-pane left edge on a 1x logical-point buffer.
func detectDesktopChatPane(image: CGImage, windowWidthPt: Double, windowHeightPt: Double) -> DesktopChatGeometry {
    let wPt = max(500.0, windowWidthPt)
    let hPt = max(360.0, windowHeightPt)
    let w = min(1600, max(360, Int(round(wPt))))
    let h = min(1400, max(360, Int(round(hPt))))

    let fallbackPaneLeft = min(wPt * 0.54, max(300.0, 314.0))
    let fallbackHeader = 52.0
    let fallbackComposer = hPt - 144.0

    var buf = [UInt8](repeating: 0, count: w * h)
    guard let ctx = CGContext(
        data: &buf,
        width: w,
        height: h,
        bitsPerComponent: 8,
        bytesPerRow: w,
        space: CGColorSpaceCreateDeviceGray(),
        bitmapInfo: CGImageAlphaInfo.none.rawValue
    ) else {
        return DesktopChatGeometry(
            startX: fallbackPaneLeft / wPt,
            headerNormY: fallbackHeader / hPt,
            composerNormY: fallbackComposer / hPt,
            paneLeftPt: fallbackPaneLeft
        )
    }
    ctx.interpolationQuality = .low
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

    let x0 = Int(Double(w) * 0.55)
    let x1 = Int(Double(w) * 0.92)
    let xStep = max(1, (x1 - x0) / 50)

    func findHorizontalLine(yMin: Int, yMax: Int, minDiff: Double) -> Double? {
        guard yMax > yMin + 4, x1 > x0 + 10 else { return nil }
        var bestY = -1
        var bestScore = -1.0
        for y in yMin..<yMax {
            var sum = 0.0, sq = 0.0, uSum = 0.0, dSum = 0.0, n = 0.0
            var x = x0
            while x < x1 {
                let c = Double(buf[y * w + x])
                let u = Double(buf[max(0, y - 2) * w + x])
                let dn = Double(buf[min(h - 1, y + 2) * w + x])
                sum += c; sq += c * c; uSum += u; dSum += dn; n += 1.0
                x += xStep
            }
            let mean = sum / n
            let std = sqrt(max(0.0, sq / n - mean * mean))
            let diff = ((uSum / n) - mean) + ((dSum / n) - mean)
            if std < 6.0 && diff > minDiff {
                let score = diff - std
                if score > bestScore {
                    bestScore = score
                    bestY = y
                }
            }
        }
        return bestY > 0 ? Double(bestY) : nil
    }

    let headerY = findHorizontalLine(yMin: 32, yMax: min(95, h / 4), minDiff: 4.0) ?? fallbackHeader
    let compMin = max(Int(headerY) + 120, h - 280)
    let compMax = max(compMin + 10, h - 60)
    let composerY = findHorizontalLine(yMin: compMin, yMax: compMax, minDiff: 5.0) ?? fallbackComposer

    // Walk leftward along composerY to find the exact left edge of the right chat pane
    var paneLeft = fallbackPaneLeft
    let yRow = min(h - 4, max(3, Int(round(composerY))))
    let yAbove = yRow - 3
    let yBelow = yRow + 3
    let walkStart = min(w - 20, Int(Double(w) * 0.85))
    let walkEnd = max(180, Int(Double(w) * 0.18))
    if walkStart > walkEnd {
        var streak = 0
        for x in stride(from: walkStart, through: walkEnd, by: -1) {
            let c = Int(buf[yRow * w + x])
            let u = Int(buf[yAbove * w + x])
            let dn = Int(buf[yBelow * w + x])
            if abs(c - u) < 3 && abs(c - dn) < 3 {
                streak += 1
                if streak >= 3 {
                    let candidate = Double(x + 3) + 4.0
                    let maxAllowed = min(wPt * 0.56, wPt - 240.0)
                    if candidate >= 220.0 && candidate <= maxAllowed {
                        paneLeft = candidate
                    }
                    break
                }
            } else {
                streak = 0
            }
        }
    }

    return DesktopChatGeometry(
        startX: min(0.60, max(0.22, paneLeft / wPt)),
        headerNormY: min(0.20, max(0.03, headerY / hPt)),
        composerNormY: min(0.95, max(0.50, composerY / hPt)),
        paneLeftPt: paneLeft
    )
}

func loadCGImage(fromPath path: String) -> CGImage? {
    let url = URL(fileURLWithPath: path)
    if let data = try? Data(contentsOf: url),
       let src = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
       let img = CGImageSourceCreateImageAtIndex(src, 0, nil) {
        return img
    }
    if let nsImg = NSImage(contentsOf: url) {
        var rect = CGRect(origin: .zero, size: nsImg.size)
        return nsImg.cgImage(forProposedRect: &rect, context: nil, hints: nil)
    }
    return nil
}

func cropNormalized(_ image: CGImage, x: Double, y: Double, w: Double, h: Double) -> CGImage? {
    let iw = Double(image.width)
    let ih = Double(image.height)
    let rect = CGRect(
        x: max(0, x * iw),
        y: max(0, y * ih),
        width: min(iw - max(0, x * iw), w * iw),
        height: min(ih - max(0, y * ih), h * ih)
    ).integral
    return image.cropping(to: rect)
}

func recognizeText(in image: CGImage) -> [RecognizedLine] {
    var results: [RecognizedLine] = []
    let request = VNRecognizeTextRequest { req, _ in
        guard let obs = req.results as? [VNRecognizedTextObservation] else { return }
        for item in obs {
            guard let candidate = item.topCandidates(1).first else { continue }
            let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { continue }
            let box = item.boundingBox
            results.append(RecognizedLine(
                text: text,
                minX: Double(box.minX),
                maxX: Double(box.maxX),
                minY: Double(box.minY),
                maxY: Double(box.maxY),
                midX: Double(box.midX),
                midY: Double(box.midY)
            ))
        }
    }
    request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
    request.recognitionLevel = .accurate
    request.usesLanguageCorrection = true

    let handler = VNImageRequestHandler(cgImage: image, options: [:])
    try? handler.perform([request])
    // Vision origin is bottom-left; sort top-to-bottom (descending midY)
    return results.sorted {
        if abs($0.midY - $1.midY) > 0.012 {
            return $0.midY > $1.midY
        }
        return $0.minX < $1.minX
    }
}

func isNoiseOrSystemLine(_ text: String) -> Bool {
    let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if t.isEmpty { return true }

    // Pure time or date labels
    let patterns = [
        "^\\d{1,2}:\\d{2}$",
        "^(昨天|前天|星期[一二三四五六日天]|周[一二三四五六日天])\\s*(\\d{1,2}:\\d{2})?$",
        "^\\d{4}年\\d{1,2}月\\d{1,2}日.*$",
        "^\\d{1,2}月\\d{1,2}日.*$",
        "^将[\"'“].*[\"'”]添加到备注$",
        "^添加到备注$",
        "^以上是打招呼的内容$",
        "^你们已经是好友了.*$",
        "^我通过了你的朋友验证请求.*$",
        "^开启了朋友验证.*$",
        "^消息已发出.*$",
        "^以下为新消息$",
        "^拍了拍.*$",
        "^\\d{1,2}$"
    ]
    for p in patterns {
        if t.range(of: p, options: .regularExpression) != nil {
            return true
        }
    }
    if t.contains("添加到备注") || t.contains("以上是打招呼的内容") || t.contains("撤回了一条消息") || t.contains("动画表情") || t.contains("以下为新消息") {
        return true
    }
    return false
}

func cleanHeaderName(_ lines: [RecognizedLine], isDesktop: Bool) -> String {
    // Filter out icons/numbers like "1", "<", "...", time like "16:51"
    var candidates: [RecognizedLine] = []
    for line in lines {
        let t = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { continue }
        if t.range(of: "^[<＜〈>›·•.。…0-9:\\s]+$", options: .regularExpression) != nil {
            continue
        }
        if t.hasPrefix("搜索") || t == "聊天信息" { continue }
        candidates.append(line)
    }
    if candidates.isEmpty { return "未识别联系人" }
    if isDesktop {
        // Desktop header name is usually on the left side of header crop
        let sorted = candidates.sorted { $0.minX < $1.minX }
        return sorted.first?.text ?? "未识别联系人"
    } else {
        // Portrait screenshot header name is centered
        let sorted = candidates.sorted { abs($0.midX - 0.5) < abs($1.midX - 0.5) }
        return sorted.first?.text ?? "未识别联系人"
    }
}

func classifyAndMergeMessages(_ lines: [RecognizedLine]) -> [ChatMessage] {
    var rawMessages: [ChatMessage] = []
    for line in lines {
        if isNoiseOrSystemLine(line.text) { continue }
        // Ignore single-character UI glyphs like "+" or mic icon artifacts
        if line.text == "+" || line.text == "···" || line.text == "..." { continue }

        let sender: String
        if line.minX < 0.32 && line.midX < 0.48 {
            sender = "her"
        } else if line.maxX > 0.62 && line.midX >= 0.50 {
            sender = "me"
        } else if line.minX > 0.32 && line.maxX < 0.68 && abs(line.midX - 0.50) < 0.04 {
            sender = "sys"
        } else if line.midX >= 0.50 {
            sender = "me"
        } else {
            sender = "her"
        }
        if sender == "sys" { continue }

        rawMessages.append(ChatMessage(
            sender: sender,
            text: line.text,
            minX: line.minX,
            maxX: line.maxX,
            midX: line.midX,
            midY: line.midY
        ))
    }

    // Merge consecutive lines belonging to the same multi-line bubble
    var merged: [ChatMessage] = []
    for msg in rawMessages {
        if let prev = merged.last,
           prev.sender == msg.sender,
           abs(prev.midY - msg.midY) < 0.042,
           (msg.sender == "her" ? abs(prev.minX - msg.minX) < 0.08 : abs(prev.maxX - msg.maxX) < 0.08) {
            let combined = prev.text + " " + msg.text
            merged[merged.count - 1] = ChatMessage(
                sender: prev.sender,
                text: combined,
                minX: min(prev.minX, msg.minX),
                maxX: max(prev.maxX, msg.maxX),
                midX: (prev.midX + msg.midX) / 2.0,
                midY: msg.midY
            )
        } else {
            merged.append(msg)
        }
    }
    return merged
}

func djb2Hex(_ s: String) -> String {
    var hash: UInt64 = 5381
    for b in s.utf8 {
        hash = ((hash << 5) &+ hash) &+ UInt64(b)
    }
    return String(format: "%016llx", hash)
}

func cmdStatus() {
    let app = findWeChatApp()
    let win = findWeChatMainWindow()
    let out = StatusOutput(
        wechatRunning: app != nil,
        windowFound: win != nil,
        windowId: Int(win?.wid ?? 0),
        captureProtected: win?.captureProtected ?? false,
        bounds: win?.bounds,
        screenCaptureGranted: CGPreflightScreenCaptureAccess(),
        accessibilityGranted: AXIsProcessTrusted()
    )
    print(jsonString(out))
}

func captureError(_ reason: String) {
    print(jsonString(CaptureOutput(ok: false, error: reason, contactName: "", messages: [],
        lastHerMessage: "", herSignatureHash: "", windowBounds: nil, layout: nil,
        paneImageBase64: nil, paneVisualHash: nil, lastAvatarSide: nil)))
}

func cmdCaptureOCR(imagePath: String?, allowPrompt: Bool = true) {
    var targetImage: CGImage?
    var winBounds: WindowBounds? = nil
    var winName = ""
    var isStandaloneChat = false
    var tempFileToDelete: String? = nil
    defer {
        if let tmp = tempFileToDelete {
            try? FileManager.default.removeItem(atPath: tmp)
        }
    }

    let isLiveCapture = (imagePath == nil)
    if let path = imagePath {
        targetImage = loadCGImage(fromPath: path)
        if targetImage == nil {
            let errOut = CaptureOutput(ok: false, error: "无法读取图片文件: \(path)", contactName: "", messages: [], lastHerMessage: "", herSignatureHash: "", windowBounds: nil, layout: nil, paneImageBase64: nil, paneVisualHash: nil, lastAvatarSide: nil)
            print(jsonString(errOut))
            return
        }
    } else {
        if !CGPreflightScreenCaptureAccess() {
            if allowPrompt {
                _ = CGRequestScreenCaptureAccess()
            }
            captureError("请先在系统设置 → 隐私与安全性 → 录屏与系统录音中勾选「微语参谋」后即可自动读取微信画面")
            return
        }
        guard let win = findWeChatMainWindow() else {
            let errMsg = findWeChatApp() != nil
                ? "已检测到微信进程但未找到可见主窗口 请先点开微信主界面"
                : "未检测到运行中的微信 请先打开桌面版微信"
            let errOut = CaptureOutput(ok: false, error: errMsg, contactName: "", messages: [], lastHerMessage: "", herSignatureHash: "", windowBounds: nil, layout: nil, paneImageBase64: nil, paneVisualHash: nil, lastAvatarSide: nil)
            print(jsonString(errOut))
            return
        }
        winBounds = win.bounds
        winName = win.windowName
        isStandaloneChat = win.standalone
        if win.captureProtected {
            captureError("请开启「自动」，用微信自带的剪刀框选聊天气泡，点完成后自动生成回复。")
            return
        }
        let tmpPath = "\(NSTemporaryDirectory())wechat_wingman_cap_\(UUID().uuidString).png"
        tempFileToDelete = tmpPath

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        proc.arguments = ["-x", "-o", "-l", String(win.wid), tmpPath]
        let errPipe = Pipe()
        proc.standardError = errPipe
        do {
            try proc.run()
            proc.waitUntilExit()
        } catch {
            let errOut = CaptureOutput(ok: false, error: "screencapture 启动失败: \(error.localizedDescription)", contactName: "", messages: [], lastHerMessage: "", herSignatureHash: "", windowBounds: winBounds, layout: nil, paneImageBase64: nil, paneVisualHash: nil, lastAvatarSide: nil)
            print(jsonString(errOut))
            return
        }

        if proc.terminationStatus != 0 || !FileManager.default.fileExists(atPath: tmpPath) {
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            let errMsg = String(data: errData, encoding: .utf8) ?? "屏幕录制权限未授予或窗口不可抓"
            let errOut = CaptureOutput(ok: false, error: "截图失败(\(proc.terminationStatus)): \(errMsg)", contactName: "", messages: [], lastHerMessage: "", herSignatureHash: "", windowBounds: winBounds, layout: nil, paneImageBase64: nil, paneVisualHash: nil, lastAvatarSide: nil)
            print(jsonString(errOut))
            return
        }
        targetImage = loadCGImage(fromPath: tmpPath)
    }

    guard let image = targetImage else {
        let errOut = CaptureOutput(ok: false, error: "图像解码失败", contactName: "", messages: [], lastHerMessage: "", herSignatureHash: "", windowBounds: winBounds, layout: nil, paneImageBase64: nil, paneVisualHash: nil, lastAvatarSide: nil)
        print(jsonString(errOut))
        return
    }

    // Live capture of desktop WeChat is ALWAYS desktop layout even when tiled narrow & tall (e.g. 960x1050)
    let isDesktop = isLiveCapture ? true : (Double(image.width) > Double(image.height) * 1.05)

    var headerLines: [RecognizedLine] = []
    var chatLines: [RecognizedLine] = []
    var paneImageBase64: String? = nil
    var paneVisualHash: String? = nil
    var lastAvatarSide: String? = nil

    if isDesktop {
        let inferredWidthPt = winBounds?.width ?? (image.width > 1200 ? Double(image.width) / 2.0 : Double(image.width))
        let inferredHeightPt = winBounds?.height ?? (image.width > 1200 ? Double(image.height) / 2.0 : Double(image.height))
        let geom = detectDesktopChatPane(image: image, windowWidthPt: inferredWidthPt, windowHeightPt: inferredHeightPt)
        // Detached conversations have no session list. Avoid cropping a large detached chat like a main window.
        let startX = isStandaloneChat ? 0.008 : geom.startX
        let paneW = 0.992 - startX
        if !isStandaloneChat, let header = cropNormalized(image, x: startX, y: 0.004, w: paneW, h: geom.headerNormY - 0.004) {
            headerLines = recognizeText(in: downscaleIfNeeded(header, maxWidth: 1400))
        }
        let chatY = geom.headerNormY + 0.002
        let chatH = geom.composerNormY - chatY - 0.004
        if let chatImg = cropNormalized(image, x: startX, y: chatY, w: paneW, h: chatH) {
            chatLines = recognizeText(in: downscaleIfNeeded(chatImg, maxWidth: 1400))
            paneImageBase64 = encodeJPEG(chatImg)
            paneVisualHash = computePaneVisualHash(chatImg)
            lastAvatarSide = detectLastAvatarSide(chatImg)
        }
    } else {
        // Portrait screenshot (e.g. mobile WeChat)
        if let pane = cropNormalized(image, x: 0.0, y: 0.01, w: 1.0, h: 0.89) {
            let all = recognizeText(in: downscaleIfNeeded(pane))
            headerLines = all.filter { $0.midY >= 0.90 }
            chatLines = all.filter { $0.midY < 0.90 }
        }
        if let chatImg = cropNormalized(image, x: 0.0, y: 0.08, w: 1.0, h: 0.82) {
            paneImageBase64 = encodeJPEG(chatImg)
            paneVisualHash = computePaneVisualHash(chatImg)
            lastAvatarSide = detectLastAvatarSide(chatImg)
        }
    }

    var contactName = cleanHeaderName(headerLines, isDesktop: isDesktop || isStandaloneChat)
    if contactName == "未识别联系人" && isStandaloneChat {
        contactName = winName
    }
    let messages = classifyAndMergeMessages(chatLines)
    if isLiveCapture {
        guard !isExcludedWeChatPopup(contactName), contactName != "未识别联系人",
              !messages.isEmpty || lastAvatarSide != nil else {
            captureError("没有识别到聊天，请打开具体对话后再抓取")
            return
        }
    }
    let herTexts = messages.filter { $0.sender == "her" }.map { $0.text }
    let lastHer = herTexts.last ?? ""
    let sigBase = contactName + "|" + herTexts.suffix(3).joined(separator: "||") + "|" + (messages.last?.sender ?? "") + ":" + (messages.last?.text ?? "")
    let sigHash = djb2Hex(sigBase)

    let out = CaptureOutput(
        ok: true,
        error: nil,
        contactName: contactName,
        messages: messages,
        lastHerMessage: lastHer,
        herSignatureHash: sigHash,
        windowBounds: winBounds,
        layout: isDesktop ? "desktop" : "portrait",
        paneImageBase64: paneImageBase64,
        paneVisualHash: paneVisualHash,
        lastAvatarSide: lastAvatarSide
    )
    print(jsonString(out))
}

func sendLeftClick(at point: CGPoint) {
    let src = CGEventSource(stateID: .hidSystemState)
    if let down = CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left),
       let up = CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left) {
        down.post(tap: .cghidEventTap)
        usleep(40_000)
        up.post(tap: .cghidEventTap)
    }
}

func sendKey(keyCode: CGKeyCode, flags: CGEventFlags = []) {
    let src = CGEventSource(stateID: .hidSystemState)
    if let down = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true),
       let up = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false) {
        down.flags = flags
        up.flags = flags
        down.post(tap: .cghidEventTap)
        usleep(30_000)
        up.post(tap: .cghidEventTap)
    }
}

func cmdPaste(text: String, autoSend: Bool) {
    // Always copy to clipboard first so user can still Cmd+V manually if Accessibility isn't granted yet
    let pb = NSPasteboard.general
    pb.clearContents()
    pb.setString(text, forType: .string)
    pb.setString("1", forType: NSPasteboard.PasteboardType("com.ant.wechatwingman.self"))

    guard AXIsProcessTrusted() else {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        print(jsonString(PasteOutput(ok: false, pasted: false, sent: false, error: "已先复制到剪贴板 请在刚弹出的系统设置中勾选微语参谋辅助功能 勾选后即可一键自动填进微信")))
        return
    }
    guard let app = findWeChatApp(), let win = findWeChatMainWindow() else {
        print(jsonString(PasteOutput(ok: false, pasted: false, sent: false, error: "已复制到剪贴板 未找到运行中的微信窗口")))
        return
    }

    app.activate(options: [.activateAllWindows])
    usleep(180_000)

    let isStandaloneChat = win.standalone
    let paneLeftPt = isStandaloneChat ? 0.0 : min(win.bounds.width * 0.54, max(300.0, 314.0))
    let xPos = isStandaloneChat ? (win.bounds.x + win.bounds.width * 0.50) : (win.bounds.x + paneLeftPt + (win.bounds.width - paneLeftPt) * 0.45)
    // Click inside WeChat's white composer text area (~92pt above bottom edge regardless of window height)
    let inputPoint = CGPoint(
        x: xPos,
        y: win.bounds.y + max(win.bounds.height * 0.60, win.bounds.height - 92.0)
    )
    sendLeftClick(at: inputPoint)
    usleep(140_000)

    // Cmd+V (kVK_ANSI_V = 9)
    sendKey(keyCode: 9, flags: .maskCommand)

    var didSend = false
    if autoSend {
        usleep(140_000)
        sendKey(keyCode: 36, flags: [])
        didSend = true
    }

    print(jsonString(PasteOutput(ok: true, pasted: true, sent: didSend, error: nil)))
}

// A WeChat selection can be a small rectangle. Keep the first and last
// bubbles intact, even with no contact header or side bar in the selection.
func readSelection(_ image: CGImage, contact: String) {
    guard image.width >= 70, image.height >= 30, image.width <= 9000, image.height <= 9000 else {
        captureError("请框选包含聊天气泡的区域")
        return
    }
    let lines = recognizeText(in: downscaleIfNeeded(image, maxWidth: 1600))
    let msgs = classifyAndMergeMessages(lines)
    let hash = computePaneVisualHash(image)
    guard !msgs.isEmpty || Set(hash).count > 2,
          let jpeg = encodeJPEG(image, maxWidth: 1100, quality: 0.84) else {
        captureError("截图里没有看到消息，请使用微信聊天工具栏的剪刀截图")
        return
    }
    let name = contact.isEmpty ? "微信截图" : contact
    let cap = CaptureOutput(ok: true, error: nil, contactName: name, messages: msgs,
        lastHerMessage: msgs.last(where: { $0.sender == "her" })?.text ?? "",
        herSignatureHash: djb2Hex(name + hash), windowBounds: nil, layout: "selection",
        paneImageBase64: jpeg, paneVisualHash: hash, lastAvatarSide: nil)
    print(jsonString(cap))
}

struct TextSelectionOutput: Codable {
    let ok: Bool
    let kind: String
    let contactName: String
    let rawText: String
}

struct ClipboardTextOutput: Codable {
    let ok: Bool
    let text: String
    let contactName: String
    let error: String?
}

func cmdReadClipboardText() {
    let pb = NSPasteboard.general
    let types = pb.types ?? []
    if types.contains(where: { $0.rawValue == "com.ant.wechatwingman.self" }) {
        print(jsonString(ClipboardTextOutput(ok: false, text: "", contactName: "", error: "剪贴板中是刚填入的回复 请先在微信里复制对方的聊天内容")))
        return
    }
    let raw = (pb.string(forType: .string) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    if raw.isEmpty {
        print(jsonString(ClipboardTextOutput(ok: false, text: "", contactName: "", error: "剪贴板里还没有聊天文字 请先在微信选中消息按 Command+C 复制")))
        return
    }
    let trimmed = raw.count > 4000 ? String(raw.prefix(4000)) : raw
    let win = findWeChatMainWindow()
    let contact = (win?.standalone == true && !(win?.windowName ?? "").isEmpty) ? (win?.windowName ?? "微信聊天") : "微信聊天"
    print(jsonString(ClipboardTextOutput(ok: true, text: trimmed, contactName: contact, error: nil)))
}

func watchSelections(_ board: NSPasteboard) {
    let parent = getppid()
    var seen = board.changeCount
    let sourceKey = NSPasteboard.PasteboardType("org.nspasteboard.source")
    let imageTypes: [NSPasteboard.PasteboardType] = [.png, .tiff, .init("public.jpeg")]
    let denied = ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType",
                  "org.nspasteboard.AutoGeneratedType", "public.file-url",
                  "com.ant.wechatwingman.self"]
    print("{\"ready\":true}")
    fflush(stdout)
    let timer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { _ in
        if getppid() != parent { exit(0) }
        autoreleasepool {
            let n = board.changeCount
            guard n != seen else { return }
            seen = n
            guard let types = board.types, !types.contains(where: { denied.contains($0.rawValue) }) else { return }
            let source = types.contains(sourceKey) ? (board.string(forType: sourceKey) ?? "") : ""
            let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
            let wechat = "com.tencent.xinWeChat"

            if let kind = board.availableType(from: imageTypes), let win = findWeChatMainWindow() {
                guard source.isEmpty || source == wechat || source == "com.apple.screencaptureui" else { return }
                guard front == wechat || front == "com.ant.wechatwingman" || source == wechat else { return }
                guard board.changeCount == n, let data = board.data(forType: kind), board.changeCount == n,
                      let src = CGImageSourceCreateWithData(data as CFData, nil),
                      let image = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceThumbnailMaxPixelSize: 2800,
                        kCGImageSourceCreateThumbnailWithTransform: true
                      ] as CFDictionary) else { return }
                print("{\"reading\":true,\"kind\":\"image\"}")
                fflush(stdout)
                readSelection(image, contact: win.standalone ? win.windowName : "")
                fflush(stdout)
                return
            }

            guard front == wechat || source == wechat else { return }
            guard board.changeCount == n, let rawText = board.string(forType: .string) else { return }
            let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= 4000 else { return }
            let hasSpaceOrNewline = trimmed.contains(where: { $0.isWhitespace || $0.isNewline })
            if !hasSpaceOrNewline && (trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") || trimmed.hasPrefix("/")) {
                return
            }
            let win = findWeChatMainWindow()
            let contact = (win?.standalone == true && !(win?.windowName ?? "").isEmpty) ? (win?.windowName ?? "微信聊天") : "微信聊天"
            print("{\"reading\":true,\"kind\":\"text\"}")
            fflush(stdout)
            let out = TextSelectionOutput(ok: true, kind: "text", contactName: contact, rawText: trimmed)
            print(jsonString(out))
            fflush(stdout)
        }
    }
    withExtendedLifetime(timer) { RunLoop.main.run() }
}

// MARK: - CLI Dispatch
let args = CommandLine.arguments
if args.count < 2 {
    fputs("Usage: WeChatBridge <status | capture-ocr [--image path] | paste --text <str> [--auto-send]>\n", stderr)
    exit(1)
}

switch args[1] {
case "watch-selections":
    watchSelections(.general)
case "read-clipboard-text":
    cmdReadClipboardText()
case "status":
    cmdStatus()
case "capture-ocr":
    var imgPath: String? = nil
    if let idx = args.firstIndex(of: "--image"), idx + 1 < args.count {
        imgPath = args[idx + 1]
    }
    let allowPrompt = !args.contains("--no-prompt")
    cmdCaptureOCR(imagePath: imgPath, allowPrompt: allowPrompt)
case "paste":
    var text = ""
    if let idx = args.firstIndex(of: "--text"), idx + 1 < args.count {
        text = args[idx + 1]
    }
    let autoSend = args.contains("--auto-send")
    if text.isEmpty {
        print(jsonString(PasteOutput(ok: false, pasted: false, sent: false, error: "文本为空")))
        exit(1)
    }
    cmdPaste(text: text, autoSend: autoSend)
default:
    fputs("Unknown subcommand: \(args[1])\n", stderr)
    exit(1)
}
