import AppKit
import ApplicationServices

func webURL(_ raw: String) -> URL? {
    guard !raw.contains(where: { $0.isWhitespace || $0.isNewline }),
          let url = URL(string: raw), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
          let host = url.host, !host.isEmpty else { return nil }
    return url
}

func browserApplication(_ requested: String?) -> URL? {
    // Use the generic HTTPS handler list, not a site-specific Universal Link.
    let probe = URL(string: "https://example.com/")!
    let ws = NSWorkspace.shared
    let matches = ws.urlsForApplications(toOpen: probe).filter { url in
        let bundle = Bundle(url: url)
        let names = [url.deletingPathExtension().lastPathComponent,
                     bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String,
                     bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String,
                     bundle?.bundleIdentifier]
        return names.compactMap { $0 }.contains { matchesLabel($0, requested ?? "Zen") }
    }
    if matches.count == 1 { return matches[0] }
    return requested == nil ? ws.urlForApplication(toOpen: probe) : nil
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
    guard let application = browserApplication(cli.opt("--app")),
          let bundleID = Bundle(url: application)?.bundleIdentifier else {
        fail("Browser not found or ambiguous. Use its exact installed name or bundle ID.")
    }
    let display = resolveDisplay(cli.opt("--display"))
    hudSetDisplay(display.id)
    hudStatus("action", "Opening in browser")
    let browser: NSRunningApplication
    if cli.has("--same-tab") {
        guard let active = NSWorkspace.shared.frontmostApplication, active.bundleIdentifier == bundleID else {
            fail("Requested browser is not focused. No input sent. Use same_tab=false.")
        }
        browser = active
        await openInCurrentTab(url, pid: active.processIdentifier)
    } else {
        do {
            browser = try await NSWorkspace.shared.open([url], withApplicationAt: application,
                                                        configuration: NSWorkspace.OpenConfiguration())
        } catch { fail("macOS could not open the URL in that browser.") }
    }
    guard browser.bundleIdentifier == bundleID else { fail("Unexpected URL handler. Inspect before continuing.") }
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
        print("URL dispatched | \(window.owner) wid=\(window.wid) display=\(actual.index). Page load unverified. Use macos_review for a review or macos_shot for a specific control.")
        return
    }
    fail("URL dispatched but browser focus unconfirmed. Inspect before reopening.")
}
