import Foundation

/// TheOrcDev fork: read-only bridge to the local CLIProxyAPI hub (`~/.cli-proxy-api`).
///
/// Every account the hub holds (Claude, Codex) becomes its own OpenUsage row. Usage calls are tunnelled
/// through the hub's management `api-call` endpoint with a `$TOKEN$` placeholder, so the hub injects (and
/// refreshes) each login's token itself. OpenUsage never reads, refreshes, rotates or stores a hub token —
/// it only reads non-secret fields (type, email, plan, disabled) from the auth files to label rows.
enum CLIProxyHub {
    static let authDir = ("~/.cli-proxy-api" as NSString).expandingTildeInPath
    static let tokenPlaceholder = "$TOKEN$"
    static var managementKeyPath: String { authDir + "/management-key" }
    static var configPath: String { authDir + "/config.yaml" }

    struct Account: Sendable, Hashable {
        let fileName: String
        let type: String
        let email: String
        let plan: String?

        /// Stable, dot-free id fragment (dots would collide with "<provider>.<metric>" ids).
        var slug: String {
            String(email.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" })
        }
    }

    /// Accounts in the hub's auth dir, sorted by email. Reads only non-secret fields.
    static func discoverAccounts(types: Set<String> = ["claude", "codex"]) -> [Account] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: authDir) else { return [] }
        var accounts: [Account] = []
        for name in names where name.hasSuffix(".json") {
            guard let data = fm.contents(atPath: authDir + "/" + name),
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let type = object["type"] as? String, types.contains(type),
                  object["disabled"] as? Bool != true
            else { continue }
            let email = (object["email"] as? String)?.nilIfEmpty ?? name
            let plan = (object["plan_type"] as? String)?.nilIfEmpty
            accounts.append(Account(fileName: name, type: type, email: email, plan: plan))
        }
        return accounts.sorted { ($0.type, $0.email) < ($1.type, $1.email) }
    }

    static func baseURL() -> URL {
        var port = 8317
        if let text = try? String(contentsOfFile: configPath, encoding: .utf8) {
            for line in text.split(separator: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard trimmed.hasPrefix("port:") else { continue }
                let value = trimmed.dropFirst(5).trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                if let parsed = Int(value) { port = parsed }
                break
            }
        }
        return URL(string: "http://127.0.0.1:\(port)")!
    }

    /// Read at call time, never cached or logged.
    static func managementKey() -> String? {
        (try? String(contentsOfFile: managementKeyPath, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    }
}

enum CLIProxyHubError: Error, LocalizedError, Equatable {
    case noKey
    case unreachable
    case loginMissing
    case noToken
    case keyRejected
    case invalidResponse
    case failed(Int)

    var errorDescription: String? {
        switch self {
        case .noKey: return "No CLIProxyAPI management key found in ~/.cli-proxy-api."
        case .unreachable: return "Can’t reach the local CLIProxyAPI hub. Is it running?"
        case .loginMissing: return "This login is no longer on the CLIProxyAPI hub."
        case .noToken: return "The hub has no working sign-in for this login. Sign it in again on the hub."
        case .keyRejected: return "The CLIProxyAPI hub rejected the management key."
        case .invalidResponse: return "The CLIProxyAPI hub sent an answer OpenUsage can’t read."
        case .failed(let status): return "The CLIProxyAPI hub answered with an error (HTTP \(status))."
        }
    }
}

/// Maps hub auth-file names to the hub's `auth_index`, refreshed at most every 10 minutes.
actor CLIProxyHubIndex {
    static let shared = CLIProxyHubIndex()

    private var indexByFile: [String: String] = [:]
    private var fetchedAt: Date?
    private let http: any HTTPClient = URLSessionHTTPClient()

    func authIndex(for fileName: String) async throws -> String {
        if let fetchedAt, Date().timeIntervalSince(fetchedAt) < 600, let index = indexByFile[fileName] {
            return index
        }
        try await reload()
        guard let index = indexByFile[fileName] else { throw CLIProxyHubError.loginMissing }
        return index
    }

    func invalidate() { fetchedAt = nil }

    private func reload() async throws {
        guard let key = CLIProxyHub.managementKey() else { throw CLIProxyHubError.noKey }
        let response: HTTPResponse
        do {
            response = try await http.send(HTTPRequest(
                method: "GET",
                url: CLIProxyHub.baseURL().appending(path: "v0/management/auth-files"),
                headers: ["Authorization": "Bearer \(key)", "Accept": "application/json"],
                timeout: 8
            ))
        } catch {
            throw CLIProxyHubError.unreachable
        }
        if response.statusCode == 401 { throw CLIProxyHubError.keyRejected }
        guard (200..<300).contains(response.statusCode),
              let object = ProviderParse.jsonObject(response.body),
              let files = object["files"] as? [[String: Any]]
        else {
            throw CLIProxyHubError.failed(response.statusCode)
        }
        var map: [String: String] = [:]
        for file in files {
            if let name = file["name"] as? String, let index = file["auth_index"] as? String {
                map[name] = index
            }
        }
        indexByFile = map
        fetchedAt = Date()
    }
}

/// An `HTTPClient` that sends each request through the hub as the given login. Callers pass
/// `CLIProxyHub.tokenPlaceholder` as the access token; the hub swaps in the real one.
struct CLIProxyHubTunnel: HTTPClient {
    let fileName: String
    private let http: any HTTPClient = URLSessionHTTPClient()

    init(fileName: String) {
        self.fileName = fileName
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        guard let key = CLIProxyHub.managementKey() else { throw CLIProxyHubError.noKey }
        let index = try await CLIProxyHubIndex.shared.authIndex(for: fileName)
        var payload: [String: Any] = [
            "auth_index": index,
            "method": request.method,
            "url": request.url.absoluteString,
            "header": request.headers
        ]
        if let body = request.body { payload["data"] = String(decoding: body, as: UTF8.self) }

        let response: HTTPResponse
        do {
            response = try await http.send(HTTPRequest(
                method: "POST",
                url: CLIProxyHub.baseURL().appending(path: "v0/management/api-call"),
                headers: [
                    "Authorization": "Bearer \(key)",
                    "Accept": "application/json",
                    "Content-Type": "application/json"
                ],
                body: try JSONSerialization.data(withJSONObject: payload),
                timeout: request.timeout + 10
            ))
        } catch {
            throw CLIProxyHubError.unreachable
        }

        guard (200..<300).contains(response.statusCode) else {
            let message = (ProviderParse.jsonObject(response.body)?["error"] as? String ?? "").lowercased()
            switch response.statusCode {
            case 401: throw CLIProxyHubError.keyRejected
            case 400 where message.contains("auth credential not found"):
                await CLIProxyHubIndex.shared.invalidate()
                throw CLIProxyHubError.loginMissing
            case 400 where message.contains("token"): throw CLIProxyHubError.noToken
            default: throw CLIProxyHubError.failed(response.statusCode)
            }
        }

        guard let envelope = ProviderParse.jsonObject(response.body),
              let status = ProviderParse.number(envelope["status_code"])
        else {
            throw CLIProxyHubError.invalidResponse
        }
        var headers: [String: String] = [:]
        for (name, values) in envelope["header"] as? [String: [String]] ?? [:] where !values.isEmpty {
            headers[name.lowercased()] = values.joined(separator: ", ")
        }
        let body = envelope["body"] as? String ?? ""
        return HTTPResponse(statusCode: Int(status), headers: headers, body: Data(body.utf8))
    }
}
