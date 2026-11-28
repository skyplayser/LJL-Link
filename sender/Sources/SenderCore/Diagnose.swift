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
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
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

    /// One line, home folder as "~", a stick's name hidden, length capped.
    public static func clean(_ s: String, _ max: Int) -> String {
        var t = s
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if home.count > 1 { t = t.replacingOccurrences(of: home, with: "~", options: .caseInsensitive) }
        t = t.replacingOccurrences(of: #"/Volumes/[^/]+"#, with: "/Volumes/…", options: .regularExpression)
        t = t.replacingOccurrences(of: #"[\r\n\t]+"#, with: " ", options: .regularExpression)
        return String(t.prefix(max))
    }
}
