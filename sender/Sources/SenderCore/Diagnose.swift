import Foundation

/// Suite-Diagnose v1 (Suite-Launcher/design/diagnose/SPEC.md): keeps `diagnose/ljl.json` in the Link-Suite data folder up
/// to date, so the launcher's help assistant can show it – and send it only if the user ticks "send diagnosis".
///
/// LJL Link runs on a guest DJ's Mac: it writes only if the Link-Suite data folder already exists (Link-Suite is installed
/// there) and never creates it. Never in the file: names of people, chat, track titles, artists, file or folder names
/// from the DJ's library, the club key, the pseudonym, computer names, MAC or public IP addresses, full paths. A folder that
/// cannot be written is ignored – the show is never disturbed.
public final class Diagnose: @unchecked Sendable {  // state behind `queue`
    public struct Check: Equatable, Sendable {
        public var name: String
        public var ok: Bool
        public var detail: String
        public init(_ name: String, ok: Bool, _ detail: String = "") { self.name = name; self.ok = ok; self.detail = detail }
    }

    public static let maxBytes = 16 * 1024
    public let file: URL
    private let id: String, app: String, version: String
    private let queue = DispatchQueue(label: "ljlink.diagnose")
    private var summary: [(String, String)] = []
    private var checks: [Check] = []
    private var errors: [(at: Date, text: String)] = []
    private var running = true
    private var lastWrite = Date.distantPast
    private var pending = false
    private var tick: DispatchSourceTimer?
    private var stopped = false

    /// The Link-Suite data folder on macOS (where suite.json lives).
    public static var suiteDataDir: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Link-Suite", isDirectory: true)
    }

    /// nil if the Link-Suite data folder does not exist (Link-Suite is not installed on this Mac): then nothing is written.
    public init?(id: String = "ljl", app: String = "LJL Link", version: String, suiteDir: URL = Diagnose.suiteDataDir) {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: suiteDir.path, isDirectory: &isDir), isDir.boolValue else { return nil }
        self.id = id; self.app = app; self.version = version
        file = suiteDir.appendingPathComponent("diagnose", isDirectory: true).appendingPathComponent("\(id).json")
    }

    /// Starts writing: now, then whenever something is reported (at most once a second) and at least every 30 s.
    public func start() {
        queue.async {
            let t = DispatchSource.makeTimerSource(queue: self.queue)
            t.schedule(deadline: .now() + 5, repeating: 5)
            t.setEventHandler { [weak self] in
                guard let self, Date().timeIntervalSince(self.lastWrite) >= 30 else { return }
                self.soon()
            }
            t.resume()
            self.tick = t
            self.soon()
        }
    }

    /// Replaces the state. Equal state is not written again before the next 30-s write.
    public func report(summary: [(String, String)], checks: [Check]) {
        queue.async {
            let same = self.summary.elementsEqual(summary, by: { $0 == $1 }) && self.checks == checks
            self.summary = summary
            self.checks = checks
            if !same { self.soon() }
        }
    }

    /// An error or warning; the last 20 are kept, newest last.
    public func error(_ text: String) {
        queue.async {
            self.errors.append((Date(), Diagnose.clean(text, 300)))
            if self.errors.count > 20 { self.errors.removeFirst(self.errors.count - 20) }
            self.soon()
        }
    }

    /// When quitting: `running: false`, written at once.
    public func stop() {
        queue.sync {
            guard !stopped else { return }
            stopped = true
            running = false
            tick?.cancel()
            write()
        }
    }

    /// Waits until everything reported so far is written (tests).
    public func flush() { queue.sync { if pending { write() } } }

    // MARK: writing (on `queue`)

    private func soon() {
        guard !pending, !stopped else { return }
        pending = true
        let wait = max(0, 1 - Date().timeIntervalSince(lastWrite))
        queue.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self, self.pending else { return }
            self.write()
        }
    }

    private func write() {
        pending = false
        lastWrite = Date()
        var errs = errors
        var data = Data()
        repeat {
            data = Diagnose.encode(id: id, app: app, version: version, running: running, summary: summary, checks: checks,
                                   errors: errs)
            if data.count <= Diagnose.maxBytes || errs.isEmpty { break }
            errs.removeFirst()
        } while true
        guard data.count <= Diagnose.maxBytes else { return }
        do {
            // Only "diagnose/" inside an existing Link-Suite folder; the Link-Suite folder itself is never created (v1.2).
            let dir = file.deletingLastPathComponent()
            if !FileManager.default.fileExists(atPath: dir.path) {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            }
            let tmp = file.appendingPathExtension("tmp")
            try data.write(to: tmp)
            if rename(tmp.path, file.path) != 0 { try? FileManager.default.removeItem(at: tmp) }
        } catch {
            // Without diagnosis – never disturb the show.
        }
    }

    static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        f.timeZone = TimeZone(identifier: "UTC")
        return f
    }()

    static func encode(id: String, app: String, version: String, running: Bool, summary: [(String, String)], checks: [Check],
                       errors: [(at: Date, text: String)]) -> Data {
        // JSONSerialization does not keep the order of keys; the launcher does not need it, people reading it like it.
        var sum: [String: String] = [:]
        for (k, v) in summary.prefix(20) { sum[clean(k, 60)] = clean(v, 200) }
        let o: [String: Any] = [
            "suite": "diagnose", "v": 1, "id": id, "app": app, "version": version,
            "at": iso.string(from: Date()), "running": running,
            "os": "macOS \(ProcessInfo.processInfo.operatingSystemVersion.majorVersion).\(ProcessInfo.processInfo.operatingSystemVersion.minorVersion)",
            "arch": arch,
            "summary": sum,
            "checks": checks.prefix(20).map { ["name": clean($0.name, 60), "ok": $0.ok, "detail": clean($0.detail, 200)] as [String: Any] },
            "errors": errors.suffix(20).map { ["at": iso.string(from: $0.at), "text": $0.text] },
        ]
        return (try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys])) ?? Data()
    }

    static var arch: String {
        #if arch(arm64)
        return "arm64"
        #else
        return "x64"
        #endif
    }

    /// Who and where this Mac is, for `clean` (tests pass their own).
    public struct Env: Sendable {
        public var home: String, tmp: String, hosts: [String]
        public init(home: String, tmp: String, hosts: [String]) { self.home = home; self.tmp = tmp; self.hosts = hosts }
        public static let current = Env(
            home: FileManager.default.homeDirectoryForCurrentUser.path,
            tmp: NSTemporaryDirectory().hasSuffix("/") ? String(NSTemporaryDirectory().dropLast()) : NSTemporaryDirectory(),
            hosts: [ProcessInfo.processInfo.hostName.replacingOccurrences(of: ".local", with: "", options: [.caseInsensitive, .anchored, .backwards]),
                    Host.current().localizedName ?? ""].filter { $0.count > 2 })
    }

    /// Template v1.1 (Suite-Launcher diagnose-writer.ts `clean`): what may never go into the diagnosis is removed while
    /// writing – first line only (no stack), temp and home folders in any spelling, the computer's names, file: URLs,
    /// Windows paths, /Volumes (a stick's own name), UNC shares, e-mail, MAC, IPv6 (times and timecodes stay), public
    /// IPv4, ids of 32 characters and more. The launcher filters again when reading.
    public static func clean(_ s: String, _ max: Int, env: Env = .current) -> String {
        var t = String(s.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r" }).first ?? "")
        func lit(_ x: String, _ with: String) { t = t.replacingOccurrences(of: x, with: with, options: .caseInsensitive) }
        func re(_ p: String, _ with: String, _ opts: NSRegularExpression.Options = []) {
            guard let r = try? NSRegularExpression(pattern: p, options: opts) else { return }
            t = r.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: with)
        }
        func reMap(_ p: String, _ opts: NSRegularExpression.Options = [], _ f: (String) -> String) {
            guard let r = try? NSRegularExpression(pattern: p, options: opts) else { return }
            var out = "", last = t.startIndex
            for m in r.matches(in: t, range: NSRange(t.startIndex..., in: t)) {
                guard let rg = Range(m.range, in: t) else { continue }
                out += t[last..<rg.lowerBound] + f(String(t[rg])); last = rg.upperBound
            }
            t = out + t[last...]
        }
        for dir in [env.tmp.hasPrefix("/var/") ? "/private" + env.tmp : env.tmp, env.tmp] where dir.count > 3 { lit(dir, "[tmp]") }
        if env.home.count > 1 { lit(env.home, "~") }
        for h in env.hosts where h.count > 2 { lit(h, "[Rechner]") }
        re(#"file://[^\s"')]+"#, "[Datei]", .caseInsensitive)
        re(#"\b[A-Za-z]:[\\/]+Users[\\/]+[^\\/"']+"#, "~", .caseInsensitive)
        re(#"/(?:Users|home)/[^/\s"']+"#, "~")
        re(#"/private/var/folders/[^\s"']*"#, "[tmp]")
        re(#"/Volumes/[^/"']+"#, "/Volumes/[Stick]")
        re(#"\\\\[^\\\s"']+\\[^\\\s"']+"#, "[Freigabe]")
        re(#"\b[A-Za-z]:[\\/][^\s"']*"#, "[Pfad]")
        re(#"[\w.+-]+@[\w-]+\.[\w.-]+"#, "[E-Mail]")
        re(#"\b[0-9a-f]{2}(?:[:-][0-9a-f]{2}){5}\b"#, "[MAC]", .caseInsensitive)
        reMap(#"(?<![\w:.])[0-9a-f]*(?::[0-9a-f]*){2,}(?![\w:])"#, .caseInsensitive) { m in
            let timeLike = m.range(of: #"^\d{1,2}(?::\d{2}){1,3}$"#, options: .regularExpression) != nil
            return (m.contains("::") || m.split(separator: ":", omittingEmptySubsequences: false).count >= 6) && !timeLike ? "[IPv6]" : m
        }
        // v1.2: no parts of longer version numbers ("1.2.3.4.5" stays).
        reMap(#"(?<![\d.])\d{1,3}(?:\.\d{1,3}){3}(?!\.?\d)"#) { isShowIp($0) ? $0 : "[IP]" }
        re(#"\b[\w-]+\.(?:local|lan|fritz\.box)\b"#, "[Rechner]", .caseInsensitive)
        re(#"\b[A-Za-z0-9_-]{32,}\b"#, "[Kennung]")
        t = t.replacingOccurrences(of: "\t", with: " ")
        return String(t.prefix(max))
    }

    /// Show network: private, loopback, link-local and Art-Net (2.x/10.x). Everything else counts as public.
    public static func isShowIp(_ ip: String) -> Bool {
        let p = ip.split(separator: ".").compactMap { Int($0) }
        guard p.count == 4 else { return false }
        let (a, b) = (p[0], p[1])
        return a == 10 || a == 2 || a == 127 || (a == 192 && b == 168) || (a == 172 && (16...31).contains(b)) || (a == 169 && b == 254)
    }
}
