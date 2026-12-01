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
        }
    }

    var requiresFullLogin: Bool {
        switch self {
        case .reauthRequired, .missingRefreshToken, .missingClientID:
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
    /// Refresh slightly before wall-clock expiry so billing does not race a just-expired JWT.
    static let accessTokenExpirySkew: TimeInterval = 60

    static func tokenEndpoint(issuer: String?) -> URL {
        let trimmed = issuer?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let trimmed, !trimmed.isEmpty else { return defaultTokenEndpoint }
        if trimmed == defaultIssuer { return defaultTokenEndpoint }
        return URL(string: "\(trimmed)/oauth2/token") ?? defaultTokenEndpoint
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

        let response: CursorPlanHTTPResponse
        do {
            response = try await transport.postForm(
                url: material.tokenEndpoint,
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
    /// Before writing, re-reads the file and confirms the scope still holds the same
    /// access/refresh tokens that were used for this refresh. If `grok login` or the
    /// CLI refreshed the same entry concurrently, the newer session is preserved.
    static func persist(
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
            try encoded.write(to: temporary, options: .atomic)
            try FileManager.default.setAttributes(
                [.posixPermissions: NSNumber(value: mode)],
                ofItemAtPath: temporary.path
            )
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
        } else {
            endpoint = fallbackEndpoint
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
