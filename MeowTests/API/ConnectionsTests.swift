import Foundation
@testable import meow_ios
import Testing

/// Contract for the Connections half of the meow REST client (T3.4) — the
/// slice consumed by T4.5 Connections Screen.
///
/// The `.disabled("blocked on T4.5")` attribute is deliberate: the REST
/// methods already exist on `MeowAPI`, but the full URLProtocolStub
/// harness for the `@Observable` client (shared with `MeowAPITests.swift`)
/// lands with T4.5 when the Connections Screen goes through end-to-end
/// wiring. Until then these tests exist to:
///
///   1. Compile against today's `Connection` / `ConnectionsResponse`
///      contract from `App/Sources/Services/MeowAPITypes.swift` — if any
///      field gets renamed or retyped, this file fails to build (the point
///      of skeleton tests, per team-lead).
///   2. Pin the endpoint list T4.5 must satisfy: polling `/connections`,
///      `DELETE /connections/{id}`, `DELETE /connections`, plus empty-list
///      and HTTP-error handling.
///
/// Fixture source: `URLProtocolStub` in `MeowTests/Support/URLProtocolStub.swift`.
@Suite("MeowAPI connections endpoints", .tags(.api))
struct ConnectionsTests {
    /// Compile-time anchor: if any of the shapes below drifts, this file
    /// fails to build. That is the point of skeleton tests.
    private static func _contractAnchor(api: MeowAPI) async throws {
        _ = ConnectionsResponse.self
        _ = Connection.self
        _ = Connection.Metadata.self
        _ = MeowAPIError.http(status: 0)
        _ = try await api.getConnections()
        try await api.closeConnection(id: "")
        try await api.closeAllConnections()
    }

    /// Wire-accurate regression fixture for the "连接 (0)" decode failures:
    /// meow-rs 498967e serializes per-connection `metadata` (meow-rs#241)
    /// with ports as JSON numbers (`u16`), nullable `sourceIP`/
    /// `destinationIP`, and extra fields (`dnsMode`, geo-IP arrays, …).
    /// The old Swift model decoded `destinationPort` as `String` and the
    /// IPs as non-optional, so one active connection made the WHOLE
    /// payload undecodable — same failure mode as `Proxy.History.time`
    /// (issue #255). The 0.21.2 pin (`a663364`) then renamed the top-level
    /// totals to camelCase (`uploadTotal` / `downloadTotal`, plus `memory`),
    /// which the snake_case-only `CodingKeys` turned into `keyNotFound`
    /// ("未能读取数据，因为数据丢失") on every poll. This fixture is copied
    /// from what the `Serialize` derives actually emit today.
    @Test func `decodes engine /connections payload with numeric ports and null IPs`() throws {
        let resp = try JSONDecoder().decode(
            ConnectionsResponse.self,
            from: Data(Self.engineFixture.utf8),
        )
        #expect(resp.downloadTotal == 3_842_146)
        #expect(resp.uploadTotal == 486_539)
        let conns = try #require(resp.connections)
        #expect(conns.count == 2)
        #expect(conns[0].metadata?.host == "www.gstatic.com")
        #expect(conns[0].metadata?.destinationPort == "443")
        #expect(conns[0].chains == ["nx", "Proxy"])
        // Direct-IP connection: empty host, IP survives for display.
        #expect(conns[1].metadata?.host.isEmpty == true)
        #expect(conns[1].metadata?.destinationIP == "142.250.72.14")
        #expect(conns[1].metadata?.destinationPort == "8443")
        #expect(conns[1].metadata?.network == "udp")
        // What the detail page shows besides.
        #expect(conns[0].metadata?.sourceIP == "172.19.0.1")
        #expect(conns[0].metadata?.dnsMode == "fake-ip")
        #expect(conns[0].metadata?.sniffHost == "")
        #expect(conns[0].startDate == Date(timeIntervalSince1970: 1_783_779_180))
        #expect(conns[1].metadata?.sourceIP == nil)
        #expect(conns[1].metadata?.dnsMode == "normal")
    }

    private static let engineFixture = """
    {
      "uploadTotal": 486539,
      "downloadTotal": 3842146,
      "memory": 41943040,
      "connections": [
        {
          "id": "0193b1de-7e47-7c1a-8f2e-4babbe1f48da",
          "metadata": {
            "network": "tcp",
            "type": "Https",
            "sourceIP": "172.19.0.1",
            "destinationIP": null,
            "sourcePort": 54321,
            "destinationPort": 443,
            "host": "www.gstatic.com",
            "dnsMode": "fake-ip",
            "process": "",
            "processPath": "",
            "uid": null,
            "sourceGeoIP": [],
            "destinationGeoIP": [],
            "sniffHost": "",
            "inboundName": "tun",
            "inboundPort": 0,
            "specialProxy": ""
          },
          "upload": 42496,
          "download": 384000,
          "start": "1783779180",
          "chains": ["nx", "Proxy"],
          "rule": "MATCH",
          "rulePayload": ""
        },
        {
          "id": "0193b1de-8f2e-7c1a-7e47-4babbe1f48db",
          "metadata": {
            "network": "udp",
            "type": "Socks5",
            "sourceIP": null,
            "destinationIP": "142.250.72.14",
            "sourcePort": 0,
            "destinationPort": 8443,
            "host": "",
            "dnsMode": "normal",
            "process": "",
            "processPath": "",
            "uid": null,
            "sourceGeoIP": [],
            "destinationGeoIP": [],
            "sniffHost": "",
            "inboundName": "tun",
            "inboundPort": 0,
            "specialProxy": ""
          },
          "upload": 189,
          "download": 965,
          "start": "1783779181",
          "chains": ["nx"],
          "rule": "GEOIP",
          "rulePayload": "CN"
        }
      ]
    }
    """

    /// mihomo-compat panels get string ports from the classic API, and the
    /// pre-0.21.2 engine spelled the totals `upload_total` / `download_total`;
    /// the tolerant decoder must keep accepting both.
    @Test func `decodes mihomo-compat string ports and missing metadata`() throws {
        let resp = try JSONDecoder().decode(
            ConnectionsResponse.self,
            from: Data(Self.compatFixture.utf8),
        )
        #expect(resp.downloadTotal == 7)
        #expect(resp.uploadTotal == 3)
        let conns = try #require(resp.connections)
        #expect(conns[0].metadata?.destinationPort == "443")
        // Fields the payload leaves out read as unknown.
        #expect(conns[0].metadata?.sourceIP == nil)
        #expect(conns[0].metadata?.dnsMode == "")
        #expect(conns[0].metadata?.sniffHost == "")
        #expect(conns[1].metadata == nil)
    }

    private static let compatFixture = """
    {
      "upload_total": 3,
      "download_total": 7,
      "connections": [
        {
          "id": "a",
          "metadata": {
            "network": "tcp",
            "host": "github.com",
            "destinationPort": "443"
          },
          "upload": 0,
          "download": 0,
          "start": "1783779180",
          "chains": [],
          "rule": "MATCH",
          "rulePayload": ""
        },
        {
          "id": "b",
          "upload": 0,
          "download": 0,
          "start": "1783779180",
          "chains": [],
          "rule": "MATCH",
          "rulePayload": ""
        }
      ]
    }
    """

    /// Idle engine emits `"connections": null` — must decode as nil, not throw.
    @Test func `decodes null connections list`() throws {
        let fixture = """
        {"upload_total": 0, "download_total": 0, "connections": null}
        """
        let resp = try JSONDecoder().decode(
            ConnectionsResponse.self,
            from: Data(fixture.utf8),
        )
        #expect(resp.connections == nil)
    }

    /// Totals are informational only; a payload without either spelling
    /// must still decode so the list renders.
    @Test func `decodes payload without totals`() throws {
        let fixture = """
        {"connections": []}
        """
        let resp = try JSONDecoder().decode(
            ConnectionsResponse.self,
            from: Data(fixture.utf8),
        )
        #expect(resp.downloadTotal == 0)
        #expect(resp.uploadTotal == 0)
        #expect(resp.connections?.isEmpty == true)
    }

    @Test(
        .disabled("blocked on T4.5"),
    )
    func `GET /connections decodes ConnectionsResponse with non-empty list`() {
        // Expected shape (see MeowAPITypes.swift):
        //   ConnectionsResponse { downloadTotal, uploadTotal, connections: [Connection]? }
        //   Connection { id, metadata: Metadata, upload, download, start, chains, rule, rulePayload }
        //
        // Stub `http://127.0.0.1:<port>/connections` with one entry, assert:
        //   - `resp.connections?.count == 1`
        //   - first connection's `metadata.host` and `metadata.destinationPort` round-trip
        //   - `chains` decodes as ordered array (reversed in the view)
        Issue.record("ConnectionsTests.getConnectionsHappyPath not implemented — skeleton gated on T4.5")
    }

    @Test(
        .disabled("blocked on T4.5"),
    )
    func `GET /connections decodes empty-list payload (null connections)`() {
        // meow emits `"connections": null` when idle. Client must surface
        // `nil` (or `[]`) without throwing — `ConnectionsView` treats either
        // as "empty state" via `resp.connections ?? []`.
        Issue.record("ConnectionsTests.getConnectionsEmptyList not implemented — skeleton gated on T4.5")
    }

    @Test(
        .disabled("blocked on T4.5"),
    )
    func `DELETE /connections/{id} issues correct verb and path`() {
        // Invoke `api.closeConnection(id: "abc-123")`, capture the outbound
        // URLRequest, assert `httpMethod == "DELETE"` and path ends with
        // `/connections/abc-123`. Swipe-to-close row in ConnectionsView
        // relies on this contract.
        Issue.record("ConnectionsTests.closeConnectionByID not implemented — skeleton gated on T4.5")
    }

    @Test(
        .disabled("blocked on T4.5"),
    )
    func `DELETE /connections issues correct verb for close-all`() {
        // Toolbar "Close All" button in ConnectionsView calls
        // `api.closeAllConnections()`. Same stub harness as above but
        // targeting the collection URL (no id suffix).
        Issue.record("ConnectionsTests.closeAllConnections not implemented — skeleton gated on T4.5")
    }

    @Test(
        .disabled("blocked on T4.5"),
    )
    func `non-2xx HTTP status surfaces as MeowAPIError.http`() {
        // Stub `/connections` with 500 status; assert the thrown error
        // matches `MeowAPIError.http(status: 500)`. Baseline behavior for
        // the error overlay the Connections Screen will add during T4.5.
        Issue.record("ConnectionsTests.httpErrorSurfaces not implemented — skeleton gated on T4.5")
    }

    @Test(
        .disabled("blocked on T4.5"),
    )
    func `malformed JSON body surfaces as decoding error`() {
        // Stub `/connections` with `{"downloadTotal": "not-a-number"}`.
        // Swift's JSONDecoder must throw; client must propagate rather
        // than swallow. Polling loop in ConnectionsView.poll() currently
        // silently drops errors — T4.5 replaces that with an error banner.
        Issue.record("ConnectionsTests.malformedPayloadSurfaces not implemented — skeleton gated on T4.5")
    }
}

@MainActor
@Suite("Requests", .tags(.model))
struct RequestHistoryTests {
    private func flow(_ id: String, _ start: Int) -> Connection {
        Connection(
            id: id,
            metadata: .init(network: "tcp", host: "example.org", destinationPort: "443",
                            destinationIP: "192.0.2.5", process: "Meow"),
            upload: 1, download: 2, start: String(start), chains: ["DIRECT"], rule: "MATCH", rulePayload: "",
        )
    }

    private func capture(_ url: String) -> HTTPCapture {
        let entry = HTTPCapture.Entry(
            index: 0, timeMs: 12000, method: "GET", url: url,
            status: 200, elapsedMs: 40, complete: true,
        )
        return HTTPCapture(id: UUID(), options: .init(host: ""), entries: [entry])
    }

    @Test func `recent without capture`() {
        let history = RequestHistory()
        let first = flow("first", 1)
        let second = flow("second", 2)
        let sample = Date(timeIntervalSince1970: 20)
        history.receive([first, second], at: sample)
        history.receive([first])
        #expect(history.rows.map(\.id) == ["second", "first"])
        #expect(history.rows.first?.lastSeen == sample)
        #expect(history.rows.last?.matches("192.0.2") == true)
        #expect(history.rows.last?.matches("meow") == true)
        history.receive([first, second])
        #expect(history.rows.count == 2)
        #expect(history.recent.isEmpty)
        history.close(id: "first")
        history.clearClosed()
        #expect(history.rows.map(\.id) == ["second"])
        history.receive((1 ... 205).map { flow(String($0), $0) })
        history.receive([])
        #expect(history.rows.count == 200)
        #expect(history.rows.last?.id == "6")
    }

    @Test func `matching and ambiguous exchanges`() {
        let history = RequestHistory()
        let first = flow("first", 10)
        history.receive([first])
        history.updateCapture(capture("https://example.org/feed?query=1"))
        #expect(history.rows.count == 1)
        #expect(history.rows.first?.entries.first?.displayURL == "https://example.org/feed")
        #expect(history.rows.first?.matches("feed") == true)
        #expect(history.rows.first?.matches("query") == false)
        history.receive([first, flow("second", 11)])
        #expect(history.rows.count == 3)
        #expect(history.rows.first?.connection == nil)
        history.updateCapture(capture("https://example.org:8443/feed"))
        #expect(history.rows.first?.connection == nil)
        history.updateCapture(nil)
        #expect(history.rows.count == 2)
        history.receive([])
        history.updateCapture(capture("https://other.example.org/"))
        #expect(history.rows.count == 3)
        history.clearClosed()
        history.receive([])
        #expect(history.rows.isEmpty)
    }

    @Test func `URL redaction and address matching`() {
        let entry = capture("http://user@[::1]:8080/v1/health?q=1#section").entries[0]
        #expect(entry.displayURL == "http://[::1]:8080/v1/health")
        #expect(entry.authority == "[::1]:8080")
        let filtered = capture("HTTPS://example.org/feed?ids[]=1|2&filter={open}#top").entries[0]
        #expect(filtered.displayURL == "https://example.org/feed")
        #expect(filtered.authority == "example.org:443")
        #expect(filtered.path == "/feed")
        #expect(capture("broken").entries[0].displayURL == "—")
        #expect(capture("ftp://example.org/file").entries[0].displayURL == "—")
    }
}
