import AppKit
import ApplicationServices

func webURL(_ raw: String) -> URL? {
    guard !raw.contains(where: { $0.isWhitespace || $0.isNewline }),
          let url = URL(string: raw), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
          let host = url.host, !host.isEmpty else { return nil }
    return url
}

struct DefaultBrowser {
    static let alias = "default_browser"
    let url: URL
    let bundleID: String

    var name: String {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.localizedName
            ?? url.deletingPathExtension().lastPathComponent
    }

    // Resolve on each command. Looking up a generic web URL avoids site-specific
    // Universal Links and does not open a page or make a network request.
    static func resolve() -> DefaultBrowser? {
        let probe = URL(string: "https://example.com/")!
        guard let url = NSWorkspace.shared.urlForApplication(toOpen: probe),
              let id = Bundle(url: url)?.bundleIdentifier else { return nil }
        return DefaultBrowser(url: url, bundleID: id)
    }
}

func browserWindow(_ pid: pid_t) -> WindowInfo? {
    guard let active = focusedWindow(pid: pid), let frame = axFrame(active) else { return nil }
    return visibleWindows().first { $0.pid == pid && sameFrame($0.frame, frame) }
}

func confirmedAddressField(_ node: AXUIElement, window: AXUIElement) -> Bool {
    guard axString(node, kAXRoleAttribute) == "AXTextField",
          axString(node, kAXSubroleAttribute) != "AXSecureTextField",
          let owner = axChild(node, kAXWindowAttribute), CFEqual(owner, window) else { return false }
    // A web page can set any label on its own form. Require browser chrome.
    var parent = axChild(node, kAXParentAttribute)
    var toolbar = false
    for _ in 0..<16 {
        guard let item = parent else { return false }
        if CFEqual(item, window) { return toolbar }
        guard let role = axString(item, kAXRoleAttribute), role != "AXWebArea" else { return false }
        if role == "AXToolbar" { toolbar = true }
        parent = axChild(item, kAXParentAttribute)
    }
    return false
}

func openInCurrentTab(_ url: URL, pid: pid_t) async {
    let app = AXUIElementCreateApplication(pid)
    guard let window = focusedWindow(pid: pid), CGPreflightPostEventAccess(), isHudAlive(hudSend("CHECK"))
    else { fail("Focus the requested browser first, or use same_tab=false.") }
    hotkey("cmd+l")
    for _ in 0..<12 {
        try? await Task.sleep(nanoseconds: 40_000_000)
        guard let current = focusedWindow(pid: pid), CFEqual(current, window), isHudAlive(hudSend("CHECK"))
        else { fail("Browser focus changed. No URL entered.") }
        guard let field = axChild(app, kAXFocusedUIElementAttribute),
              confirmedAddressField(field, window: window) else { continue }
        // Target the specific AX node. Never send the address to the global keyboard.
        guard let active = axChild(app, kAXFocusedUIElementAttribute), CFEqual(field, active),
              AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, url.absoluteString as CFString) == .success,
              axString(field, kAXValueAttribute) == url.absoluteString,
              let focused = focusedWindow(pid: pid), CFEqual(window, focused),
              let selected = axChild(app, kAXFocusedUIElementAttribute), CFEqual(selected, field),
              isHudAlive(hudSend("CHECK")),
              AXUIElementPerformAction(field, kAXConfirmAction as CFString) == .success
        else { fail("Same-tab navigation unconfirmed. Inspect the browser before retrying.") }
        return
    }
    fail("Could not confirm a browser toolbar field. No URL entered. Use same_tab=false.")
}

func openBrowser(_ cli: CLI, scopePath: String?) async {
    guard let raw = cli.positional.first, let url = webURL(raw) else { fail("Provide an absolute HTTP(S) URL.") }
    guard let target = DefaultBrowser.resolve() else {
        fail("No default web browser found in macOS. No URL opened.")
    }
    let display = resolveDisplay(cli.opt("--display"))
    hudSetDisplay(display.id)
    hudStatus("action", "Opening in browser")
    let browser: NSRunningApplication
    if cli.has("--same-tab") {
        guard let active = NSWorkspace.shared.frontmostApplication, active.bundleIdentifier == target.bundleID else {
            fail("The macOS default browser is not focused. No input sent. Use same_tab=false.")
        }
        browser = active
        await openInCurrentTab(url, pid: active.processIdentifier)
    } else {
        do {
            browser = try await NSWorkspace.shared.open([url], withApplicationAt: target.url,
                                                        configuration: NSWorkspace.OpenConfiguration())
        } catch { fail("macOS could not open the URL in that browser.") }
    }
    guard browser.bundleIdentifier == target.bundleID else { fail("Unexpected URL handler. Inspect before continuing.") }
    let pid = browser.processIdentifier
    for _ in 0..<40 {
        try? await Task.sleep(nanoseconds: 75_000_000)
        guard isHudAlive(hudSend("CHECK")) else { fail("HUD lost or stopped.") }
        guard browserWindow(pid) != nil else { continue }
        moveWindowToDisplay(pid: pid, target: display)
        guard let window = browserWindow(pid), let actual = displayContaining(rect: window.frame) else { continue }
        SearchScope(displayID: actual.id, window: window).save(to: scopePath)
        hudSetDisplay(actual.id)
        hudStatus("thinking", "Thinking")
        print("URL dispatched | \(window.owner) wid=\(window.wid) display=\(actual.index). Page load unverified. Continue with app=default_browser and window_id=\(window.wid).")
        return
    }
    fail("URL dispatched but browser focus unconfirmed. Inspect before reopening.")
}
