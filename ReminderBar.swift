import Cocoa

// Menu bar app: shows PRs awaiting your review (via gh) and sends a daily 8am notification.

struct PR {
    let number: Int
    let title: String
    let url: String
    let repo: String
    let author: String
    let isDraft: Bool
    let tag: String?  // nil = review requested; otherwise why it's still on your plate
}

let notifyHour = 8
let refreshInterval: TimeInterval = 10 * 60

func findGH() -> String? {
    ["/opt/homebrew/bin/gh", "/usr/local/bin/gh", "/usr/bin/gh"]
        .first { FileManager.default.isExecutableFile(atPath: $0) }
}

let errOther = 2        // unknown gh failure
let errUnreachable = 10 // network: can't reach or blocked from GitHub
let errAuth = 11        // gh itself is logged out / token invalid

func classify(_ stderr: String) -> Int {
    let s = stderr.lowercased()
    // Check "blocked" signals first: no network/VPN shows up as connection failures,
    // and IP-allow-list/SAML enforcement shows up as 403s.
    let blocked = ["error connecting", "dial tcp", "i/o timeout", "no such host", "connection refused",
                   "connection reset", "network is unreachable", "timed out", "timeout", "tls", "x509",
                   "proxyconnect", "eof", "offline", "ip allow list", "allow list", "saml", "http 403", "http 502", "http 503"]
    if blocked.contains(where: s.contains) { return errUnreachable }
    let auth = ["http 401", "bad credentials", "gh auth login", "not logged in", "authentication", "token"]
    if auth.contains(where: s.contains) { return errAuth }
    return errOther
}

func friendly(_ stderr: String) -> String {
    switch classify(stderr) {
    case errUnreachable: return "Can't reach GitHub. Check your network/VPN connection."
    case errAuth: return "gh is not authenticated. Run: gh auth login"
    default: return stderr
    }
}

// `gh search` is eventually consistent and can drop a PR from one result and return it in
// the next, so never forget a URL the moment it is missing. Each entry stores the last time
// the PR was live; live PRs get refreshed, and only ones absent for 3+ days are dropped.
func keepLive(_ m: [String: Double], live: Set<String>) -> [String: Double] {
    let now = Date().timeIntervalSince1970
    var out: [String: Double] = [:]
    for (url, last) in m {
        if live.contains(url) { out[url] = now }
        else if now - last < 3 * 86400 { out[url] = last }
    }
    return out
}

func fetchPRs() -> Result<[PR], Error> {
    guard let gh = findGH() else {
        return .failure(NSError(domain: "reminderbar", code: 1, userInfo: [NSLocalizedDescriptionKey: "gh not found"]))
    }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: gh)
    // GitHub drops you from "review requested" the moment you submit ANY review (even one
    // comment), so also fetch open PRs you've reviewed and look at your latest review's state.
    let frag = """
      ... on PullRequest {
        url number title isDraft
        repository { nameWithOwner }
        author { login }
        viewerLatestReview { state submittedAt }
        commits(last: 1) { nodes { commit { committedDate } } }
      }
    """
    let query = """
    query {
      requested: search(query: "is:pr is:open review-requested:@me", type: ISSUE, first: 100) { nodes { \(frag) } }
      reviewed: search(query: "is:pr is:open reviewed-by:@me -author:@me", type: ISSUE, first: 100) { nodes { \(frag) } }
    }
    """
    p.arguments = ["api", "graphql", "-f", "query=" + query]
    let out = Pipe(), err = Pipe()
    p.standardOutput = out
    p.standardError = err
    do { try p.run() } catch { return .failure(error) }
    // When GitHub is unreachable, connections often hang rather than fail; don't wait forever.
    var timedOut = false
    DispatchQueue.global().asyncAfter(deadline: .now() + 30) {
        if p.isRunning { timedOut = true; p.terminate() }
    }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    let errData = err.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    if timedOut {
        return .failure(NSError(domain: "reminderbar", code: errUnreachable, userInfo: [NSLocalizedDescriptionKey: "GitHub timed out. Check your network/VPN connection."]))
    }
    guard p.terminationStatus == 0 else {
        let msg = (String(data: errData, encoding: .utf8) ?? "gh failed").trimmingCharacters(in: .whitespacesAndNewlines)
        return .failure(NSError(domain: "reminderbar", code: classify(msg), userInfo: [NSLocalizedDescriptionKey: friendly(msg)]))
    }
    guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let dataObj = root["data"] as? [String: Any] else {
        let msg = String(data: data, encoding: .utf8) ?? "bad JSON from gh"
        return .failure(NSError(domain: "reminderbar", code: classify(msg), userInfo: [NSLocalizedDescriptionKey: friendly(msg)]))
    }
    func parse(_ key: String, tagger: ([String: Any]) -> String??) -> [PR] {
        let nodes = (dataObj[key] as? [String: Any])?["nodes"] as? [[String: Any]] ?? []
        return nodes.compactMap { d -> PR? in
            guard let url = d["url"] as? String, let tag = tagger(d) else { return nil }
            return PR(number: d["number"] as? Int ?? 0,
                      title: d["title"] as? String ?? "",
                      url: url,
                      repo: (d["repository"] as? [String: Any])?["nameWithOwner"] as? String ?? "",
                      author: (d["author"] as? [String: Any])?["login"] as? String ?? "?",
                      isDraft: d["isDraft"] as? Bool ?? false,
                      tag: tag)
        }
    }
    var prs = parse("requested") { _ in .some(nil) }
    let requestedURLs = Set(prs.map { $0.url })
    // Reviewed PRs that still need you: you only commented, or you asked for changes and
    // the author has pushed since. Approved PRs are done.
    prs += parse("reviewed") { d in
        guard let r = d["viewerLatestReview"] as? [String: Any], let state = r["state"] as? String else { return nil }
        if let u = d["url"] as? String, requestedURLs.contains(u) { return nil }
        switch state {
        case "COMMENTED": return .some("you commented")
        case "CHANGES_REQUESTED":
            let last = (((d["commits"] as? [String: Any])?["nodes"] as? [[String: Any]])?.last?["commit"] as? [String: Any])?["committedDate"] as? String
            if let last = last, let at = r["submittedAt"] as? String, last > at { return .some("new commits since your review") }
            return nil
        default: return nil
        }
    }
    return .success(prs)
}

func notify(title: String, body: String) {
    func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    p.arguments = ["-e", "display notification \"\(esc(body))\" with title \"\(esc(title))\""]
    try? p.run()
}

final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    var prs: [PR] = []
    var error: String?
    var errorCode = 0
    var lastUpdated: Date?  // last successful fetch
    let defaults = UserDefaults.standard
    var refreshing = false

    func applicationDidFinishLaunching(_ n: Notification) {
        item.button?.title = "PR …"
        rebuildMenu()
        refresh()
        Timer.scheduledTimer(withTimeInterval: refreshInterval, repeats: true) { [weak self] _ in self?.refresh() }
        // Check every minute so a missed 8am (asleep/not running) fires as soon as possible that day.
        Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in self?.tick() }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.refresh()
        }
    }

    // Only reviewable PRs (non-draft) count toward the badge and notification.
    var active: [PR] { visible.filter { !$0.isDraft } }

    // Dismissed PRs ("assigned to me, but not really mine"), persisted by URL.
    var dismissed: [String: Double] {
        get { defaults.dictionary(forKey: "dismissed") as? [String: Double] ?? [:] }
        set { defaults.set(newValue, forKey: "dismissed") }
    }
    // "Seen" = review-requested PRs you've already had a chance to look at (menu opened).
    // Anything active and not in here is new and triggers the menu bar alert.
    // url -> last time it was live in the search results (used for expiry, see keepLive).
    var seen: [String: Double]? {
        get { defaults.dictionary(forKey: "seenAt") as? [String: Double] }
        set { defaults.set(newValue, forKey: "seenAt") }
    }
    var unseen: Set<String> { Set(active.filter { $0.tag == nil }.map { $0.url }).subtracting((seen ?? [:]).keys) }

    func updateTitle() {
        guard let b = item.button else { return }
        if error != nil { b.title = "PR ⚠︎"; return }
        let n = active.count
        if unseen.isEmpty {
            b.title = "PR \(n)"  // setting title also clears any attributed (red) title
        } else {
            b.attributedTitle = NSAttributedString(string: "PR \(n) ● NEW", attributes: [
                .foregroundColor: NSColor.systemRed,
                .font: NSFont.menuBarFont(ofSize: 0).withTraits(bold: true)])
        }
    }

    // Opening the menu counts as having seen the new PRs; clears the alert.
    func menuWillOpen(_ menu: NSMenu) {
        guard error == nil, !unseen.isEmpty else { return }
        var s = seen ?? [:]
        for pr in active { s[pr.url] = Date().timeIntervalSince1970 }
        seen = s
        updateTitle()
    }

    var visible: [PR] { let d = dismissed; return prs.filter { d[$0.url] == nil } }
    var dismissedPRs: [PR] { let d = dismissed; return prs.filter { d[$0.url] != nil } }

    func refresh(then: (() -> Void)? = nil) {
        if refreshing { return }
        refreshing = true
        DispatchQueue.global().async {
            let result = fetchPRs()
            DispatchQueue.main.async {
                self.refreshing = false
                switch result {
                case .success(let p):
                    self.prs = p; self.error = nil; self.lastUpdated = Date()
                    // Forget dismissals for PRs that no longer request your review (merged, closed,
                    // or request removed), so a future re-request shows up again.
                    let live = Set(p.map { $0.url })
                    self.dismissed = keepLive(self.dismissed, live: live)
                    // First run: treat everything currently waiting as already seen, so you
                    // don't get a "NEW" alert for the backlog. Afterwards, prune closed PRs.
                    if let s = self.seen { self.seen = keepLive(s, live: live) }
                    else { let n = Date().timeIntervalSince1970; self.seen = Dictionary(uniqueKeysWithValues: self.active.map { ($0.url, n) }) }
                case .failure(let e): self.error = e.localizedDescription; self.errorCode = (e as NSError).code
                }
                self.rebuildMenu()
                self.checkDailyNotification()
                then?()
            }
        }
    }

    // Is today's summary due but not yet sent? (weekdays, 8am or later)
    var summaryPending: Bool {
        let cal = Calendar.current
        let now = Date()
        let weekday = cal.component(.weekday, from: now) // 1 = Sunday, 7 = Saturday
        guard (2...6).contains(weekday), cal.component(.hour, from: now) >= notifyHour else { return false }
        return !sentToday("lastNotified")
    }

    func sentToday(_ key: String) -> Bool {
        guard let last = defaults.object(forKey: key) as? Date else { return false }
        return Calendar.current.isDateInToday(last)
    }

    // Runs every minute. While the summary is due, keep retrying every minute until a
    // fetch succeeds (e.g. after you reconnect), then send it right away.
    func tick() {
        if summaryPending {
            refresh()  // no-op if one is in flight; ensures fresh data once 8am passes
        } else if error != nil {
            refresh()  // recover the menu quickly after reconnecting
        }
    }

    func checkDailyNotification() {
        guard summaryPending else { return }
        let cal = Calendar.current
        let eightToday = cal.date(bySettingHour: notifyHour, minute: 0, second: 0, of: Date())!
        if error == nil, let d = lastUpdated, d >= eightToday {
            defaults.set(Date(), forKey: "lastNotified")
            sendSummary()
        } else if error != nil, !sentToday("lastBlockedNotice") {
            // Tell the user once per day why the summary is held back.
            defaults.set(Date(), forKey: "lastBlockedNotice")
            let hint = errorCode == errAuth ? "Run `gh auth login`." : "Check your network/VPN connection."
            notify(title: "PR reviews: can't reach GitHub", body: "\(hint) I'll send your summary as soon as it works.")
        }
    }

    func sendSummary() {
        let a = active
        if a.isEmpty {
            notify(title: "PR reviews", body: "Nothing waiting on your review 🎉")
        } else {
            let lines = a.prefix(3).map { "\($0.repo)#\($0.number) \($0.title)" + ($0.tag.map { " [\($0)]" } ?? "") }.joined(separator: "\n")
            let more = a.count > 3 ? "\n…and \(a.count - 3) more" : ""
            notify(title: "\(a.count) PR review\(a.count == 1 ? "" : "s") waiting", body: lines + more)
        }
    }

    func rebuildMenu() {
        let a = active
        updateTitle()
        let menu = NSMenu()
        menu.delegate = self
        let fresh = unseen
        if let e = error {
            let m = NSMenuItem(title: "Error: \(e)", action: nil, keyEquivalent: "")
            m.isEnabled = false
            menu.addItem(m)
        } else if visible.isEmpty {
            let m = NSMenuItem(title: "No review requests", action: nil, keyEquivalent: "")
            m.isEnabled = false
            menu.addItem(m)
        }
        func add(_ list: [PR], header: String) {
            guard !list.isEmpty else { return }
            let h = NSMenuItem(title: header + "  (hold Alt/Option + click to dismiss)", action: nil, keyEquivalent: "")
            h.isEnabled = false
            menu.addItem(h)
            for pr in list {
                let t = "\(pr.repo.split(separator: "/").last.map(String.init) ?? pr.repo)#\(pr.number): \(pr.title)" + (pr.tag.map { "  [\($0)]" } ?? "")
                let label = (fresh.contains(pr.url) ? "● NEW  " : "") + t
                let m = NSMenuItem(title: label.count > 88 ? String(label.prefix(87)) + "…" : label, action: #selector(open(_:)), keyEquivalent: "")
                m.target = self
                m.representedObject = pr.url
                m.toolTip = "\(pr.title)\nby \(pr.author)"
                menu.addItem(m)
                // Hold Option (Alt) while the menu is open to turn this row into "Dismiss".
                let alt = NSMenuItem(title: "Dismiss: " + t, action: #selector(dismiss(_:)), keyEquivalent: "")
                alt.target = self
                alt.representedObject = pr.url
                alt.isAlternate = true
                alt.keyEquivalentModifierMask = .option
                menu.addItem(alt)
            }
        }
        if error == nil {
            let requested = a.filter { $0.tag == nil }, reviewing = a.filter { $0.tag != nil }
            add(requested, header: "Awaiting your review (\(requested.count))")
            if !reviewing.isEmpty && !requested.isEmpty { menu.addItem(.separator()) }
            add(reviewing, header: "Still reviewing (\(reviewing.count))")
            let drafts = visible.filter { $0.isDraft }
            if !drafts.isEmpty { menu.addItem(.separator()) }
            add(drafts, header: "Drafts (\(drafts.count))")
        }
        menu.addItem(.separator())
        if let d = lastUpdated {
            let f = DateFormatter(); f.timeStyle = .short
            let m = NSMenuItem(title: "Updated \(f.string(from: d))", action: nil, keyEquivalent: "")
            m.isEnabled = false
            menu.addItem(m)
        }
        let r = NSMenuItem(title: "Refresh", action: #selector(manualRefresh), keyEquivalent: ""); r.target = self
        menu.addItem(r)
        let t = NSMenuItem(title: "Send test notification", action: #selector(test), keyEquivalent: ""); t.target = self
        menu.addItem(t)
        let dis = dismissedPRs
        if !dis.isEmpty {
            let sub = NSMenu()
            for pr in dis {
                let t = "\(pr.repo.split(separator: "/").last.map(String.init) ?? pr.repo)#\(pr.number): \(pr.title)"
                let m = NSMenuItem(title: "Restore: " + (t.count > 70 ? String(t.prefix(69)) + "…" : t), action: #selector(restore(_:)), keyEquivalent: "")
                m.target = self
                m.representedObject = pr.url
                sub.addItem(m)
            }
            sub.addItem(.separator())
            let ra = NSMenuItem(title: "Restore all", action: #selector(restoreAll), keyEquivalent: ""); ra.target = self
            sub.addItem(ra)
            let parent = NSMenuItem(title: "Dismissed (\(dis.count))", action: nil, keyEquivalent: "")
            parent.submenu = sub
            menu.addItem(parent)
        }
        let all = NSMenuItem(title: "Open all on GitHub", action: #selector(openAll), keyEquivalent: ""); all.target = self
        menu.addItem(all)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: ""))
        item.menu = menu
    }

    @objc func open(_ s: NSMenuItem) { if let u = s.representedObject as? String, let url = URL(string: u) { NSWorkspace.shared.open(url) } }
    @objc func openAll() { NSWorkspace.shared.open(URL(string: "https://github.com/pulls/review-requested")!) }
    @objc func dismiss(_ s: NSMenuItem) {
        guard let u = s.representedObject as? String else { return }
        var d = dismissed; d[u] = Date().timeIntervalSince1970; dismissed = d  // value = last time live
        rebuildMenu()
    }
    @objc func restore(_ s: NSMenuItem) {
        guard let u = s.representedObject as? String else { return }
        var d = dismissed; d[u] = nil; dismissed = d
        rebuildMenu()
    }
    @objc func restoreAll() { dismissed = [:]; rebuildMenu() }
    @objc func manualRefresh() { refresh() }
    @objc func test() { sendSummary() }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = App()
app.delegate = delegate
app.run()

extension NSFont {
    func withTraits(bold: Bool) -> NSFont {
        let d = fontDescriptor.withSymbolicTraits(bold ? .bold : [])
        return NSFont(descriptor: d, size: pointSize) ?? self
    }
}
