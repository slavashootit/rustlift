import AppKit
import Combine
import Foundation

/// Self-update from GitHub Releases.
/// Checks `releases/latest` at launch and every 6 hours; when a newer version is out, the app shows
/// "Є оновлення" with a button. Installing downloads the release .zip, checks it is really this app,
/// keeps the same code signature (so macOS does not drop Microphone / Accessibility permissions),
/// swaps the bundle in place and relaunches.
/// Same file in every Mac app of ours; only `Config` differs.
@MainActor
final class Updater: ObservableObject {
    struct Config {
        let repo: String          // "slavashootit/rustlift"
        let bundleID: String      // must match the downloaded app
        /// SHA-1 of the certificates our releases are signed with. A download signed with anything
        /// else, ad-hoc or unsigned, is never installed. A fork puts its own certificate here.
        let releaseCertificates: [String]
        let assetSuffix: String   // ".zip"
    }

    struct Release: Equatable {
        let version: String
        let page: URL
        let asset: URL
        let notes: String
    }

    enum Phase: Equatable {
        case idle
        case checking
        case upToDate
        case available
        case installing(String)
        case failed(String)
    }

    @Published private(set) var available: Release?
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var lastChecked: Date?
    /// Why the last check did not work, in words for the user; nil after a check that did.
    @Published private(set) var checkError: String?

    /// Called right before the app quits for the swap (stop workers, save state).
    var beforeRelaunch: (() -> Void)?

    /// Called when downloading or installing failed, with the reason for the user.
    var onInstallFailed: ((Release, String) -> Void)?

    private let config: Config
    private var timer: Timer?

    init(_ config: Config) {
        self.config = config
    }

    nonisolated static var current: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    func start() {
        Task { try? await Task.sleep(nanoseconds: 8_000_000_000); await check() }
        timer = Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.check() }
        }
    }

    func check() async {
        if case .installing = phase { return }
        phase = .checking
        var request = URLRequest(url: URL(string: "https://api.github.com/repos/\(config.repo)/releases/latest")!)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 20
        request.cachePolicy = .reloadIgnoringLocalCacheData
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            if case .installing = phase { return }   // an install began while we were asking
            let http = response as? HTTPURLResponse
            guard let http, http.statusCode == 200 else {
                return checkFailed(Self.reason(status: http?.statusCode ?? 0,
                                               rateLimitLeft: http?.value(forHTTPHeaderField: "x-ratelimit-remaining")))
            }
            guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let tag = json["tag_name"] as? String,
                  let page = (json["html_url"] as? String).flatMap(URL.init(string:)) else {
                return checkFailed("GitHub надіслав незрозумілу відповідь")
            }
            lastChecked = Date()
            let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
            let assets = json["assets"] as? [[String: Any]] ?? []
            let assetURL = assets
                .compactMap { $0["browser_download_url"] as? String }
                .first { $0.hasSuffix(config.assetSuffix) }
                .flatMap(URL.init(string:))
            guard Self.isNewer(version, than: Self.current) else {
                available = nil
                checkError = nil
                phase = .upToDate
                return
            }
            guard let assetURL else {
                available = nil
                return checkFailed("у релізі \(version) немає файла \(config.assetSuffix) для встановлення")
            }
            checkError = nil
            available = Release(version: version, page: page, asset: assetURL, notes: json["body"] as? String ?? "")
            phase = .available
        } catch {
            if case .installing = phase { return }
            checkFailed(Self.reason(for: error))
        }
    }

    private func checkFailed(_ reason: String) {
        checkError = reason
        phase = available == nil ? .idle : .available
    }

    nonisolated static func reason(status: Int, rateLimitLeft: String?) -> String {
        if status == 429 || (status == 403 && rateLimitLeft == "0") {
            return "GitHub тимчасово обмежив запити з цієї мережі, спробуй за годину"
        }
        switch status {
        case 404: return "на GitHub не знайдено релізів (код 404)"
        case 500...: return "збій на боці GitHub (код \(status))"
        default: return "GitHub відповів кодом \(status)"
        }
    }

    nonisolated static func reason(for error: Error) -> String {
        switch (error as? URLError)?.code {
        case .notConnectedToInternet, .networkConnectionLost: return "немає інтернету"
        case .timedOut: return "GitHub не відповів вчасно"
        case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed: return "не вдається з'єднатися з GitHub"
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate:
            return "не вдалося встановити захищене з'єднання з GitHub"
        default: return error.localizedDescription
        }
    }

    func install() {
        guard let release = available else { return }
        if case .installing = phase { return }
        phase = .installing("Завантажую \(release.version)…")
        Task.detached(priority: .userInitiated) { [config] in
            do {
                let newApp = try await Self.prepare(release, config: config) { text in
                    Task { @MainActor in self.phase = .installing(text) }
                }
                try await MainActor.run { try self.swapAndRelaunch(newApp) }
            } catch {
                let message = error is URLError
                    ? "Не вдалося завантажити оновлення: \(Self.reason(for: error))"
                    : error.localizedDescription
                await MainActor.run {
                    self.phase = .failed(message)
                    self.onInstallFailed?(release, message)
                }
            }
        }
    }

    // MARK: - Steps

    private nonisolated static func prepare(_ release: Release, config: Config,
                                            progress: @escaping (String) -> Void) async throws -> URL {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("update-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        // A download we refuse or cannot use does not stay on disk.
        var ready = false
        defer { if !ready { try? FileManager.default.removeItem(at: work) } }

        let (downloaded, response) = try await URLSession.shared.download(from: release.asset)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw fail("Не вдалося завантажити оновлення") }
        let zip = work.appendingPathComponent("update.zip")
        try FileManager.default.moveItem(at: downloaded, to: zip)

        progress("Розпаковую…")
        let unpacked = work.appendingPathComponent("x")
        try run("/usr/bin/ditto", ["-x", "-k", zip.path, unpacked.path])
        guard let app = try FileManager.default.contentsOfDirectory(at: unpacked, includingPropertiesForKeys: nil)
            .first(where: { $0.pathExtension == "app" }) else { throw fail("В архіві немає застосунку") }

        progress("Перевіряю…")
        let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        guard info?["CFBundleIdentifier"] as? String == config.bundleID else { throw fail("Це не той застосунок") }
        guard let newVersion = info?["CFBundleShortVersionString"] as? String,
              isNewer(newVersion, than: current) else { throw fail("В архіві стара версія") }
        _ = try? run("/usr/bin/xattr", ["-cr", app.path])
        // Before any re-signing: once we sign it ourselves, every download would look like ours.
        try requireReleaseSignature(app, config: config)

        // Same signer as the running copy keeps macOS permissions. A release built on GitHub may be
        // signed ad-hoc; when this Mac has the certificate of the running copy, re-sign with it.
        let mine = signer(of: Bundle.main.bundleURL)
        if let mine, signer(of: app) != mine, hasIdentity(mine) {
            progress("Підписую…")
            try run("/usr/bin/codesign", ["--force", "--deep", "--identifier", config.bundleID, "--sign", mine, app.path])
        }
        try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
        ready = true
        return app
    }

    /// Throws unless the app is intact and signed with one of `config.releaseCertificates`.
    /// An empty list refuses everything.
    nonisolated static func requireReleaseSignature(_ app: URL, config: Config) throws {
        let certificates = config.releaseCertificates.map { "certificate leaf = H\"\($0)\"" }.joined(separator: " or ")
        let requirement = "identifier \"\(config.bundleID)\" and (\(certificates))"
        do {
            try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", "-R=\(requirement)", app.path])
        } catch {
            throw fail("Не встановлено: файл релізу не підписаний сертифікатом автора або змінений")
        }
    }

    private func swapAndRelaunch(_ newApp: URL) throws {
        let target = Bundle.main.bundleURL
        let script = FileManager.default.temporaryDirectory.appendingPathComponent("swap-\(UUID().uuidString).sh")
        // Waits for this process to quit, swaps the bundle (old copy kept until the new one is in place), relaunches.
        let body = """
        #!/bin/bash
        PID="$1"; NEW="$2"; DEST="$3"
        for _ in $(seq 1 100); do kill -0 "$PID" 2>/dev/null || break; sleep 0.1; done
        OLD="${DEST%.app}.old-$$.app"
        mv "$DEST" "$OLD" || exit 1
        if ditto "$NEW" "$DEST"; then rm -rf "$OLD"; else rm -rf "$DEST"; mv "$OLD" "$DEST"; fi
        xattr -cr "$DEST" 2>/dev/null
        for _ in 1 2 3 4 5; do open "$DEST" && break; sleep 1; done
        rm -rf "$(dirname "$(dirname "$NEW")")" "$0"
        """
        try body.write(to: script, atomically: true, encoding: .utf8)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = [script.path, String(ProcessInfo.processInfo.processIdentifier), newApp.path, target.path]
        try p.run()
        phase = .installing("Перезапускаю…")
        beforeRelaunch?()
        NSApp.terminate(nil)
    }

    // MARK: - Helpers

    /// "1.10.0" is newer than "1.9.1": numbers compared one by one, missing ones count as 0.
    nonisolated static func isNewer(_ candidate: String, than current: String) -> Bool {
        let a = candidate.split(separator: ".").map { Int($0) ?? 0 }
        let b = current.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    /// Common name of the leaf certificate, nil for ad-hoc.
    private nonisolated static func signer(of app: URL) -> String? {
        guard let out = try? run("/usr/bin/codesign", ["-dvv", app.path], stderr: true) else { return nil }
        return out.split(separator: "\n").first { $0.hasPrefix("Authority=") }.map { String($0.dropFirst(10)) }
    }

    private nonisolated static func hasIdentity(_ name: String) -> Bool {
        let out = (try? run("/usr/bin/security", ["find-identity", "-p", "codesigning"])) ?? ""
        return out.contains("\"\(name)\"")
    }

    @discardableResult
    private nonisolated static func run(_ tool: String, _ args: [String], stderr: Bool = false) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let pipe = Pipe()
        if stderr { p.standardError = pipe; p.standardOutput = FileHandle.nullDevice } else { p.standardOutput = pipe; p.standardError = pipe }
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let text = String(data: data, encoding: .utf8) ?? ""
        if p.terminationStatus != 0 && !stderr {
            throw fail("\(URL(fileURLWithPath: tool).lastPathComponent): \(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))")
        }
        return text
    }

    private nonisolated static func fail(_ text: String) -> NSError {
        NSError(domain: "Updater", code: 1, userInfo: [NSLocalizedDescriptionKey: text])
    }
}
