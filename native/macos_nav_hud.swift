import AppKit
import Carbon
import Darwin
import Foundation
import QuartzCore

let SOCKET_PATH = "/tmp/macos_nav_hud.sock"

// MARK: - Unix Domain Socket Client (for CLI subcommands)

func sendSocketMessage(_ msg: String) -> String? {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    defer { close(fd) }

    var tv = timeval(tv_sec: 1, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = SOCKET_PATH.utf8CString
    guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
    withUnsafeMutableBytes(of: &addr.sun_path) { buf in
        pathBytes.withUnsafeBytes { src in
            buf.copyMemory(from: src)
        }
    }

    let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
    let res = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, addrLen)
        }
    }
    guard res == 0 else { return nil }

    let payload = msg.hasSuffix("\n") ? msg : msg + "\n"
    _ = payload.withCString { ptr in
        send(fd, ptr, strlen(ptr), 0)
    }

    var buf = [CChar](repeating: 0, count: 256)
    let n = recv(fd, &buf, buf.count - 1, 0)
    if n > 0 {
        buf[n] = 0
        return String(cString: buf).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return ""
}

// MARK: - Phase Theme

struct PhaseTheme {
    let label: String
    let primary: NSColor
    let secondary: NSColor
    let textColor: NSColor
}

func theme(for phase: String) -> PhaseTheme {
    switch phase.lowercased() {
    case "vision", "ocr", "shot":
        return PhaseTheme(
            label: "AI · VISION",
            primary: NSColor(calibratedRed: 0.00, green: 0.92, blue: 1.00, alpha: 1.0),
            secondary: NSColor(calibratedRed: 0.00, green: 0.35, blue: 1.00, alpha: 1.0),
            textColor: NSColor(calibratedRed: 0.00, green: 0.45, blue: 0.85, alpha: 1.0)
        )
    case "action", "click", "move":
        return PhaseTheme(
            label: "AI · ACTION",
            primary: NSColor(calibratedRed: 1.00, green: 0.05, blue: 0.62, alpha: 1.0),
            secondary: NSColor(calibratedRed: 1.00, green: 0.44, blue: 0.00, alpha: 1.0),
            textColor: NSColor(calibratedRed: 0.82, green: 0.05, blue: 0.48, alpha: 1.0)
        )
    case "typing", "type":
        return PhaseTheme(
            label: "AI · TYPING",
            primary: NSColor(calibratedRed: 0.00, green: 0.90, blue: 0.45, alpha: 1.0),
            secondary: NSColor(calibratedRed: 0.00, green: 0.78, blue: 0.85, alpha: 1.0),
            textColor: NSColor(calibratedRed: 0.00, green: 0.56, blue: 0.32, alpha: 1.0)
        )
    case "abort", "error":
        return PhaseTheme(
            label: "STOPPED",
            primary: NSColor(calibratedRed: 1.00, green: 0.08, blue: 0.18, alpha: 1.0),
            secondary: NSColor(calibratedRed: 1.00, green: 0.36, blue: 0.00, alpha: 1.0),
            textColor: NSColor(calibratedRed: 0.85, green: 0.08, blue: 0.16, alpha: 1.0)
        )
    case "thinking":
        return PhaseTheme(
            label: "AI · THINKING",
            primary: NSColor(calibratedRed: 0.52, green: 0.18, blue: 1.00, alpha: 1.0),
            secondary: NSColor(calibratedRed: 0.00, green: 0.76, blue: 1.00, alpha: 1.0),
            textColor: NSColor(calibratedRed: 0.42, green: 0.15, blue: 0.88, alpha: 1.0)
        )
    default: // idle / active
        return PhaseTheme(
            label: "AI · ACTIVE",
            primary: NSColor(calibratedRed: 0.52, green: 0.18, blue: 1.00, alpha: 1.0),
            secondary: NSColor(calibratedRed: 0.00, green: 0.76, blue: 1.00, alpha: 1.0),
            textColor: NSColor(calibratedRed: 0.42, green: 0.15, blue: 0.88, alpha: 1.0)
        )
    }
}

// MARK: - Vivid Inward-Feathered Glowing Border View

class GlowBorderView: NSView {
    private let topGlow = CAGradientLayer()
    private let bottomGlow = CAGradientLayer()
    private let leftGlow = CAGradientLayer()
    private let rightGlow = CAGradientLayer()
    private let glowDepth: CGFloat = 82.0
    private var currentTheme = theme(for: "thinking")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        // Pure soft inward-feathered glow (zero solid rim line)
        topGlow.startPoint = CGPoint(x: 0.5, y: 1.0)
        topGlow.endPoint = CGPoint(x: 0.5, y: 0.0)

        bottomGlow.startPoint = CGPoint(x: 0.5, y: 0.0)
        bottomGlow.endPoint = CGPoint(x: 0.5, y: 1.0)

        leftGlow.startPoint = CGPoint(x: 0.0, y: 0.5)
        leftGlow.endPoint = CGPoint(x: 1.0, y: 0.5)

        rightGlow.startPoint = CGPoint(x: 1.0, y: 0.5)
        rightGlow.endPoint = CGPoint(x: 0.0, y: 0.5)

        for g in [topGlow, bottomGlow, leftGlow, rightGlow] {
            g.locations = [0.0, 0.18, 0.42, 0.72, 1.0]
            layer?.addSublayer(g)
        }

        updateLayerFrames()
        applyTheme(currentTheme)
        startAnimations()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateLayerFrames()
    }

    override func layout() {
        super.layout()
        updateLayerFrames()
    }

    private func updateLayerFrames() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let w = bounds.width
        let h = bounds.height
        let d = glowDepth

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        topGlow.frame = CGRect(x: 0, y: h - d, width: w, height: d)
        bottomGlow.frame = CGRect(x: 0, y: 0, width: w, height: d)
        leftGlow.frame = CGRect(x: 0, y: 0, width: d, height: h)
        rightGlow.frame = CGRect(x: w - d, y: 0, width: d, height: h)
        CATransaction.commit()
    }

    private func featherColors(for c: NSColor) -> [CGColor] {
        return [
            c.withAlphaComponent(0.90).cgColor,
            c.withAlphaComponent(0.52).cgColor,
            c.withAlphaComponent(0.20).cgColor,
            c.withAlphaComponent(0.05).cgColor,
            c.withAlphaComponent(0.00).cgColor,
        ]
    }

    func applyTheme(_ t: PhaseTheme) {
        currentTheme = t
        let colors = featherColors(for: t.primary)

        CATransaction.begin()
        CATransaction.setAnimationDuration(0.35)
        topGlow.colors = colors
        bottomGlow.colors = colors
        leftGlow.colors = colors
        rightGlow.colors = colors
        CATransaction.commit()
    }

    private func startAnimations() {
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 0.55
        pulse.toValue = 1.0
        pulse.duration = 1.1
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        layer?.add(pulse, forKey: "breathPulse")
    }
}

// MARK: - Floating Bottom-Right Crisp White Status Card

class StatusPillView: NSView {
    private let cardView = NSView()
    private let dot = NSView()
    private let phaseLabel = NSTextField(labelWithString: "AI · THINKING")
    private let msgLabel = NSTextField(labelWithString: "Thinking...")
    private let hintLabel = NSTextField(labelWithString: "Press Esc × 2 to stop")
    private var dotsTimer: Timer?
    private var dotStep = 0
    private var baseMessage = "Thinking"
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.28
        layer?.shadowRadius = 18
        layer?.shadowOffset = CGSize(width: 0, height: -4)

        cardView.wantsLayer = true
        cardView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.97).cgColor
        cardView.layer?.cornerRadius = 16
        cardView.layer?.masksToBounds = true
        cardView.layer?.borderWidth = 2.0
        cardView.layer?.borderColor = NSColor(calibratedRed: 0.42, green: 0.15, blue: 0.88, alpha: 0.85).cgColor
        cardView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(cardView)

        dot.wantsLayer = true
        dot.layer?.cornerRadius = 5
        dot.translatesAutoresizingMaskIntoConstraints = false

        phaseLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .heavy)
        phaseLabel.translatesAutoresizingMaskIntoConstraints = false

        msgLabel.font = NSFont.systemFont(ofSize: 13.5, weight: .semibold)
        msgLabel.textColor = NSColor(calibratedRed: 0.08, green: 0.10, blue: 0.15, alpha: 1.0)
        msgLabel.lineBreakMode = .byTruncatingTail
        msgLabel.maximumNumberOfLines = 2
        msgLabel.translatesAutoresizingMaskIntoConstraints = false

        hintLabel.font = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .medium)
        hintLabel.textColor = NSColor(calibratedRed: 0.42, green: 0.45, blue: 0.52, alpha: 1.0)
        hintLabel.translatesAutoresizingMaskIntoConstraints = false

        cardView.addSubview(dot)
        cardView.addSubview(phaseLabel)
        cardView.addSubview(msgLabel)
        cardView.addSubview(hintLabel)

        NSLayoutConstraint.activate([
            cardView.leadingAnchor.constraint(equalTo: leadingAnchor),
            cardView.trailingAnchor.constraint(equalTo: trailingAnchor),
            cardView.topAnchor.constraint(equalTo: topAnchor),
            cardView.bottomAnchor.constraint(equalTo: bottomAnchor),

            dot.leadingAnchor.constraint(equalTo: cardView.leadingAnchor, constant: 14),
            dot.topAnchor.constraint(equalTo: cardView.topAnchor, constant: 15),
            dot.widthAnchor.constraint(equalToConstant: 10),
            dot.heightAnchor.constraint(equalToConstant: 10),

            phaseLabel.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 8),
            phaseLabel.centerYAnchor.constraint(equalTo: dot.centerYAnchor),
            phaseLabel.trailingAnchor.constraint(lessThanOrEqualTo: cardView.trailingAnchor, constant: -14),

            msgLabel.leadingAnchor.constraint(equalTo: cardView.leadingAnchor, constant: 14),
            msgLabel.trailingAnchor.constraint(equalTo: cardView.trailingAnchor, constant: -14),
            msgLabel.topAnchor.constraint(equalTo: phaseLabel.bottomAnchor, constant: 5),

            hintLabel.leadingAnchor.constraint(equalTo: cardView.leadingAnchor, constant: 14),
            hintLabel.trailingAnchor.constraint(equalTo: cardView.trailingAnchor, constant: -14),
            hintLabel.topAnchor.constraint(equalTo: msgLabel.bottomAnchor, constant: 6),
            hintLabel.bottomAnchor.constraint(equalTo: cardView.bottomAnchor, constant: -11),
        ])

        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 0.35
        pulse.toValue = 1.0
        pulse.duration = 0.75
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        dot.layer?.add(pulse, forKey: "dotPulse")

        update(phase: "thinking", message: "Thinking")
    }

    required init?(coder: NSCoder) { fatalError() }

    func update(phase: String, message: String) {
        dotsTimer?.invalidate()
        dotsTimer = nil

        let t = theme(for: phase)
        phaseLabel.stringValue = t.label
        phaseLabel.textColor = t.textColor
        dot.layer?.backgroundColor = t.primary.cgColor
        cardView.layer?.borderColor = t.primary.withAlphaComponent(0.90).cgColor

        if phase.lowercased() == "thinking" {
            let trimmed = message.trimmingCharacters(in: CharacterSet(charactersIn: ".… "))
            baseMessage = trimmed.isEmpty ? "Thinking" : trimmed
            dotStep = 1
            msgLabel.stringValue = "\(baseMessage)."
            dotsTimer = Timer.scheduledTimer(withTimeInterval: 0.42, repeats: true) { [weak self] _ in
                guard let self = self else { return }
                self.dotStep = (self.dotStep % 3) + 1
                self.msgLabel.stringValue = self.baseMessage + String(repeating: ".", count: self.dotStep)
            }
        } else {
            msgLabel.stringValue = message
        }
    }
}

// MARK: - HUD Daemon Controller

class HUDController: NSObject, NSApplicationDelegate {
    private var window: NSWindow!
    private var borderView: GlowBorderView!
    private var pillView: StatusPillView!
    private var serverFD: Int32 = -1
    private var lastEscTime: TimeInterval = 0
    private var lastActivityTime: TimeInterval = Date().timeIntervalSince1970
    private var idleTimeout: TimeInterval
    private let stateLock = NSLock()
    private var aborted = false
    private var borderVisible = false
    private var globalMonitor: Any?
    private var localMonitor: Any?

    private var displaySpec: String = "auto"

    init(idleTimeout: TimeInterval, displaySpec: String = "auto") {
        self.idleTimeout = idleTimeout
        self.displaySpec = displaySpec
    }

    private func screenDisplayID(_ s: NSScreen) -> CGDirectDisplayID {
        if let n = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
            return CGDirectDisplayID(n.uint32Value)
        }
        return CGMainDisplayID()
    }

    private func resolveScreen(_ spec: String) -> NSScreen {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return NSScreen.main! }
        let lower = spec.lowercased()

        if lower.hasPrefix("id:"), let rawId = UInt32(lower.dropFirst(3)) {
            if let match = screens.first(where: { screenDisplayID($0) == CGDirectDisplayID(rawId) }) {
                return match
            }
        }
        if let idx = Int(lower), idx >= 1 {
            var ids = [CGDirectDisplayID](repeating: 0, count: 16)
            var count: UInt32 = 0
            if CGGetActiveDisplayList(16, &ids, &count) == .success, idx <= Int(count) {
                let targetId = ids[idx - 1]
                if let match = screens.first(where: { screenDisplayID($0) == targetId }) {
                    return match
                }
            }
        }
        if lower == "builtin" || lower == "main" {
            if let bi = screens.first(where: { CGDisplayIsBuiltin(screenDisplayID($0)) != 0 }) {
                return bi
            }
            return NSScreen.main ?? screens[0]
        }
        // "auto" or "external": prefer first external display when connected
        if let ext = screens.first(where: { CGDisplayIsBuiltin(screenDisplayID($0)) == 0 }) {
            return ext
        }
        return NSScreen.main ?? screens[0]
    }

    private func moveToScreen(_ spec: String) {
        displaySpec = spec
        let screen = resolveScreen(spec)
        let frame = screen.frame
        window.setFrame(frame, display: true)
        let pillWidth: CGFloat = 330
        let pillHeight: CGFloat = 86
        let margin: CGFloat = 24
        pillView.frame = NSRect(
            x: frame.width - pillWidth - margin,
            y: margin + 52,
            width: pillWidth,
            height: pillHeight
        )
        borderView.frame = NSRect(origin: .zero, size: frame.size)
        window.orderFrontRegardless()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let screen = resolveScreen(displaySpec)
        let frame = screen.frame

        window = NSWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)))
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.sharingType = .none // Invisible to screencapture / OCR!
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        let root = NSView(frame: NSRect(origin: .zero, size: frame.size))
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor.clear.cgColor

        borderView = GlowBorderView(frame: root.bounds)
        borderView.autoresizingMask = [.width, .height]
        root.addSubview(borderView)

        let pillWidth: CGFloat = 330
        let pillHeight: CGFloat = 86
        let margin: CGFloat = 24
        pillView = StatusPillView(frame: NSRect(
            x: frame.width - pillWidth - margin,
            y: margin + 52, // Slightly above Dock
            width: pillWidth,
            height: pillHeight
        ))
        root.addSubview(pillView)

        window.contentView = root
        window.orderFrontRegardless()

        stateLock.lock()
        borderVisible = window.isVisible && window.alphaValue > 0.1
        stateLock.unlock()

        installEscMonitor()
        startSocketServer()
        startIdleTimer()
    }

    private func installEscMonitor() {
        let handler: (NSEvent) -> Void = { [weak self] ev in
            guard let self = self, ev.keyCode == 53 else { return } // 53 = Escape
            let now = Date().timeIntervalSince1970
            if now - self.lastEscTime < 0.55 {
                self.triggerEmergencyStop()
            }
            self.lastEscTime = now
        }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: handler)
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { ev in
            handler(ev)
            return ev
        }
    }

    private func triggerEmergencyStop() {
        stateLock.lock()
        let already = aborted
        aborted = true
        stateLock.unlock()
        if already { return }

        // Kill any active macos-nav command immediately
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        p.arguments = ["-x", "macos-nav"]
        try? p.run()

        DispatchQueue.main.async {
            let t = theme(for: "abort")
            self.borderView.applyTheme(t)
            self.pillView.update(phase: "abort", message: "Emergency stop (Esc × 2) — aborted")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                self.shutdown()
            }
        }
    }

    private func startIdleTimer() {
        Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            if Date().timeIntervalSince1970 - self.lastActivityTime > self.idleTimeout {
                self.shutdown()
            }
        }
    }

    private func startSocketServer() {
        unlink(SOCKET_PATH)
        serverFD = socket(AF_UNIX, SOCK_STREAM, 0)
        guard serverFD >= 0 else {
            fputs("error: failed to create unix socket\n", stderr)
            exit(1)
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = SOCKET_PATH.utf8CString
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            pathBytes.withUnsafeBytes { src in
                buf.copyMemory(from: src)
            }
        }
        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(serverFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindRes == 0, Darwin.listen(serverFD, 16) == 0 else {
            fputs("error: failed to bind/listen on \(SOCKET_PATH)\n", stderr)
            exit(1)
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            while self.serverFD >= 0 {
                let clientFD = accept(self.serverFD, nil, nil)
                if clientFD < 0 { break }
                self.handleClient(clientFD)
            }
        }
    }

    private func handleClient(_ fd: Int32) {
        defer { close(fd) }
        var buf = [CChar](repeating: 0, count: 1024)
        let n = recv(fd, &buf, buf.count - 1, 0)
        guard n > 0 else { return }
        buf[n] = 0
        let line = String(cString: buf).trimmingCharacters(in: .whitespacesAndNewlines)
        lastActivityTime = Date().timeIntervalSince1970

        stateLock.lock()
        let isAborted = aborted
        let isVisible = borderVisible
        stateLock.unlock()

        if line == "CHECK" {
            let reply: String
            if isAborted {
                reply = "ABORT\n"
            } else if isVisible {
                reply = "ALIVE|\(ProcessInfo.processInfo.processIdentifier)\n"
            } else {
                reply = "NO_BORDER\n"
            }
            _ = reply.withCString { send(fd, $0, strlen($0), 0) }
            return
        }

        if line == "RESET" {
            stateLock.lock()
            aborted = false
            stateLock.unlock()
            DispatchQueue.main.async {
                self.borderView.applyTheme(theme(for: "thinking"))
                self.pillView.update(phase: "thinking", message: "Ready")
            }
            let reply = "OK\n"
            _ = reply.withCString { send(fd, $0, strlen($0), 0) }
            return
        }

        if line == "STOP" {
            let reply = "BYE\n"
            _ = reply.withCString { send(fd, $0, strlen($0), 0) }
            DispatchQueue.main.async { self.shutdown() }
            return
        }

        if line.hasPrefix("STATUS|") {
            let parts = line.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
            let phase = parts.count > 1 ? String(parts[1]) : "thinking"
            let msg = parts.count > 2 ? String(parts[2]) : ""
            if !isAborted {
                DispatchQueue.main.async {
                    self.borderView.applyTheme(theme(for: phase))
                    self.pillView.update(phase: phase, message: msg)
                }
            }
            let reply = isAborted ? "ABORT\n" : "OK\n"
            _ = reply.withCString { send(fd, $0, strlen($0), 0) }
            return
        }

        if line.hasPrefix("DISPLAY|") {
            let spec = String(line.dropFirst("DISPLAY|".count))
            if !spec.isEmpty {
                DispatchQueue.main.async {
                    self.moveToScreen(spec)
                }
            }
            let reply = "OK\n"
            _ = reply.withCString { send(fd, $0, strlen($0), 0) }
            return
        }

        let reply = "OK\n"
        _ = reply.withCString { send(fd, $0, strlen($0), 0) }
    }

    func shutdown() {
        stateLock.lock()
        borderVisible = false
        stateLock.unlock()
        if serverFD >= 0 {
            close(serverFD)
            serverFD = -1
        }
        unlink(SOCKET_PATH)
        if let m = globalMonitor { NSEvent.removeMonitor(m) }
        if let m = localMonitor { NSEvent.removeMonitor(m) }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.28
            self.window?.animator().alphaValue = 0.0
        }, completionHandler: {
            NSApp.terminate(nil)
        })
    }
}

// MARK: - CLI Entrypoint

func printUsage() {
    print("""
    macos-nav-hud — MacosNav border glow + status pill + Esc×2 emergency stop (Unix Domain Socket)

    Commands:
      start [--bg] [--timeout 18] [--display auto|external|builtin|1|2]  Start HUD overlay (listens on \(SOCKET_PATH))
      say <message> [--phase thinking|vision|action|typing|idle]
      status                                 Print OK, ABORT, or OFF
      reset                                  Clear abort state
      stop                                   Close HUD overlay
    """)
}

let args = Array(CommandLine.arguments.dropFirst())
if args.isEmpty || args.contains("-h") || args.contains("--help") {
    printUsage()
    exit(0)
}

switch args[0] {
case "start":
    let rest = Array(args.dropFirst())
    if rest.contains("--bg") {
        // Already running?
        if let reply = sendSocketMessage("CHECK"), reply.hasPrefix("ALIVE|") {
            print("HUD already running (\(reply))")
            exit(0)
        }
        let exe = CommandLine.arguments[0]
        var childArgs = ["start"]
        if let idx = rest.firstIndex(of: "--timeout"), idx + 1 < rest.count {
            childArgs += ["--timeout", rest[idx + 1]]
        }
        if let idx = rest.firstIndex(of: "--display"), idx + 1 < rest.count {
            childArgs += ["--display", rest[idx + 1]]
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: exe)
        proc.arguments = childArgs
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try? proc.run()

        // Wait up to 2.5s for border window to be visible & socket ready
        for _ in 0..<50 {
            usleep(50_000)
            if let reply = sendSocketMessage("CHECK"), reply.hasPrefix("ALIVE|") {
                print("HUD started (\(reply), socket=\(SOCKET_PATH))")
                exit(0)
            }
        }
        fputs("error: HUD border failed to start\n", stderr)
        exit(1)
    }

    var timeout: TimeInterval = 18
    if let idx = rest.firstIndex(of: "--timeout"), idx + 1 < rest.count, let t = Double(rest[idx + 1]) {
        timeout = max(3, t)
    }
    var displaySpec = "auto"
    if let idx = rest.firstIndex(of: "--display"), idx + 1 < rest.count {
        displaySpec = rest[idx + 1]
    }
    signal(SIGTERM) { _ in
        unlink(SOCKET_PATH)
        exit(0)
    }
    signal(SIGINT) { _ in
        unlink(SOCKET_PATH)
        exit(0)
    }

    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let controller = HUDController(idleTimeout: timeout, displaySpec: displaySpec)
    app.delegate = controller
    app.run()

case "say":
    let rest = Array(args.dropFirst())
    var phase = "thinking"
    var msgParts: [String] = []
    var i = 0
    while i < rest.count {
        if rest[i] == "--phase", i + 1 < rest.count {
            phase = rest[i + 1]
            i += 2
        } else {
            msgParts.append(rest[i])
            i += 1
        }
    }
    let msg = msgParts.joined(separator: " ")
    if let reply = sendSocketMessage("STATUS|\(phase)|\(msg)") {
        print(reply)
    } else {
        fputs("HUD not running\n", stderr)
        exit(1)
    }

case "status":
    if let reply = sendSocketMessage("CHECK") {
        print(reply)
    } else {
        print("OFF")
    }

case "reset":
    if let reply = sendSocketMessage("RESET") {
        print(reply)
    } else {
        print("OFF")
    }

case "stop":
    if let reply = sendSocketMessage("STOP") {
        print(reply)
    } else {
        unlink(SOCKET_PATH)
        print("OFF")
    }

default:
    printUsage()
    exit(1)
}
