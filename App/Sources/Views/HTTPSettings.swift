import Foundation
import MeowModels
import NetworkExtension
import Security

struct HTTPSettings: Codable, Equatable, Sendable {
    struct Module: Codable, Identifiable, Equatable, Sendable {
        let url: String
        var enabled = true

        var id: String { url }

        init?(_ input: String) {
            let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let source = URL(string: value, encodingInvalidCharacters: false),
                  ["http", "https"].contains(source.scheme?.lowercased()),
                  source.host?.isEmpty == false,
                  source.user == nil
            else { return nil }
            url = value
        }

        var label: String {
            guard let source = URL(string: url), let host = source.host else { return url }
            let name = source.deletingPathExtension().lastPathComponent
            return name.isEmpty || name == "/" ? host : name
        }
    }

    var mitm = false
    var hosts: [String] = []
    var modules: [Module] = []

    static func isHost(_ host: String) -> Bool {
        let name = host.hasPrefix("*.") ? host.dropFirst(2) : host[...]
        return !name.isEmpty && host.utf8.count <= 253 &&
            name.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
                (1 ... 63).contains(label.utf8.count) && label.first != "-" && label.last != "-" &&
                    label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
            }
    }

    static var directory: URL {
        AppGroup.containerURL.appending(path: "http-tools", directoryHint: .isDirectory)
    }

    static func load(in folder: URL = directory) throws -> Self {
        do {
            let data = try Data(contentsOf: folder.appending(path: "settings.json"))
            return try JSONDecoder().decode(Self.self, from: data)
        } catch CocoaError.fileReadNoSuchFile {
            return Self()
        }
    }

    private static func prepare(_ folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [
            .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication,
        ])
        var folder = folder
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try folder.setResourceValues(attributes)
    }

    func save(connected: Bool, in folder: URL = directory) async throws {
        try Self.prepare(folder)
        let data = try JSONEncoder().encode(self)
        guard connected, !MeowAPI.usesMockTransport else {
            try data.write(
                to: folder.appending(path: "settings.json"),
                options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication],
            )
            return
        }
        // PacketTunnelProvider commits settings only after the new rules and
        // HTTPS policy compile. A failed reload keeps the previous generation.
        guard let session = await MeowAPI.tunnelSession(), session.status == .connected else {
            throw URLError(.notConnectedToInternet)
        }
        let (replies, continuation) = AsyncStream<Data>.makeStream()
        try session.sendProviderMessage(Data([0x07]) + data) { reply in
            if let reply { continuation.yield(reply) }
            continuation.finish()
        }
        // A provider can disappear without replying. Late callbacks are
        // harmless after the stream has finished.
        let timeout = Task {
            try await Task.sleep(for: .seconds(30))
            continuation.finish()
        }
        defer { timeout.cancel() }
        let response = await replies.first { _ in true }
        guard response == Data([1]) else { throw MeowAPIError.malformed }
    }

    /// The core inserts the signing identity in a separate, device-local file.
    /// The share sheet receives only the public certificate in DER format.
    static func certificate(in folder: URL = directory) async throws -> URL {
        try await Task.detached(priority: .userInitiated) {
            try prepare(folder)
            let identity = folder.appending(path: "identity.json")
            let creating = !FileManager.default.fileExists(atPath: identity.path)
            if creating {
                try Data("{}".utf8).write(to: identity, options: [
                    .withoutOverwriting, .completeFileProtectionUntilFirstUserAuthentication,
                ])
            }
            guard let pem = meow_mitm_certificate(identity.path) else {
                if creating, (try? Data(contentsOf: identity)) == Data("{}".utf8) {
                    try? FileManager.default.removeItem(at: identity)
                }
                throw MeowAPIError.malformed
            }
            defer { meow_string_free(pem) }
            try FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: identity.path,
            )
            let body = String(cString: pem).split(separator: "\n").filter { !$0.hasPrefix("-----") }.joined()
            guard let der = Data(base64Encoded: body), SecCertificateCreateWithData(nil, der as CFData) != nil else {
                throw MeowAPIError.malformed
            }
            let file = folder.appending(path: "Meow.cer")
            try der.write(to: file, options: .atomic)
            return file
        }.value
    }
}
