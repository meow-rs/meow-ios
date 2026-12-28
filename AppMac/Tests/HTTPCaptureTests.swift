import Foundation
import MeowModels
import Testing

/// Use the app's REST client and the extension's real FFI entry points.
/// The Rust engine owns process-wide state, so keep its lifecycle in one test.
@Suite(.serialized)
final class HTTPCaptureTests {
    @Test
    func `capture through mixed listener`() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: root) }

        let fixture = try #require(Bundle(for: Self.self).url(forResource: "capture-origin", withExtension: "mjs"))
        let server = Process()
        server.executableURL = URL(filePath: "/usr/bin/env")
        server.arguments = ["node", fixture.path]
        server.currentDirectoryURL = root
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = (env["PATH"] ?? "/usr/bin") + ":/opt/homebrew/bin:/usr/local/bin"
        server.environment = env
        let ports = Pipe()
        server.standardOutput = ports
        server.standardInput = Pipe()
        try server.run()
        defer { if server.isRunning { server.terminate() } }
        let origin = try JSONDecoder().decode(Origin.self, from: ports.fileHandleForReading.availableData)

        let config = root.appending(path: "effective-config.yaml")
        meow_core_init()
        root.path.withCString { meow_core_set_home_dir($0) }
        try origin.writeProfile(to: config)
        defer { meow_engine_stop() }
        try #require(meow_engine_start(config.path) == 0, "\(String(cString: meow_core_last_error()))")

        let data = try Data(contentsOf: root.appending(path: "api-credentials.json"))
        let credentials = try JSONDecoder().decode(AppGroup.APICredentials.self, from: data)
        let api = MeowAPI(port: credentials.port, secret: credentials.secret)
        try await waitForController(api)
        try await checkAuthorization(port: credentials.port)
        try await checkPlainHTTP(api, origin, root)
        try await checkScriptReload(api, origin, root, config)
    }

    private func waitForController(_ api: MeowAPI) async throws {
        for _ in 0 ..< 100 {
            do {
                let current = try await api.currentCapture()
                #expect(current == nil)
                return
            } catch let error as URLError where error.code == .cannotConnectToHost {
                try await Task.sleep(for: .milliseconds(30))
            }
        }
        throw URLError(.timedOut)
    }

    private func checkAuthorization(port: Int) async throws {
        do {
            _ = try await MeowAPI(port: port, secret: UUID().uuidString).currentCapture()
            Issue.record("Unexpected capture access")
        } catch MeowAPIError.http(status: 401) {}
    }

    private func checkPlainHTTP(_ api: MeowAPI, _ origin: Origin, _ root: URL) async throws {
        let current = try await api.startCapture(CaptureOptions(keyword: "/plain", bodyBytes: 4))
        let url = "http://127.0.0.1:\(origin.plain)"
        try origin.post("\(url)/skip", in: root, expected: "origin-input")
        // Plain TCP through the SOCKS path carries no HTTP capture metadata.
        try origin.post("\(url)/plain", in: root, via: "socks5h", expected: "origin-input")
        try origin.post("\(url)/plain", in: root, expected: "origin-input")
        let session = try await api.stopCapture(current.id)
        try #require(session.entries.count == 1)
        #expect(session.entries[0].url == "\(url)/plain")
        let live = CaptureLocation(id: session.id, saved: false)
        let record = try await api.captureRecord(at: live, index: 0)
        #expect(record.request.bodyBase64 == Data("inpu".utf8))
        #expect(record.request.headerText.contains("[redacted]"))
        #expect(record.response?.headerText.contains("[redacted]") == true)
        #expect(record.response?.truncated == true)
        #expect(record.response?.bodyBase64 == Data("orig".utf8))

        try await api.saveCapture(session.id)
        try await api.deleteCapture(live)
        let list = try await api.savedCaptures()
        #expect(list.map(\.id) == [session.id])
        let saved = try await api.savedCapture(session.id)
        let file = root.appending(path: "trace.ndjson")
        try await api.exportCapture(saved, saved: true, to: file)
        let ndjson = try String(contentsOf: file, encoding: .utf8)
        #expect(ndjson.contains("body_base64"))
        #expect(!ndjson.contains("private-value"))
        #expect(ndjson.last == "\n")
        let permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(permissions == 0o600)
        try await api.deleteCapture(CaptureLocation(id: saved.id, saved: true))
        let remaining = try await api.savedCaptures()
        #expect(remaining.isEmpty)
        await #expect(throws: MeowAPIError.self) { try await api.exportCapture(saved, saved: true, to: file) }
        #expect(try String(contentsOf: file, encoding: .utf8) == ndjson)
    }

    private func checkScriptReload(_ api: MeowAPI, _ origin: Origin, _ root: URL, _ config: URL) async throws {
        let current = try await api.startCapture(CaptureOptions(host: "fixture.test"))
        let url = "https://fixture.test:\(origin.secure)/probe"
        try origin.post(url, in: root, expected: "origin-INPUT-first")
        let script = root.appending(path: "reply.js")
        try "invalid (".write(to: script, atomically: true, encoding: .utf8)
        #expect(meow_engine_reload(config.path) != 0)
        try origin.post(url, in: root, expected: "origin-INPUT-first")
        try "$done({body: $response.body + '-next'})".write(to: script, atomically: true, encoding: .utf8)
        try #require(meow_engine_reload(config.path) == 0, "\(String(cString: meow_core_last_error()))")
        try origin.post(url, in: root, via: "socks5h", expected: "origin-INPUT-next")

        let session = try await api.stopCapture(current.id)
        try #require(session.entries.count == 3)
        let location = CaptureLocation(id: session.id, saved: false)
        let record = try await api.captureRecord(at: location, index: 2)
        #expect(record.request.bodyBase64 == Data("input".utf8))
        #expect(record.upstreamRequest?.bodyBase64 == Data("INPUT".utf8))
        #expect(!record.request.headerText.lowercased().contains("x-probe:"))
        #expect(record.upstreamRequest?.headerText.lowercased().contains("x-probe: meow") == true)
        #expect(record.originResponse?.bodyBase64 == Data("origin-INPUT".utf8))
        #expect(record.response?.bodyBase64 == Data("origin-INPUT-next".utf8))
        let id = try #require(session.entries.last?.requestId)
        let events = try await api.captureEvents(for: id)
        #expect(events.compactMap { $0.script?.name } == ["request", "reply"])
        let file = root.appending(path: "trace.ndjson")
        try await api.exportCapture(session, saved: false, to: file)
        let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
        #expect(lines.count == 3)
        try await api.deleteCapture(location)
    }
}

private struct Origin: Decodable {
    let plain: Int
    let secure: Int
    let mixed: Int32
    let dnsPort: Int32

    func writeProfile(to config: URL) throws {
        let length = meow_patch_config(profile, mixed, 0, dnsPort, nil, 0)
        try #require(length > 0)
        var yaml = [CChar](repeating: 0, count: Int(length) + 1)
        let written = meow_patch_config(profile, mixed, 0, dnsPort, &yaml, length + 1)
        try #require(written == length)
        let validation = meow_engine_validate_config(yaml, length)
        try #require(validation == 0, "\(String(cString: meow_core_last_error()))")
        try Data(bytes: yaml, count: Int(length)).write(to: config, options: .atomic)
    }

    private var profile: String {
        """
        logbook: {enable: false}
        traffic-ledger: {enable: false}
        hosts: {fixture.test: 127.0.0.1}
        rules: ['MATCH,DIRECT']
        mitm:
          ca-p12-file: proxy.p12
          ca-passphrase-file: pass
          upstream-ca-file: origin.pem
        module:
          - name: Local
            type: inline
            content: |
              #!system=macOS
              [MITM]
              hostname = fixture.test:\(secure)
              [Header Rewrite]
              http-request /probe$ header-add X-Probe meow
              [Script]
              request = type=http-request,pattern=/probe$,requires-body=true,script-path=request.js
        script: |
          reply = type=http-response,pattern=/probe$,requires-body=true,script-path=reply.js
        """
    }

    func post(_ url: String, in root: URL, via scheme: String = "http", expected: String) throws {
        let curl = Process()
        curl.executableURL = URL(filePath: "/usr/bin/curl")
        curl.currentDirectoryURL = root
        curl.arguments = [
            "-q", "-fsS", "--http1.1", "--max-time", "5", "--proxy", "\(scheme)://127.0.0.1:\(mixed)",
            "--noproxy", "", "--cacert", "proxy.pem", "-H", "Cookie: test=private-value", "--data", "input", url,
        ]
        let output = Pipe()
        curl.standardOutput = output
        try curl.run()
        let body = output.fileHandleForReading.readDataToEndOfFile()
        curl.waitUntilExit()
        try #require(curl.terminationStatus == 0)
        #expect(String(data: body, encoding: .utf8) == expected)
    }
}
