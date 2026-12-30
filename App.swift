import SwiftUI
import CryptoKit
import Network
import Security
import ServiceManagement

let site = "https://sc2replaystats.com"
let clientID = "sc2replaystats-desktop"
let agent = "SC2ReplayUploader/mac-0.4"

struct Failure: LocalizedError { let errorDescription: String? }
struct Entry: Identifiable { let id = UUID(); let date = Date(); let file: String; let result: String; let ok: Bool }

enum Keychain {
    static let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                      kSecAttrService as String: "local.sc2uploader"]
    static func read() -> String? {
        var out: CFTypeRef?
        let q = base.merging([kSecReturnData as String: true]) { $1 }
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }
    static func write(_ value: String?) {
        SecItemDelete(base as CFDictionary)
        if let value { SecItemAdd(base.merging([kSecValueData as String: Data(value.utf8)]) { $1 } as CFDictionary, nil) }
    }
}

func b64url(_ d: Data) -> String {
    d.base64EncodedString().replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
}
func randomString() -> String { b64url(Data((0..<32).map { _ in UInt8.random(in: 0...255) })) }
func form(_ fields: [String: String]) -> String {
    let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
    return fields.map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: safe)!)" }.joined(separator: "&")
}

@MainActor final class Model: ObservableObject {
    @Published var key = Keychain.read()
    @Published var folder = UserDefaults.standard.string(forKey: "folder")
        ?? NSHomeDirectory() + "/Library/Application Support/Blizzard/StarCraft II/Accounts"
    @Published var paused = false
    @Published var status = "Starting"
    @Published var history: [Entry] = []
    @Published var atLogin = SMAppService.mainApp.status == .enabled
    // Previous start, or the beginning of today if there is none.
    private let since = UserDefaults.standard.object(forKey: "lastStart") as? Date
        ?? Calendar.current.startOfDay(for: Date())
    private let startedAt = Date()
    private var sent = Set(UserDefaults.standard.stringArray(forKey: "sent") ?? [])
    private var sizes: [String: Int] = [:]
    private var retry: [String: Date] = [:]
    private var listener: NWListener?
    @Published var busy = false
    @Published var cancelling = false
    private var skipped = Set<String>()

    init() {
        Task {
            while true {
                await tick()
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }

    func replays() -> [URL] {
        let files = FileManager.default.enumerator(at: URL(fileURLWithPath: folder), includingPropertiesForKeys: nil)
        return (files?.allObjects as? [URL] ?? []).filter { $0.pathExtension.lowercased() == "sc2replay" }
    }
    func attribute(_ url: URL, _ k: FileAttributeKey) -> Any? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[k]
    }
    func remember() { UserDefaults.standard.set(Array(sent), forKey: "sent") }

    func tick() async {
        if busy { return }
        guard key != nil else { status = "Not signed in"; return }
        guard FileManager.default.fileExists(atPath: folder) else { status = "Replay folder not found"; return }
        UserDefaults.standard.set(startedAt, forKey: "lastStart")
        if paused { status = "Paused"; return }
        status = "Watching for new replays"
        let found = replays().filter { !sent.contains($0.path) && !skipped.contains($0.path) && (attribute($0, .modificationDate) as? Date ?? .distantPast) > since && (retry[$0.path] ?? .distantPast) < Date() }
        var ready: [URL] = []
        for url in found {
            let size = attribute(url, .size) as? Int ?? 0
            if size > 0 && sizes[url.path] == size { ready.append(url) }
            sizes[url.path] = size
        }
        if !ready.isEmpty { await upload(ready) }
    }

    func upload(_ urls: [URL]) async {
        if busy { return }
        busy = true
        defer { busy = false; cancelling = false }
        for (i, url) in urls.enumerated() {
            if cancelling {
                skipped.formUnion(urls[i...].map(\.path))
                log("Upload cancelled", "\(urls.count - i) replay(s) not sent", false)
                return
            }
            if key == nil || paused { return }
            status = "Uploading \(i + 1) of \(urls.count)"
            await send(url)
            if i + 1 < urls.count { try? await Task.sleep(nanoseconds: 2_000_000_000) }
        }
    }

    func uploadRecent() {
        let cutoff = Date().addingTimeInterval(-365 * 86400)
        let urls = replays().filter { !sent.contains($0.path) && (attribute($0, .modificationDate) as? Date ?? .distantPast) > cutoff }
        Task { await upload(urls) }
    }

    func selectReplays() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.directoryURL = URL(fileURLWithPath: folder)
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK else { return }
        let urls = panel.urls.filter { $0.pathExtension.lowercased() == "sc2replay" }
        Task { await upload(urls) }
    }

    func send(_ url: URL) async {
        guard let key else { return }
        let name = url.lastPathComponent
        do {
            let boundary = UUID().uuidString
            var body = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"upload_method\"\r\n\r\nstandalone\r\n--\(boundary)\r\nContent-Disposition: form-data; name=\"Filedata\"; filename=\"\(name.replacingOccurrences(of: "\"", with: "_"))\"\r\nContent-Type: application/octet-stream\r\n\r\n".utf8)
            body.append(try Data(contentsOf: url))
            body.append(Data("\r\n--\(boundary)--\r\n".utf8))
            let text = try await post("/upload_replay.php", body, "multipart/form-data; boundary=\(boundary)", key)
            let reply = String(decoding: text, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if reply.isEmpty { throw Failure(errorDescription: "Server returned an empty response") }
            sent.insert(url.path); remember()
            log(name, reply, true)
        } catch {
            retry[url.path] = Date().addingTimeInterval(300)
            log(name, error.localizedDescription, false)
        }
    }

    func post(_ path: String, _ body: Data, _ type: String, _ token: String? = nil) async throws -> Data {
        var r = URLRequest(url: URL(string: site + path)!)
        r.httpMethod = "POST"
        r.setValue(type, forHTTPHeaderField: "Content-Type")
        r.setValue(agent, forHTTPHeaderField: "User-Agent")
        if let token { r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let (data, response) = try await URLSession.shared.upload(for: r, from: body)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if token != nil && (code == 401 || code == 403) { signOut() }
        guard (200..<300).contains(code) else {
            throw Failure(errorDescription: "Server error \(code)\n" + String(decoding: data, as: UTF8.self))
        }
        return data
    }

    func log(_ file: String, _ result: String, _ ok: Bool) {
        history.insert(Entry(file: file, result: result, ok: ok), at: 0)
        if history.count > 100 { history.removeLast() }
    }

    func signIn() {
        listener?.cancel()
        let state = randomString(), verifier = randomString()
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        guard let server = try? NWListener(using: params) else { return log("Sign in", "Could not start", false) }
        listener = server
        server.stateUpdateHandler = { s in
            guard case .ready = s, let port = server.port else { return }
            let challenge = b64url(Data(SHA256.hash(data: Data(verifier.utf8))))
            let query = form(["response_type": "code", "client_id": clientID,
                "redirect_uri": "http://127.0.0.1:\(port.rawValue)/callback", "state": state,
                "code_challenge": challenge, "code_challenge_method": "S256"])
            NSWorkspace.shared.open(URL(string: "\(site)/desktop/authorize?\(query)")!)
        }
        server.newConnectionHandler = { conn in
            conn.start(queue: .main)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
                let line = String(decoding: data ?? Data(), as: UTF8.self).split(separator: " ")
                let parts = line.count > 1 ? URLComponents(string: String(line[1])) : nil
                let q = Dictionary((parts?.queryItems ?? []).map { ($0.name, $0.value ?? "") }) { a, _ in a }
                let valid = parts?.path == "/callback" && q["state"] == state && q["code"] != nil
                let reply = "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n" + (valid ? "Return to SC2 Uploader." : "Sign in not completed.")
                conn.send(content: Data(reply.utf8), completion: .contentProcessed { _ in conn.cancel() })
                guard valid, let code = q["code"], let port = server.port else { return }
                server.cancel()
                Task { @MainActor in await self.exchange(code, verifier, "http://127.0.0.1:\(port.rawValue)/callback") }
            }
        }
        server.start(queue: .main)
    }

    func exchange(_ code: String, _ verifier: String, _ redirect: String) async {
        struct Token: Decodable { let api_key: String }
        do {
            let body = form(["grant_type": "authorization_code", "client_id": clientID, "code": code,
                             "code_verifier": verifier, "redirect_uri": redirect])
            let data = try await post("/desktop/token", Data(body.utf8), "application/x-www-form-urlencoded")
            key = try JSONDecoder().decode(Token.self, from: data).api_key
            Keychain.write(key)
            NSApp.activate(ignoringOtherApps: true)
        } catch { log("Sign in", error.localizedDescription, false) }
    }

    func signOut() { key = nil; Keychain.write(nil) }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        if panel.runModal() == .OK, let url = panel.url {
            folder = url.path
            UserDefaults.standard.set(folder, forKey: "folder")
        }
    }

    func setAtLogin(_ on: Bool) {
        do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
        catch { log("Start at login", error.localizedDescription, false) }
        atLogin = SMAppService.mainApp.status == .enabled
    }
}

func info(_ k: String) -> String { Bundle.main.object(forInfoDictionaryKey: k) as? String ?? "?" }

struct MainView: View {
    @ObservedObject var m: Model
    @State private var selected: Entry?
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(m.status).font(.title2.bold())
                Spacer()
                if m.key == nil { Button("Sign in with SC2ReplayStats") { m.signIn() }.buttonStyle(.borderedProminent) }
                else { Button("Sign out") { m.signOut() } }
            }
            HStack {
                Text(m.folder).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                Spacer()
                Button("Change folder…") { m.chooseFolder() }
            }
            HStack {
                Toggle("Pause", isOn: $m.paused)
                Toggle("Start at login", isOn: Binding(get: { m.atLogin }, set: { m.setAtLogin($0) }))
                Spacer()
                if m.busy { Button(m.cancelling ? "Cancelling…" : "Cancel") { m.cancelling = true }.disabled(m.cancelling) }
                Button("Select replays…") { m.selectReplays() }.disabled(m.key == nil || m.paused || m.busy)
                Button("Upload last 12 months") { m.uploadRecent() }.disabled(m.key == nil || m.paused || m.busy)
            }
            Text("Version \(info("CFBundleShortVersionString")) · built \(info("CFBundleVersion"))")
                .font(.caption).foregroundStyle(.secondary)
            List(m.history) { e in
                Label {
                    VStack(alignment: .leading) {
                        Text(e.file)
                        Text("\(e.date.formatted(date: .omitted, time: .shortened)) · \(e.result)")
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                } icon: {
                    Image(systemName: e.ok ? "checkmark.circle.fill" : "xmark.octagon.fill").foregroundStyle(e.ok ? .green : .red)
                }
                .contentShape(Rectangle())
                .onTapGesture { selected = e }
            }
        }
        .padding()
        .frame(minWidth: 620, minHeight: 380)
        .sheet(item: $selected) { e in
            VStack(alignment: .leading, spacing: 12) {
                Text(e.file).font(.headline)
                ScrollView { Text(e.result).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                Button("Close") { selected = nil }.keyboardShortcut(.cancelAction)
            }
            .padding()
            .frame(width: 480, height: 320)
        }
    }
}

struct MenuView: View {
    @ObservedObject var m: Model
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Text(m.status)
        Button("Open SC2 Uploader") { openWindow(id: "main"); NSApp.activate(ignoringOtherApps: true) }
        Button(m.paused ? "Resume" : "Pause") { m.paused.toggle() }
        Divider()
        Button("Quit") { NSApp.terminate(nil) }
    }
}

final class Delegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) { NSApp.activate(ignoringOtherApps: true) }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

@main struct SC2UploaderApp: App {
    @NSApplicationDelegateAdaptor(Delegate.self) var delegate
    @StateObject private var model = Model()
    var body: some Scene {
        Window("SC2 Uploader", id: "main") { MainView(m: model) }
        MenuBarExtra("SC2 Uploader", systemImage: "arrow.up.circle") { MenuView(m: model) }
    }
}
