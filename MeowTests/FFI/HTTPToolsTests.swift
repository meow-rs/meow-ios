import Foundation
@testable import meow_ios
import Network
import Testing

extension MeowCoreBridgeTests {
    @Test
    func `device HTTP settings`() async throws {
        let base = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let folder = base.appending(path: "http-tools")
        defer { try? FileManager.default.removeItem(at: base) }
        #expect(try HTTPSettings.load(in: folder) == HTTPSettings())
        #expect(HTTPSettings.Module("file:///path") == nil)
        #expect(HTTPSettings.Module("https://") == nil)
        #expect(HTTPSettings.Module("https://user@example.org/a") == nil)
        #expect(HTTPSettings.Module("https://example.org/")?.label == "example.org")
        #expect(HTTPSettings.isHost("*.example.org"))
        #expect(!HTTPSettings.isHost("https://example.org"))
        #expect(!HTTPSettings.isHost("*"))

        let url = try await HTTPSettings.certificate(in: folder)
        let original = try Data(contentsOf: url)
        let repeated = try await HTTPSettings.certificate(in: folder)
        #expect(try Data(contentsOf: repeated) == original)
        #expect(url.pathExtension == "cer")
        var module = try #require(HTTPSettings.Module("https://example.org/news.sgmodule?test=1"))
        #expect(module.label == "news")
        module.enabled = false
        var settings = HTTPSettings(mitm: true, hosts: ["api.example.org"], modules: [module])
        try await settings.save(connected: false, in: folder)
        #expect(try HTTPSettings.load(in: folder) == settings)

        // Exercise both directions of the Swift ↔ Rust settings contract.
        let config = base.appending(path: "effective-config.yaml")
        let yaml = "logbook: {enable: false}\ntraffic-ledger: {enable: false}\nrules: ['MATCH,DIRECT']"
        try yaml.write(to: config, atomically: true, encoding: .utf8)
        meow_engine_stop()
        try #require(meow_engine_start(config.path) == 0)
        defer { meow_engine_stop() }
        settings.mitm = false
        let data = try JSONEncoder().encode(settings)
        let json = try #require(String(data: data, encoding: .utf8))
        #expect(meow_engine_apply_http_settings(config.path, json) == 0)
        #expect(try HTTPSettings.load(in: folder) == settings)
        #expect(try String(contentsOf: config, encoding: .utf8) == yaml)
    }

    @Test
    func `capture through local mixed listener`() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let config = folder.appending(path: "effective-config.yaml")
        let secret = UUID().uuidString
        let port = Int.random(in: 49152 ... 59999)
        let proxyPort = UInt16.random(in: 60000 ... 65000)
        let yaml = """
        mixed-port: \(proxyPort)
        external-controller: 127.0.0.1:\(port)
        secret: "\(secret)"
        allow-inbound-loopback: true
        logbook: {enable: false}
        traffic-ledger: {enable: false}
        rules: ['MATCH,DIRECT']
        """
        try yaml.write(to: config, atomically: true, encoding: .utf8)
        meow_engine_stop()
        try #require(meow_engine_start(config.path) == 0)
        defer { meow_engine_stop() }

        let api = MeowAPI(port: port, secret: secret)
        let started = try await startCapture(api)
        let remote = try #require(NWEndpoint.Port(rawValue: proxyPort))
        // An unauthenticated request to our own loopback controller gets a
        // 401. No external network, system proxy settings or test CA needed.
        let host = "127.0.0.1:\(port)"
        let request = "GET http://\(host)/version?test=1 HTTP/1.1\r\nHost: \(host)\r\nConnection: close\r\n\r\n"
        let client = try await send(request, to: remote)
        defer { client.cancel() }
        for _ in 0 ..< 50 {
            if try await api.capture(.current)?.entries.first?.complete == true { break }
            try await Task.sleep(for: .milliseconds(40))
        }
        let stopped = try await api.capture(.stop(started.id))
        #expect(stopped?.stopped != nil)
        #expect(stopped?.entries.first?.status == 401)
        #expect(stopped?.entries.first?.authority == host)
        #expect(stopped?.entries.first?.displayURL == "http://\(host)/version")
        _ = try await api.capture(.clear(started.id))
        let cleared = try await api.capture(.current)
        #expect(cleared == nil)
    }

    /// The controller and mixed listener bind independently.
    private func send(_ request: String, to port: NWEndpoint.Port) async throws -> NWConnection {
        for _ in 0 ..< 30 {
            let client = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
            client.start(queue: .global())
            let error: NWError? = await withCheckedContinuation { continuation in
                client.send(content: Data(request.utf8), completion: .contentProcessed {
                    continuation.resume(returning: $0)
                })
            }
            guard let error else { return client }
            client.cancel()
            guard error == .posix(.ECONNREFUSED) else { throw error }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw URLError(.cannotConnectToHost)
    }

    private func startCapture(_ api: MeowAPI) async throws -> HTTPCapture {
        // The controller binds asynchronously after engine start.
        for _ in 0 ..< 30 {
            do {
                _ = try await api.capture(.current)
                break
            } catch URLError.cannotConnectToHost {
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        let session = try await api.capture(.start(host: "127.0.0.1"))
        return try #require(session)
    }
}
