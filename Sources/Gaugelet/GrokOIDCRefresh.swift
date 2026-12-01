import Darwin
import Foundation

/// Materials needed to refresh a Grok Build CLI OIDC session and write it back
/// to the same `auth.json` entry the CLI uses.
struct GrokOIDCMaterial: Equatable, Sendable {
    var accessToken: String?
    var userID: String?
    var refreshToken: String?
    var clientID: String?
    var tokenEndpoint: URL
    var scopeKey: String
    /// Wall-clock expiry of `accessToken`, when known.
    var expiresAt: Date?

    var canRefresh: Bool {
        guard let refreshToken, !refreshToken.isEmpty else { return false }
        guard let clientID, !clientID.isEmpty else { return false }
        return true
    }
}

struct GrokRefreshedTokens: Equatable, Sendable {
    var accessToken: String
    var refreshToken: String
    var expiresAt: Date?
}

enum GrokOIDCRefreshError: Equatable, LocalizedError, Sendable {
    case missingRefreshToken
    case missingClientID
    case reauthRequired
    case httpStatus(Int)
    case invalidResponse
    case timedOut
    case persistFailed
    case untrustedTokenEndpoint

    var errorDescription: String? {
        switch self {
        case .missingRefreshToken:
            "Grok refresh skipped: no refresh_token in auth.json."
        case .missingClientID:
            "Grok refresh skipped: missing oidc_client_id."
        case .reauthRequired:
            "Grok session expired. Run `grok login` to re-authenticate."
        case .httpStatus(let status):
            "Grok token refresh failed (HTTP \(status))."
        case .invalidResponse:
            "Grok token refresh returned an unusable response."
        case .timedOut:
            "Grok token refresh timed out."
        case .persistFailed:
            "Grok refreshed the sign-in, but auth.json could not be updated."
        case .untrustedTokenEndpoint:
            "Grok refresh refused: token endpoint is not a trusted xAI issuer."
        }
    }

    var requiresFullLogin: Bool {
        switch self {
        case .reauthRequired, .missingRefreshToken, .missingClientID, .untrustedTokenEndpoint:
            true
        case .httpStatus, .invalidResponse, .timedOut, .persistFailed:
            false
        }
    }
}

enum GrokPersistResult: Equatable, Sendable {
    case updated
    /// Another process changed the same scope while refresh was in flight.
    case preservedConcurrent(GrokOIDCMaterial)
}

enum GrokOIDCRefresh {
    static let defaultIssuer = "https://auth.x.ai"
    static let defaultTokenEndpoint = URL(string: "https://auth.x.ai/oauth2/token")!
    /// Hosts that may receive a Grok OIDC refresh_token. Scheme must be https.
    static let trustedIssuerHosts: Set<String> = ["auth.x.ai"]
    /// Refresh slightly before wall-clock expiry so billing does not race a just-expired JWT.
    static let accessTokenExpirySkew: TimeInterval = 60

    /// Resolves a token endpoint only for allowlisted https issuers. Unknown,
    /// http, or host-mismatched `oidc_issuer` values fall back to the pinned
    /// xAI endpoint so a tampered auth.json cannot redirect the refresh_token.
    static func tokenEndpoint(issuer: String?) -> URL {
        let trimmed = issuer?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let trimmed, !trimmed.isEmpty else { return defaultTokenEndpoint }
        if trimmed == defaultIssuer { return defaultTokenEndpoint }
        guard let endpoint = trustedTokenEndpoint(fromIssuer: trimmed) else {
            return defaultTokenEndpoint
        }
        return endpoint
    }

    /// True when `url` is an https token endpoint on an allowlisted issuer host.
    static func isTrustedTokenEndpoint(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return false
        }
        guard components.scheme?.lowercased() == "https" else { return false }
        guard components.user == nil, components.password == nil else { return false }
        guard let host = components.host?.lowercased(),
              trustedIssuerHosts.contains(host)
        else {
            return false
        }
        if let port = components.port, port != 443 {
            return false
        }
        let path = components.path
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .lowercased()
        guard path == "oauth2/token" else { return false }
        guard components.query == nil, components.fragment == nil else { return false }
        return true
    }

    static func clientID(from entry: [String: Any], scopeKey: String) -> String? {
        if let raw = entry["oidc_client_id"] as? String {
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if (1...128).contains(value.count) { return value }
        }
        if let separator = scopeKey.range(of: "::", options: .backwards) {
            let suffix = scopeKey[separator.upperBound...]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if (1...128).contains(suffix.count) { return suffix }
        }
        return nil
    }

    static func isAccessExpired(_ expiresAt: Date?, now: Date, skew: TimeInterval = accessTokenExpirySkew) -> Bool {
        guard let expiresAt else { return false }
        return expiresAt.timeIntervalSince(now) <= skew
    }

    static func refresh(
        material: GrokOIDCMaterial,
        transport: any CursorPlanTransport
    ) async throws -> GrokRefreshedTokens {
        guard let refreshToken = material.refreshToken, !refreshToken.isEmpty else {
            throw GrokOIDCRefreshError.missingRefreshToken
        }
        guard let clientID = material.clientID, !clientID.isEmpty else {
            throw GrokOIDCRefreshError.missingClientID
        }

        // Defense in depth: never POST refresh_token except to a trusted endpoint.
        let endpoint: URL
        if isTrustedTokenEndpoint(material.tokenEndpoint) {
            endpoint = material.tokenEndpoint
        } else if isTrustedTokenEndpoint(defaultTokenEndpoint) {
            endpoint = defaultTokenEndpoint
        } else {
            throw GrokOIDCRefreshError.untrustedTokenEndpoint
        }

        let response: CursorPlanHTTPResponse
        do {
            response = try await transport.postForm(
                url: endpoint,
                fields: [
                    "grant_type": "refresh_token",
                    "refresh_token": refreshToken,
                    "client_id": clientID
                ]
            )
        } catch let error as CursorPlanError where error == .timedOut {
            throw GrokOIDCRefreshError.timedOut
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw GrokOIDCRefreshError.timedOut
        }

        if response.statusCode == 400 || response.statusCode == 401 {
            throw GrokOIDCRefreshError.reauthRequired
        }
        guard (200...299).contains(response.statusCode) else {
            throw GrokOIDCRefreshError.httpStatus(response.statusCode)
        }
        guard response.body.count <= CursorPlanParser.maximumResponseBytes else {
            throw GrokOIDCRefreshError.invalidResponse
        }
        guard let json = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any] else {
            throw GrokOIDCRefreshError.invalidResponse
        }

        let access = (json["access_token"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard CursorPlanParser.acceptedToken(access) != nil else {
            throw GrokOIDCRefreshError.invalidResponse
        }

        let nextRefresh: String
        if let rotated = (json["refresh_token"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !rotated.isEmpty {
            nextRefresh = rotated
        } else {
            nextRefresh = refreshToken
        }

        let expiresAt: Date?
        if let expiresIn = json["expires_in"] as? Double, expiresIn > 0, expiresIn.isFinite {
            expiresAt = Date().addingTimeInterval(expiresIn)
        } else if let expiresIn = json["expires_in"] as? Int, expiresIn > 0 {
            expiresAt = Date().addingTimeInterval(TimeInterval(expiresIn))
        } else if let expiresInNumber = json["expires_in"] as? NSNumber,
                  CFGetTypeID(expiresInNumber) != CFBooleanGetTypeID() {
            let expiresIn = expiresInNumber.doubleValue
            expiresAt = expiresIn > 0 ? Date().addingTimeInterval(expiresIn) : nil
        } else {
            expiresAt = CursorPlanParser.parseDate(json["expires_at"])
        }

        return GrokRefreshedTokens(
            accessToken: access,
            refreshToken: nextRefresh,
            expiresAt: expiresAt
        )
    }

    /// Atomically updates only `key`, `refresh_token`, and `expires_at` on one scope entry.
    /// Preserves the existing file mode when readable; otherwise uses `0o600`.
    /// Never logs token values.
    ///
    /// Holds an exclusive lock for the full read/compare/write so concurrent Gaugelet
    /// refreshes cannot interleave. Before writing, re-reads the file and confirms the
    /// scope still holds the same access/refresh tokens that were used for this refresh.
    /// If `grok login` or the CLI refreshed the same entry concurrently, the newer
    /// session is preserved.
    static func persist(
        at authURL: URL,
        expected: GrokOIDCMaterial,
        tokens: GrokRefreshedTokens
    ) throws -> GrokPersistResult {
        try withAuthFileLock(at: authURL) {
            try persistLocked(at: authURL, expected: expected, tokens: tokens)
        }
    }

    static func material(
        from entry: [String: Any],
        scopeKey: String,
        fallbackEndpoint: URL = defaultTokenEndpoint
    ) -> GrokOIDCMaterial {
        let issuer = stringField(entry, "oidc_issuer")
            ?? (scopeKey.hasPrefix("https://auth.x.ai") ? defaultIssuer : nil)
        let refresh = stringField(entry, "refresh_token")
        let access = stringField(entry, "key")
            ?? stringField(entry, "access_token")
            ?? stringField(entry, "accessToken")
            ?? stringField(entry, "token")
        let endpoint: URL
        if let issuer, !issuer.isEmpty {
            endpoint = tokenEndpoint(issuer: issuer)
        } else if isTrustedTokenEndpoint(fallbackEndpoint) {
            endpoint = fallbackEndpoint
        } else {
            endpoint = defaultTokenEndpoint
        }
        return GrokOIDCMaterial(
            accessToken: access.flatMap { CursorPlanParser.acceptedToken($0) },
            userID: CursorPlanParser.safeUserID(entry["user_id"] ?? entry["userId"]),
            refreshToken: refresh.flatMap { CursorPlanParser.acceptedToken($0) },
            clientID: clientID(from: entry, scopeKey: scopeKey),
            tokenEndpoint: endpoint,
            scopeKey: scopeKey,
            expiresAt: CursorPlanParser.parseDate(entry["expires_at"]) ?? CursorPlanParser.parseDate(entry["expiresAt"])
        )
    }

    private static func persistLocked(
        at authURL: URL,
        expected: GrokOIDCMaterial,
        tokens: GrokRefreshedTokens
    ) throws -> GrokPersistResult {
        let data: Data
        do {
            data = try Data(contentsOf: authURL)
        } catch {
            throw GrokOIDCRefreshError.persistFailed
        }
        guard data.count <= 262_144,
              var root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              var entry = root[expected.scopeKey] as? [String: Any]
        else {
            throw GrokOIDCRefreshError.persistFailed
        }

        let currentAccess = stringField(entry, "key")
            ?? stringField(entry, "access_token")
            ?? stringField(entry, "accessToken")
            ?? stringField(entry, "token")
        let currentRefresh = stringField(entry, "refresh_token")
        if !sameOptionalToken(currentAccess, expected.accessToken)
            || !sameOptionalToken(currentRefresh, expected.refreshToken)
        {
            let concurrent = material(from: entry, scopeKey: expected.scopeKey, fallbackEndpoint: expected.tokenEndpoint)
            return .preservedConcurrent(concurrent)
        }

        entry["key"] = tokens.accessToken
        entry["refresh_token"] = tokens.refreshToken
        if let expiresAt = tokens.expiresAt {
            entry["expires_at"] = iso8601String(expiresAt)
        } else {
            entry.removeValue(forKey: "expires_at")
            entry.removeValue(forKey: "expiresAt")
        }
        root[expected.scopeKey] = entry

        let encoded: Data
        do {
            encoded = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
        } catch {
            throw GrokOIDCRefreshError.persistFailed
        }

        let mode = existingPOSIXPermissions(at: authURL) ?? 0o600
        let temporary = authURL
            .deletingLastPathComponent()
            .appendingPathComponent(".\(authURL.lastPathComponent).gaugelet-\(UUID().uuidString).tmp")

        do {
            try writeCredentialFile(encoded, to: temporary, mode: 0o600)
            if mode != 0o600 {
                try FileManager.default.setAttributes(
                    [.posixPermissions: NSNumber(value: mode)],
                    ofItemAtPath: temporary.path
                )
            }
            _ = try FileManager.default.replaceItemAt(authURL, withItemAt: temporary)
            try? FileManager.default.setAttributes(
                [.posixPermissions: NSNumber(value: mode)],
                ofItemAtPath: authURL.path
            )
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw GrokOIDCRefreshError.persistFailed
        }
        return .updated
    }

    /// Creates `url` with restrictive permissions before writing credential bytes.
    private static func writeCredentialFile(_ data: Data, to url: URL, mode: Int) throws {
        let path = url.path
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode_t(mode))
        guard fd >= 0 else {
            throw GrokOIDCRefreshError.persistFailed
        }
        defer { close(fd) }

        var written = 0
        let bytes = [UInt8](data)
        while written < bytes.count {
            let result = bytes.withUnsafeBufferPointer { buffer -> Int in
                guard let base = buffer.baseAddress else { return -1 }
                return write(fd, base.advanced(by: written), bytes.count - written)
            }
            if result < 0 {
                throw GrokOIDCRefreshError.persistFailed
            }
            written += result
        }
        if fchmod(fd, mode_t(mode)) != 0 {
            throw GrokOIDCRefreshError.persistFailed
        }
    }

    /// Exclusive advisory lock covering read/compare/write for one auth.json.
    private static func withAuthFileLock<T>(at authURL: URL, _ body: () throws -> T) throws -> T {
        let lockURL = authURL
            .deletingLastPathComponent()
            .appendingPathComponent(".\(authURL.lastPathComponent).gaugelet.lock")
        let fd = open(lockURL.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw GrokOIDCRefreshError.persistFailed
        }
        defer {
            _ = flock(fd, LOCK_UN)
            close(fd)
        }
        guard flock(fd, LOCK_EX) == 0 else {
            throw GrokOIDCRefreshError.persistFailed
        }
        return try body()
    }

    private static func trustedTokenEndpoint(fromIssuer issuer: String) -> URL? {
        guard let components = URLComponents(string: issuer) else { return nil }
        guard components.scheme?.lowercased() == "https" else { return nil }
        guard components.user == nil, components.password == nil else { return nil }
        guard let host = components.host?.lowercased(),
              trustedIssuerHosts.contains(host)
        else {
            return nil
        }
        if let port = components.port, port != 443 {
            return nil
        }
        let path = components.path
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        // Issuer must be the origin (or empty path). Reject nested paths that would
        // invent a different token URL shape.
        guard path.isEmpty else { return nil }
        guard components.query == nil, components.fragment == nil else { return nil }

        var endpoint = URLComponents()
        endpoint.scheme = "https"
        endpoint.host = host
        endpoint.path = "/oauth2/token"
        return endpoint.url
    }

    private static func stringField(_ entry: [String: Any], _ key: String) -> String? {
        guard let raw = entry[key] as? String else { return nil }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private static func sameOptionalToken(_ lhs: String?, _ rhs: String?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil):
            return true
        case let (left?, right?):
            return left == right
        default:
            return false
        }
    }

    private static func existingPOSIXPermissions(at url: URL) -> Int? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let permissions = attributes[.posixPermissions] as? NSNumber
        else { return nil }
        return permissions.intValue
    }

    private static func iso8601String(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
}
