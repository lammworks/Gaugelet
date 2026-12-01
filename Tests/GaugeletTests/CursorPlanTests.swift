import Foundation
import LocalAuthentication
import Security
import XCTest
@testable import Gaugelet

final class CursorPlanTests: XCTestCase {
    private let weeklyStart = "2026-10-18T06:32:13.504Z"
    private let weeklyEnd = "2026-10-25T06:32:13.504Z"

    func testWeeklyPoolKeepsOneIncludedMeterAndPrepaidOtherModels() throws {
        let current = try periodJSON(
            start: weeklyStart,
            end: weeklyEnd,
            total: 1.112013719649788,
            auto: 1.112013719649788,
            api: 0,
            prepaidCents: 1840
        )
        let summary = Data(#"""
        {"membershipType":"unified_ultra","billingCycleStart":"2026-10-01T00:00:00.000Z","billingCycleEnd":"2026-11-01T00:00:00.000Z","individualUsage":{"plan":{"used":0,"limit":55395,"totalPercentUsed":0}}}
        """#.utf8)
        let grok = Data(#"""
        {"config":{"creditUsagePercent":50,"currentPeriod":{"type":"USAGE_PERIOD_TYPE_WEEKLY"}}}
        """#.utf8)

        let snapshot = try CursorPlanParser.snapshot(
            currentPeriod: current,
            usageSummary: summary,
            grokCredits: grok,
            hasCursorSession: true,
            now: Date(timeIntervalSince1970: 1_800_000_000)
        )

        XCTAssertEqual(snapshot.plan, .cursor)
        XCTAssertEqual(snapshot.billingShape, .weeklyPool)
        XCTAssertEqual(snapshot.planName, "X Subscription")
        XCTAssertEqual(snapshot.limits.map(\.id), ["cursor:included", "cursor:models"])
        XCTAssertEqual(snapshot.limits.first?.remainingPercent, 99)
        XCTAssertEqual(snapshot.limits.first?.contextNote, "Weekly pool · Grok and Cursor")
        XCTAssertFalse(snapshot.limits.contains { $0.remainingPercent == 50 || $0.remainingPercent == 100 })
        XCTAssertNil(snapshot.limits.first { $0.id == "cursor:api" })
        XCTAssertEqual(
            snapshot.limits.first?.resetDate,
            FixtureDate.fractional.date(from: weeklyEnd)
        )
        XCTAssertEqual(snapshot.credits.first { $0.id == "cursor:other-models" }?.displayValue, "Prepaid")
        XCTAssertEqual(snapshot.credits.first { $0.id == "cursor:additional" }?.displayValue, "$18.40")
        XCTAssertEqual(snapshot.plan, .cursor)
    }

    func testLegacyMonthlyPlanShowsDistinctIncludedPools() throws {
        let current = try periodJSON(
            start: "2026-10-01T00:00:00.000Z",
            end: "2026-11-01T00:00:00.000Z",
            total: 40,
            auto: 20,
            api: 55,
            planName: "Pro",
            prepaidCents: nil
        )

        let snapshot = try CursorPlanParser.parseCurrentPeriod(current)

        XCTAssertEqual(snapshot.billingShape, .legacyCycle)
        XCTAssertEqual(snapshot.planName, "Cursor Pro")
        XCTAssertEqual(snapshot.limits.map(\.id), ["cursor:included", "cursor:models", "cursor:api"])
        XCTAssertEqual(snapshot.limits.map(\.name), ["Included usage", "Auto", "API"])
        XCTAssertEqual(snapshot.limits.map(\.remainingPercent), [60, 80, 45])
        XCTAssertTrue(snapshot.credits.isEmpty)
    }

    func testLegacyPlanOmitsPoolsThatRepeatTheIncludedPercent() throws {
        let current = try periodJSON(
            start: "2026-10-01T00:00:00.000Z",
            end: "2026-11-01T00:00:00.000Z",
            total: 30,
            auto: 30,
            api: 30,
            planName: nil,
            prepaidCents: nil
        )

        let snapshot = try CursorPlanParser.parseCurrentPeriod(current)

        XCTAssertEqual(snapshot.limits.map(\.id), ["cursor:included"])
        XCTAssertEqual(snapshot.planName, "Cursor plan")
    }

    func testMissingPercentsStayUnavailable() {
        let body = Data(#"{"billingCycleStart":"2026-10-18T00:00:00Z","billingCycleEnd":"2026-10-25T00:00:00Z","planUsage":{}}"#.utf8)
        XCTAssertThrowsError(try CursorPlanParser.parseCurrentPeriod(body)) { error in
            XCTAssertEqual(error as? CursorPlanError, .noUsage)
        }
    }

    func testRejectedTokenAndMissingSessionStaySignedOut() throws {
        let rejected = CursorPlanParser.interpret(
            statusCode: 401,
            body: Data("nope".utf8),
            now: Date(timeIntervalSince1970: 1_800_000_000),
            source: .cursorPlan
        )
        guard case .signedOut(let rejectedSnapshot) = rejected else {
            return XCTFail("Expected a signed-out reading")
        }
        XCTAssertFalse(rejectedSnapshot.isSignedIn)
        XCTAssertTrue(rejectedSnapshot.limits.isEmpty)

        let summary = Data(#"{"individualUsage":{"plan":{"totalPercentUsed":0,"limit":100}}}"#.utf8)
        let missing = try CursorPlanParser.snapshot(
            currentPeriod: nil,
            usageSummary: summary,
            grokCredits: nil,
            hasCursorSession: false
        )
        XCTAssertFalse(missing.isSignedIn)
        XCTAssertTrue(missing.limits.isEmpty)
    }

    func testGrokFallbackIsTheOnlyMeterWithoutACursorSession() throws {
        let grok = Data(#"""
        {"config":{"creditUsagePercent":40,"currentPeriod":{"type":"USAGE_PERIOD_TYPE_WEEKLY","end":"2026-10-25T06:32:13.504Z"}}}
        """#.utf8)
        let summary = Data(#"{"individualUsage":{"plan":{"totalPercentUsed":0}}}"#.utf8)
        let snapshot = try CursorPlanParser.snapshot(
            currentPeriod: nil,
            usageSummary: summary,
            grokCredits: grok,
            hasCursorSession: false
        )

        XCTAssertEqual(snapshot.source, .grokPlan)
        XCTAssertEqual(snapshot.billingShape, .weeklyPool)
        XCTAssertEqual(snapshot.planName, "Grok")
        XCTAssertEqual(snapshot.limits.map(\.id), ["cursor:grok-included"])
        XCTAssertEqual(snapshot.limits.first?.remainingPercent, 60)
        XCTAssertEqual(snapshot.limits.first?.contextNote, "One shared weekly plan")
    }

    func testGrokCreditsResponseKeepsTheWeeklyPoolAndProductBreakdown() throws {
        let body = Data(#"""
        {
          "subscriptionTier": "SuperGrok",
          "config": {
            "currentPeriod": {
              "type": "USAGE_PERIOD_TYPE_WEEKLY",
              "start": "2026-07-07T10:46:52.885620+00:00",
              "end": "2026-07-14T10:46:52.885620+00:00"
            },
            "creditUsagePercent": 46,
            "productUsage": [
              { "product": "GrokBuild", "usagePercent": 41 },
              { "product": "API", "usagePercent": 5 }
            ],
            "prepaidBalance": { "val": 1840 },
            "onDemandCap": { "val": 5000 },
            "onDemandUsed": { "val": 1250 },
            "isUnifiedBillingUser": true
          }
        }
        """#.utf8)

        let snapshot = try CursorPlanParser.parseGrokCredits(body, now: Date(timeIntervalSince1970: 1_800_000_000))

        XCTAssertEqual(snapshot.planName, "SuperGrok")
        XCTAssertEqual(snapshot.billingShape, .weeklyPool)
        XCTAssertEqual(snapshot.limits.map(\.id), ["cursor:grok-included", "cursor:grok-on-demand"])
        XCTAssertEqual(snapshot.limits.map(\.remainingPercent), [54, 75])
        XCTAssertEqual(snapshot.grokProductShares.map(\.name), ["Grok Build", "API"])
        XCTAssertEqual(snapshot.grokProductShares.map(\.usedPercent), [41, 5])
        XCTAssertEqual(snapshot.credits.first?.id, "grok:prepaid")
        XCTAssertEqual(snapshot.credits.first?.displayValue, "$18.40")
        XCTAssertEqual(
            snapshot.limits.first?.resetDate,
            FixtureDate.fractional.date(from: "2026-07-14T10:46:52.885620+00:00")
        )
    }

    func testSuperPlanProductsAreSharesOfOneWeeklyPool() throws {
        let body = Data(#"""
        {"subscriptionTier":"Super","config":{"creditUsagePercent":93,"currentPeriod":{"type":"USAGE_PERIOD_TYPE_WEEKLY","end":"2026-11-17T00:00:00Z"},"productUsage":[{"product":"Cursor","usagePercent":43},{"product":"GrokBot","usagePercent":42},{"product":"Bugbot","usagePercent":5},{"product":"GrokChat","usagePercent":2},{"product":"GrokVoice","usagePercent":1}]}}
        """#.utf8)
        let snapshot = try CursorPlanParser.parseGrokCredits(body)
        XCTAssertEqual(snapshot.limits.map(\.id), ["cursor:grok-included"])
        XCTAssertEqual(snapshot.limits.first?.remainingPercent, 7)
        XCTAssertEqual(snapshot.grokProductShares.map(\.name), ["Cursor", "Grok Bot", "Bugbot", "Grok Chat", "Grok Voice"])
        XCTAssertEqual(snapshot.grokProductShares.map(\.usedPercent), [43, 42, 5, 2, 1])
        XCTAssertEqual(snapshot.grokProductShares.map(\.usedPercent).reduce(0, +), 93)
        XCTAssertEqual(snapshot.menuBarLimit(pinnedID: "cursor:grok-product:grokbot")?.remainingPercent, 7)
        XCTAssertFalse(snapshot.grokProductShares.contains { $0.detail.contains("% left") })
    }

    func testMenuBarShowsEachServiceRemainingAndMarksStale() throws {
        let chatgpt = UsageSnapshot(
            planName: "ChatGPT Plus",
            limits: [UsageLimit(id: "five-hour", name: "5-hour limit", remainingPercent: 90, resetDate: nil)],
            lastUpdated: Date(timeIntervalSince1970: 1_800_000_000),
            isSignedIn: true,
            note: "",
            source: .codexAppServer,
            sourceDetail: "Test"
        )
        let grok = try CursorPlanParser.parseGrokCredits(Data(#"""
        {"config":{"creditUsagePercent":93,"currentPeriod":{"type":"USAGE_PERIOD_TYPE_WEEKLY","end":"2026-11-17T00:00:00Z"},"productUsage":[{"product":"GrokBot","usagePercent":42}]}}
        """#.utf8))
        XCTAssertEqual(
            GaugeletMenuBarStatus.title(chatgpt: .live(chatgpt), cursor: .live(grok), cursorEnabled: true, showPercentage: true),
            "GPT 90% · G 7%"
        )
        XCTAssertEqual(
            GaugeletMenuBarStatus.title(chatgpt: .live(chatgpt), cursor: .live(grok), cursorEnabled: false, showPercentage: true),
            "90%"
        )
        XCTAssertEqual(
            GaugeletMenuBarStatus.title(
                chatgpt: .stale(snapshot: chatgpt, errorMessage: "offline", failedAt: Date()),
                cursor: .live(grok),
                cursorEnabled: true,
                showPercentage: true
            ),
            "GPT ! · G 7%"
        )
        XCTAssertFalse(
            GaugeletMenuBarStatus.title(
                chatgpt: .stale(snapshot: chatgpt, errorMessage: "offline", failedAt: Date()),
                cursor: .unavailable(errorMessage: "nope"),
                cursorEnabled: true,
                showPercentage: true
            ).contains("90")
        )
    }

    func testMenuBarKeepsBlockedChatGPTAndNamesEachStatus() {
        let blocked = UsageSnapshot(
            planName: "ChatGPT Plus",
            limits: [
                UsageLimit(
                    id: "five-hour",
                    name: "5-hour limit",
                    remainingPercent: 70,
                    resetDate: nil,
                    blockedReason: "Workspace credits depleted"
                )
            ],
            lastUpdated: Date(timeIntervalSince1970: 1_800_000_000),
            isSignedIn: true,
            note: "",
            source: .codexAppServer,
            sourceDetail: "Test"
        )
        let signedOut = UsageSnapshot(
            planName: "Not connected",
            limits: [],
            lastUpdated: Date(timeIntervalSince1970: 1_800_000_000),
            isSignedIn: false,
            note: "",
            source: .codexAppServer,
            sourceDetail: "Test"
        )
        XCTAssertEqual(
            GaugeletMenuBarStatus.title(
                chatgpt: .live(blocked),
                cursor: .loading,
                cursorEnabled: false,
                showPercentage: true
            ),
            "blocked"
        )
        XCTAssertEqual(
            GaugeletMenuBarStatus.toolTip(chatgpt: .live(blocked), cursor: .loading, cursorEnabled: false),
            "Gaugelet — ChatGPT blocked"
        )
        XCTAssertEqual(
            GaugeletMenuBarStatus.toolTip(chatgpt: .loading, cursor: .loading, cursorEnabled: true),
            "Gaugelet — ChatGPT connecting. Grok connecting"
        )
        XCTAssertEqual(
            GaugeletMenuBarStatus.toolTip(
                chatgpt: .unavailable(errorMessage: "offline"),
                cursor: .loading,
                cursorEnabled: false
            ),
            "Gaugelet — ChatGPT unavailable"
        )
        XCTAssertEqual(
            GaugeletMenuBarStatus.toolTip(chatgpt: .live(signedOut), cursor: .live(signedOut), cursorEnabled: true),
            "Gaugelet — ChatGPT signed out. Grok signed out"
        )
    }

    func testCursorSignInWithoutGrokIsSignedOutRatherThanUnavailable() {
        var cursor = UsageSnapshot(
            planName: "X Subscription",
            limits: [
                UsageLimit(
                    id: "cursor:included",
                    name: "Included usage",
                    remainingPercent: 72,
                    resetDate: nil
                )
            ],
            lastUpdated: Date(timeIntervalSince1970: 1_800_000_000),
            isSignedIn: true,
            note: "",
            source: .cursorPlan,
            sourceDetail: "Test"
        )
        cursor.plan = .cursor
        cursor.grokPanel = .missingLogin(
            reason: "No Grok sign-in was found in ~/.grok/auth.json.",
            pathLabel: "~/.grok/auth.json"
        )
        let chatgpt = UsageSnapshot(
            planName: "ChatGPT Plus",
            limits: [UsageLimit(id: "five-hour", name: "5-hour limit", remainingPercent: 90, resetDate: nil)],
            lastUpdated: Date(timeIntervalSince1970: 1_800_000_000),
            isSignedIn: true,
            note: "",
            source: .codexAppServer,
            sourceDetail: "Test"
        )
        XCTAssertEqual(
            GaugeletMenuBarStatus.toolTip(chatgpt: .live(chatgpt), cursor: .live(cursor), cursorEnabled: true),
            "Gaugelet — ChatGPT 90% left. Grok signed out"
        )
        cursor.grokPanel = .status("Grok usage request failed (HTTP 500).")
        XCTAssertEqual(
            GaugeletMenuBarStatus.toolTip(chatgpt: .live(chatgpt), cursor: .live(cursor), cursorEnabled: true),
            "Gaugelet — ChatGPT 90% left. Grok unavailable"
        )
    }

    func testDemoMenuBarShowsTheSharedWeeklyPool() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let title = GaugeletMenuBarStatus.title(
            chatgpt: .demo(DemoUsageProvider.snapshot(for: .comfortable, now: now)),
            cursor: .demo(DemoUsageProvider.cursorSnapshot(for: .comfortable, now: now)),
            cursorEnabled: true,
            showPercentage: true
        )
        XCTAssertTrue(title.contains("G 72%"))
        XCTAssertFalse(title.contains("G —"))
    }

    func testGrokMonthlyCentsAndAZeroUsagePeriodStayExplicit() throws {
        let monthly = Data(#"""
        {"config":{"monthlyLimit":{"val":15000},"used":{"val":2931},"billingPeriodStart":"2026-07-01T00:00:00Z","billingPeriodEnd":"2026-08-01T00:00:00Z"}}
        """#.utf8)
        let monthlySnapshot = try CursorPlanParser.parseGrokCredits(monthly)
        XCTAssertEqual(monthlySnapshot.billingShape, .legacyCycle)
        XCTAssertEqual(monthlySnapshot.limits.map(\.id), ["cursor:grok-included"])
        XCTAssertEqual(monthlySnapshot.limits.first?.remainingPercent, 80)

        let emptyPeriod = Data(#"""
        {"config":{"currentPeriod":{"type":"USAGE_PERIOD_TYPE_WEEKLY","start":"2026-07-07T00:00:00Z","end":"2026-07-14T00:00:00Z"}}}
        """#.utf8)
        let emptySnapshot = try CursorPlanParser.parseGrokCredits(emptyPeriod)
        XCTAssertEqual(emptySnapshot.limits.first?.remainingPercent, 100)
        XCTAssertEqual(emptySnapshot.billingShape, .weeklyPool)

        let unknown = Data(#"{"unexpected":true,"secretValue":"do-not-show"}"#.utf8)
        XCTAssertThrowsError(try CursorPlanParser.parseGrokCredits(unknown)) { error in
            let message = (error as? CursorPlanError)?.errorDescription ?? ""
            XCTAssertTrue(message.contains("creditUsagePercent"))
            XCTAssertTrue(message.contains("unexpected"))
            XCTAssertFalse(message.contains("do-not-show"))
        }
    }

    func testGrokAuthFileUsesTheNestedKeyAndReportsNamesWithoutValues() throws {
        let secret = "grok-session-token"
        let refresh = "refresh-secret-value"
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let auth = directory.appendingPathComponent("auth.json")
        let nested = """
        {"https://auth.x.ai::b1a00492-073a-47ea-816f-4c329264a828":{"key":"\(secret)","refresh_token":"\(refresh)","expires_at":"2030-01-01T00:00:00Z","auth_mode":"oidc","user_id":"user-42","email":"hidden@example.com"}}
        """
        try Data(nested.utf8).write(to: auth)
        let locator = CursorCredentialLocator(
            cursorDatabaseURL: directory.appendingPathComponent("missing.vscdb"),
            grokAuthURL: auth
        )
        let credential = try locator.grokCredential(now: Date(timeIntervalSince1970: 1_800_000_000))
        guard case .token(let token, let userID, _) = credential else {
            return XCTFail("Expected the nested Grok key")
        }
        XCTAssertEqual(token, secret)
        XCTAssertEqual(userID, "user-42")
        XCTAssertNotEqual(token, refresh)

        let expired = """
        {"https://auth.x.ai::b1a00492-073a-47ea-816f-4c329264a828":{"key":"\(secret)","refresh_token":"\(refresh)","expires_at":"2020-01-02T00:00:00Z","auth_mode":"oidc"}}
        """
        let expiredCredential = CursorPlanParser.grokCredential(
            from: Data(expired.utf8),
            now: Date(timeIntervalSince1970: 1_800_000_000),
            pathLabel: "~/.grok/auth.json"
        )
        guard case .refreshable(let material) = expiredCredential else {
            return XCTFail("Expected an expired but refreshable Grok sign-in, got \(expiredCredential)")
        }
        XCTAssertEqual(material.refreshToken, refresh)
        XCTAssertEqual(material.clientID, "b1a00492-073a-47ea-816f-4c329264a828")
        XCTAssertTrue(material.canRefresh)
        XCTAssertNil(try CursorCredentialLocator(cursorDatabaseURL: directory.appendingPathComponent("missing.vscdb"), grokAuthURL: authFile(directory, body: expired)).grokAccessToken(now: Date(timeIntervalSince1970: 1_800_000_000)))

        let expiredNoRefresh = """
        {"https://auth.x.ai::b1a00492-073a-47ea-816f-4c329264a828":{"key":"\(secret)","expires_at":"2020-01-02T00:00:00Z","auth_mode":"oidc"}}
        """
        let expiredDead = CursorPlanParser.grokCredential(
            from: Data(expiredNoRefresh.utf8),
            now: Date(timeIntervalSince1970: 1_800_000_000),
            pathLabel: "~/.grok/auth.json"
        )
        guard case .unusable(let expiredMessage) = expiredDead else {
            return XCTFail("Expected an expired Grok sign-in without refresh_token")
        }
        XCTAssertTrue(expiredMessage.contains("~/.grok/auth.json"))
        XCTAssertTrue(expiredMessage.contains("expires_at"))
        XCTAssertTrue(expiredMessage.contains("https://auth.x.ai::"))
        XCTAssertTrue(expiredMessage.contains("Keys present:"))
        XCTAssertTrue(expiredMessage.contains("key"))
        XCTAssertFalse(expiredMessage.contains(secret))
        XCTAssertFalse(expiredMessage.contains(refresh))

        let apiKey = #"{"xai::api_key":{"key":"xai-secret-key","auth_mode":"api_key"}}"#
        let apiCredential = CursorPlanParser.grokCredential(
            from: Data(apiKey.utf8),
            now: Date(timeIntervalSince1970: 1_800_000_000),
            pathLabel: "~/.grok/auth.json"
        )
        guard case .unusable(let apiMessage) = apiCredential else {
            return XCTFail("Expected an API key to be refused")
        }
        XCTAssertTrue(apiMessage.contains("xai::api_key"))
        XCTAssertFalse(apiMessage.contains("xai-secret-key"))

        let flat = #"{"access_token":"flat-session-token","refresh_token":"do-not-use"}"#
        let flatCredential = CursorPlanParser.grokCredential(
            from: Data(flat.utf8),
            now: Date(timeIntervalSince1970: 1_800_000_000),
            pathLabel: "~/.grok/auth.json"
        )
        guard case .token(let flatToken, _, _) = flatCredential else {
            return XCTFail("Expected a legacy flat token")
        }
        XCTAssertEqual(flatToken, "flat-session-token")
    }

    func testSpendCapUsesReturnedRemainingAndSkipsAMissingCap() throws {
        var object = try JSONSerialization.jsonObject(with: periodJSON(
            start: weeklyStart,
            end: weeklyEnd,
            total: 10,
            auto: nil,
            api: nil,
            prepaidCents: nil
        )) as! [String: Any]
        object["spendLimitUsage"] = [
            "individualLimit": 10000,
            "individualRemaining": 2500
        ]
        let data = try JSONSerialization.data(withJSONObject: object)
        let snapshot = try CursorPlanParser.parseCurrentPeriod(data)
        XCTAssertEqual(snapshot.limits.first { $0.id == "cursor:spend-cap" }?.remainingPercent, 25)

        let withoutCap = try CursorPlanParser.parseCurrentPeriod(periodJSON(
            start: weeklyStart,
            end: weeklyEnd,
            total: 10,
            auto: nil,
            api: nil,
            prepaidCents: nil
        ))
        XCTAssertNil(withoutCap.limits.first { $0.id == "cursor:spend-cap" })
        XCTAssertTrue(withoutCap.credits.isEmpty)
    }

    func testIncludedSpendIsUsedOnlyWhenThePercentIsMissing() throws {
        let body = Data(#"""
        {"billingCycleStart":"2026-10-01T00:00:00.000Z","billingCycleEnd":"2026-11-01T00:00:00.000Z","planUsage":{"includedSpend":2500,"limit":10000}}
        """#.utf8)
        let snapshot = try CursorPlanParser.parseCurrentPeriod(body)
        XCTAssertEqual(snapshot.limits.map(\.id), ["cursor:included"])
        XCTAssertEqual(snapshot.limits.first?.remainingPercent, 75)
    }

    func testProviderShowsCursorAndGrokAsSeparateRows() async throws {
        let transport = SequenceTransport(responses: [
            CursorPlanHTTPResponse(statusCode: 200, body: try periodJSON(
                start: weeklyStart,
                end: weeklyEnd,
                total: 28,
                auto: 28,
                api: 0,
                prepaidCents: nil
            )),
            CursorPlanHTTPResponse(statusCode: 200, body: Data(#"""
            {"subscriptionTier":"SuperGrok","config":{"creditUsagePercent":40,"currentPeriod":{"type":"USAGE_PERIOD_TYPE_WEEKLY","end":"2026-10-25T06:32:13.504Z"}}}
            """#.utf8))
        ])
        let provider = CursorPlanProvider(
            locator: CursorCredentialLocator(
                cursorDatabaseURL: try makeCursorDatabase(token: "cursor-session-token"),
                grokAuthURL: try makeGrokAuth(token: "grok-session-token")
            ),
            transport: transport,
            now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )

        let snapshot = try await provider.fetchSnapshot()
        let requested = await transport.requested
        let headers = await transport.getHeaders

        XCTAssertEqual(snapshot.limits.first { $0.id == "cursor:included" }?.remainingPercent, 72)
        XCTAssertEqual(snapshot.limits.first { $0.id == "cursor:grok-included" }?.remainingPercent, 60)
        XCTAssertEqual(snapshot.planName, "X Subscription")
        XCTAssertTrue(snapshot.note.contains("not added"))
        XCTAssertEqual(snapshot.accountID, CursorPlanParser.sessionIdentity(for: "cursor-session-token"))
        XCTAssertNotEqual(snapshot.accountID, "cursor-session-token")
        XCTAssertFalse(snapshot.accountID?.contains("cursor-session-token") == true)
        XCTAssertFalse(snapshot.accountID?.contains("grok-session-token") == true)
        XCTAssertEqual(requested, [CursorPlanParser.currentPeriodURL, CursorPlanParser.grokBillingURL])
        XCTAssertEqual(headers.first?["x-userid"], "user-42")
        XCTAssertEqual(headers.first?["X-XAI-Token-Auth"], "xai-grok-cli")
        XCTAssertFalse(headers.contains { $0.values.contains("grok-session-token") })
    }

    func testGrokFailureKeepsTheCursorSessionIdentity() async throws {
        let transport = SequenceTransport(responses: [
            CursorPlanHTTPResponse(statusCode: 200, body: try periodJSON(
                start: weeklyStart,
                end: weeklyEnd,
                total: 28,
                auto: 28,
                api: nil,
                prepaidCents: nil
            )),
            CursorPlanHTTPResponse(statusCode: 500, body: Data())
        ])
        let provider = CursorPlanProvider(
            locator: CursorCredentialLocator(
                cursorDatabaseURL: try makeCursorDatabase(token: "cursor-session-token"),
                grokAuthURL: try makeGrokAuth(token: "grok-session-token")
            ),
            transport: transport,
            now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )

        let snapshot = try await provider.fetchSnapshot()

        XCTAssertEqual(snapshot.source, .cursorPlan)
        XCTAssertEqual(snapshot.accountID, CursorPlanParser.sessionIdentity(for: "cursor-session-token"))
        XCTAssertEqual(snapshot.limits.map(\.id), ["cursor:included", "cursor:models"])
        XCTAssertTrue(snapshot.sourceDetail.contains("HTTP 500"))
        XCTAssertFalse(snapshot.accountID?.contains("grok-session-token") == true)
    }

    func testCursorTransportFailureDoesNotBecomeAGrokSignIn() async throws {
        let transport = SequenceTransport(responses: [
            CursorPlanHTTPResponse(statusCode: 503, body: Data()),
            CursorPlanHTTPResponse(statusCode: 503, body: Data()),
            CursorPlanHTTPResponse(statusCode: 200, body: Data(#"""
            {"config":{"creditUsagePercent":10,"currentPeriod":{"type":"USAGE_PERIOD_TYPE_WEEKLY","end":"2026-10-25T06:32:13.504Z"}}}
            """#.utf8))
        ])
        let provider = CursorPlanProvider(
            locator: CursorCredentialLocator(
                cursorDatabaseURL: try makeCursorDatabase(token: "cursor-session-token"),
                grokAuthURL: try makeGrokAuth(token: "grok-session-token")
            ),
            transport: transport,
            now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )

        let snapshot = try await provider.fetchSnapshot()
        let requested = await transport.requested

        XCTAssertTrue(snapshot.isSignedIn)
        XCTAssertEqual(snapshot.limits.first?.blockedReason, "Request failed")
        XCTAssertTrue(snapshot.limits.first?.contextNote?.contains("HTTP 503") == true)
        XCTAssertTrue(snapshot.limits.first?.contextNote?.contains("Cursor desktop") == true)
        XCTAssertFalse(snapshot.limits.first?.contextNote?.contains("cursor-session-token") == true)
        XCTAssertEqual(snapshot.limits.first { $0.id == "cursor:grok-included" }?.remainingPercent, 90)
        XCTAssertEqual(requested, [
            CursorPlanParser.currentPeriodURL,
            CursorPlanParser.fallbackPeriodURL,
            CursorPlanParser.grokBillingURL
        ])
    }

    func testPrimaryBrowserOriginBlockFallsBackToApi2() async throws {
        let csrf = Data(#"{"error":"Invalid origin for state-changing request"}"#.utf8)
        XCTAssertTrue(CursorPlanParser.isBrowserOriginBlock(csrf))
        let blocked = CursorPlanParser.interpret(
            statusCode: 403,
            body: csrf,
            now: Date(timeIntervalSince1970: 1_800_000_000),
            source: .cursorPlan
        )
        guard case .retryFallback = blocked else {
            return XCTFail("Expected a CSRF 403 to retry the api2 fallback, got \(blocked)")
        }

        let transport = SequenceTransport(responses: [
            CursorPlanHTTPResponse(statusCode: 403, body: csrf),
            CursorPlanHTTPResponse(statusCode: 200, body: try periodJSON(
                start: weeklyStart,
                end: weeklyEnd,
                total: 12,
                auto: nil,
                api: nil,
                prepaidCents: nil
            ))
        ])
        let provider = CursorPlanProvider(
            locator: CursorCredentialLocator(
                cursorDatabaseURL: try makeCursorDatabase(token: "cursor-session-token"),
                grokAuthURL: URL(fileURLWithPath: "/tmp/gaugelet-missing-grok-auth.json")
            ),
            transport: transport,
            now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )

        let snapshot = try await provider.fetchSnapshot()
        let requested = await transport.requested

        XCTAssertTrue(snapshot.isSignedIn)
        XCTAssertEqual(snapshot.source, .cursorPlan)
        XCTAssertEqual(snapshot.limits.first?.remainingPercent, 88)
        XCTAssertNil(snapshot.limits.first { $0.id == "cursor:session" })
        XCTAssertNil(snapshot.cursorStatusTitle)
        XCTAssertEqual(requested, [
            CursorPlanParser.currentPeriodURL,
            CursorPlanParser.fallbackPeriodURL
        ])
    }

    func testPrimaryForbiddenWithoutOriginMessageStillFallsBack() async throws {
        let transport = SequenceTransport(responses: [
            CursorPlanHTTPResponse(statusCode: 403, body: Data(#"{"error":"forbidden"}"#.utf8)),
            CursorPlanHTTPResponse(statusCode: 200, body: try periodJSON(
                start: weeklyStart,
                end: weeklyEnd,
                total: 20,
                auto: nil,
                api: nil,
                prepaidCents: nil
            ))
        ])
        let provider = CursorPlanProvider(
            locator: CursorCredentialLocator(
                cursorDatabaseURL: try makeCursorDatabase(token: "cursor-session-token"),
                grokAuthURL: URL(fileURLWithPath: "/tmp/gaugelet-missing-grok-auth.json")
            ),
            transport: transport,
            now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )

        let snapshot = try await provider.fetchSnapshot()
        let requested = await transport.requested

        XCTAssertEqual(snapshot.limits.first?.remainingPercent, 80)
        XCTAssertEqual(requested, [
            CursorPlanParser.currentPeriodURL,
            CursorPlanParser.fallbackPeriodURL
        ])
    }

    func testRejectedCursorSessionShowsGrokWhenThatSignInWorks() async throws {
        let transport = SequenceTransport(responses: [
            CursorPlanHTTPResponse(statusCode: 401, body: Data()),
            CursorPlanHTTPResponse(statusCode: 200, body: Data(#"""
            {"config":{"creditUsagePercent":40,"currentPeriod":{"type":"USAGE_PERIOD_TYPE_WEEKLY","end":"2026-10-25T06:32:13.504Z"}}}
            """#.utf8))
        ])
        let provider = CursorPlanProvider(
            locator: CursorCredentialLocator(
                cursorDatabaseURL: try makeCursorDatabase(token: "expired-token"),
                grokAuthURL: try makeGrokAuth(token: "grok-session-token")
            ),
            transport: transport,
            now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )

        let snapshot = try await provider.fetchSnapshot()
        let requested = await transport.requested

        XCTAssertTrue(snapshot.isSignedIn)
        XCTAssertEqual(snapshot.source, .grokPlan)
        XCTAssertEqual(snapshot.limits.first?.id, "cursor:session")
        XCTAssertEqual(snapshot.limits.first?.blockedReason, "Request failed")
        XCTAssertTrue(snapshot.limits.first?.contextNote?.contains("HTTP 401") == true)
        XCTAssertTrue(snapshot.limits.first?.contextNote?.contains("state.vscdb") == true)
        XCTAssertTrue(snapshot.limits.first?.contextNote?.contains("Cursor desktop") == true)
        XCTAssertFalse(snapshot.limits.first?.contextNote?.contains("expired-token") == true)
        XCTAssertFalse(snapshot.note.contains("Cursor rejected"))
        XCTAssertEqual(snapshot.limits.first { $0.id == "cursor:grok-included" }?.remainingPercent, 60)
        XCTAssertEqual(requested, [CursorPlanParser.currentPeriodURL, CursorPlanParser.grokBillingURL])
    }

    func testRejectedCursorSessionStaysSignedOutWithoutAGrokSignIn() async throws {
        let transport = SequenceTransport(responses: [
            CursorPlanHTTPResponse(statusCode: 401, body: Data())
        ])
        let provider = CursorPlanProvider(
            locator: CursorCredentialLocator(
                cursorDatabaseURL: try makeCursorDatabase(token: "expired-token"),
                grokAuthURL: URL(fileURLWithPath: "/tmp/gaugelet-missing-grok-auth.json")
            ),
            transport: transport
        )

        let snapshot = try await provider.fetchSnapshot()
        let requested = await transport.requested

        XCTAssertFalse(snapshot.isSignedIn)
        XCTAssertNil(snapshot.accountID)
        XCTAssertEqual(snapshot.source, .cursorPlan)
        XCTAssertEqual(snapshot.signedOutHeading, "Cursor request failed")
        XCTAssertTrue(snapshot.signedOutGuidance.contains("HTTP 401"))
        XCTAssertTrue(snapshot.signedOutGuidance.contains("Cursor desktop"))
        XCTAssertFalse(snapshot.signedOutGuidance.contains("expired-token"))
        guard case .missingLogin(let reason, let path) = snapshot.grokPanel else {
            XCTFail("Expected the missing Grok file to stay on its own card")
            return
        }
        XCTAssertEqual(path, "$GROK_HOME/auth.json")
        XCTAssertTrue(reason.contains(path))
        XCTAssertFalse(snapshot.signedOutGuidance.localizedCaseInsensitiveContains("grok login"))
        XCTAssertEqual(requested, [CursorPlanParser.currentPeriodURL])
    }

    func testUnusableGrokFileKeepsItsPathAndKeyNames() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString, isDirectory: true)
        let customAuth = try authFile(root.appendingPathComponent("grok-home", isDirectory: true), body: #"{"note":"shape"}"#)
        let custom = try await providerReading(auth: customAuth)
        guard case .missingLogin(let customReason, let customPath) = custom.grokPanel else {
            XCTFail("Expected a Grok login card")
            return
        }
        XCTAssertEqual(customPath, "$GROK_HOME/auth.json")
        XCTAssertTrue(customReason.contains("$GROK_HOME/auth.json"))
        XCTAssertTrue(customReason.contains("Keys present"))
        XCTAssertEqual(custom.signedOutHeading, "Grok is not signed in")

        let homeAuth = try authFile(root.appendingPathComponent(".grok", isDirectory: true), body: #"{"note":"shape"}"#)
        let home = try await providerReading(auth: homeAuth)
        guard case .missingLogin(let homeReason, let homePath) = home.grokPanel else {
            XCTFail("Expected a Grok login card")
            return
        }
        XCTAssertEqual(homePath, "~/.grok/auth.json")
        XCTAssertTrue(homeReason.contains("~/.grok/auth.json"))
        XCTAssertTrue(homeReason.contains("Keys present"))
    }

    func testExpiredGrokTokenRefreshesPersistsAndRetriesBilling() async throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let auth = directory.appendingPathComponent("auth.json")
        let scope = "https://auth.x.ai::b1a00492-073a-47ea-816f-4c329264a828"
        let body = """
        {"\(scope)":{"key":"expired-access","refresh_token":"refresh-secret","expires_at":"2020-01-02T00:00:00Z","auth_mode":"oidc","user_id":"user-42","oidc_client_id":"b1a00492-073a-47ea-816f-4c329264a828","email":"hidden@example.com"}}
        """
        try Data(body.utf8).write(to: auth)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o600)], ofItemAtPath: auth.path)

        let transport = SequenceTransport(responses: [
            CursorPlanHTTPResponse(
                statusCode: 200,
                body: Data(#"""
                {"access_token":"fresh-access","refresh_token":"rotated-refresh","expires_in":3600}
                """#.utf8)
            ),
            CursorPlanHTTPResponse(statusCode: 200, body: Data(#"""
            {"config":{"creditUsagePercent":25,"currentPeriod":{"type":"USAGE_PERIOD_TYPE_WEEKLY","end":"2026-10-25T06:32:13.504Z"}}}
            """#.utf8))
        ])
        let provider = CursorPlanProvider(
            locator: CursorCredentialLocator(
                cursorDatabaseURL: directory.appendingPathComponent("missing.vscdb"),
                grokAuthURL: auth
            ),
            transport: transport,
            now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )

        let snapshot = try await provider.fetchSnapshot()
        let requested = await transport.requested
        let formBodies = await transport.formBodies

        XCTAssertTrue(snapshot.isSignedIn)
        XCTAssertEqual(snapshot.source, .grokPlan)
        XCTAssertEqual(snapshot.limits.first { $0.id == "cursor:grok-included" }?.remainingPercent, 75)
        XCTAssertNil(snapshot.grokPanel)
        XCTAssertEqual(requested, [GrokOIDCRefresh.defaultTokenEndpoint, CursorPlanParser.grokBillingURL])
        XCTAssertEqual(formBodies.count, 1)
        XCTAssertTrue(formBodies[0].contains("grant_type=refresh_token"))
        XCTAssertTrue(formBodies[0].contains("refresh_token=refresh-secret"))
        XCTAssertFalse(formBodies[0].contains("fresh-access"))

        let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: auth)) as! [String: Any]
        let entry = saved[scope] as! [String: Any]
        XCTAssertEqual(entry["key"] as? String, "fresh-access")
        XCTAssertEqual(entry["refresh_token"] as? String, "rotated-refresh")
        XCTAssertNotNil(entry["expires_at"] as? String)
        XCTAssertEqual(entry["email"] as? String, "hidden@example.com")
        XCTAssertEqual(entry["user_id"] as? String, "user-42")
        let mode = try FileManager.default.attributesOfItem(atPath: auth.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o600)
    }

    func testGrokRefreshRejectionShowsReauthPanel() async throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString, isDirectory: true)
        let auth = try makeExpiredGrokAuth(directory: directory)
        let transport = SequenceTransport(responses: [
            CursorPlanHTTPResponse(statusCode: 400, body: Data(#"""
            {"error":"invalid_grant"}
            """#.utf8))
        ])
        let provider = CursorPlanProvider(
            locator: CursorCredentialLocator(
                cursorDatabaseURL: directory.appendingPathComponent("missing.vscdb"),
                grokAuthURL: auth
            ),
            transport: transport,
            now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )

        let snapshot = try await provider.fetchSnapshot()
        let requested = await transport.requested

        XCTAssertFalse(snapshot.isSignedIn)
        guard case .reauthRequired(let reason, let path) = snapshot.grokPanel else {
            return XCTFail("Expected reauth panel, got \(String(describing: snapshot.grokPanel))")
        }
        XCTAssertEqual(path, "$GROK_HOME/auth.json")
        XCTAssertTrue(reason.localizedCaseInsensitiveContains("expired") || reason.localizedCaseInsensitiveContains("re-authenticate"))
        XCTAssertEqual(requested, [GrokOIDCRefresh.defaultTokenEndpoint])
        XCTAssertEqual(snapshot.grokPanel?.command, GrokPanel.loginCommand)
    }

    func testBillingUnauthorizedForcesOneRefreshThenSucceeds() async throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString, isDirectory: true)
        let auth = try makeGrokAuth(token: "stale-but-unexpired", directory: directory)
        let transport = SequenceTransport(responses: [
            CursorPlanHTTPResponse(statusCode: 401, body: Data()),
            CursorPlanHTTPResponse(
                statusCode: 200,
                body: Data(#"""
                {"access_token":"after-force-refresh","expires_in":7200}
                """#.utf8)
            ),
            CursorPlanHTTPResponse(statusCode: 200, body: Data(#"""
            {"config":{"creditUsagePercent":10,"currentPeriod":{"type":"USAGE_PERIOD_TYPE_WEEKLY","end":"2026-10-25T06:32:13.504Z"}}}
            """#.utf8))
        ])
        let provider = CursorPlanProvider(
            locator: CursorCredentialLocator(
                cursorDatabaseURL: directory.appendingPathComponent("missing.vscdb"),
                grokAuthURL: auth
            ),
            transport: transport,
            now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )

        let snapshot = try await provider.fetchSnapshot()
        let requested = await transport.requested
        let bearers = await transport.bearers

        XCTAssertTrue(snapshot.isSignedIn)
        XCTAssertEqual(snapshot.limits.first { $0.id == "cursor:grok-included" }?.remainingPercent, 90)
        XCTAssertEqual(requested, [
            CursorPlanParser.grokBillingURL,
            GrokOIDCRefresh.defaultTokenEndpoint,
            CursorPlanParser.grokBillingURL
        ])
        XCTAssertEqual(bearers, ["stale-but-unexpired", "after-force-refresh"])

        let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: auth)) as! [String: Any]
        let entry = saved.values.compactMap { $0 as? [String: Any] }.first
        XCTAssertEqual(entry?["key"] as? String, "after-force-refresh")
    }

    func testPersistRefreshedAuthUpdatesOnlyTokenFields() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let auth = directory.appendingPathComponent("auth.json")
        let scope = "https://auth.x.ai::client-1"
        let original = """
        {"\(scope)":{"key":"old","refresh_token":"rt-old","expires_at":"2020-01-01T00:00:00Z","auth_mode":"oidc","user_id":"u1","email":"a@b.c"},"xai::api_key":{"key":"xai-keep"}}
        """
        try Data(original.utf8).write(to: auth)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o640)], ofItemAtPath: auth.path)

        let expected = GrokOIDCMaterial(
            accessToken: "old",
            userID: "u1",
            refreshToken: "rt-old",
            clientID: "client-1",
            tokenEndpoint: GrokOIDCRefresh.defaultTokenEndpoint,
            scopeKey: scope,
            expiresAt: Date(timeIntervalSince1970: 1_577_836_800)
        )
        let result = try GrokOIDCRefresh.persist(
            at: auth,
            expected: expected,
            tokens: GrokRefreshedTokens(
                accessToken: "new-access",
                refreshToken: "rt-new",
                expiresAt: Date(timeIntervalSince1970: 2_000_000_000)
            )
        )
        guard case .updated = result else {
            return XCTFail("Expected an updated persist result")
        }

        let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: auth)) as! [String: Any]
        XCTAssertEqual((saved["xai::api_key"] as? [String: Any])?["key"] as? String, "xai-keep")
        let entry = saved[scope] as! [String: Any]
        XCTAssertEqual(entry["key"] as? String, "new-access")
        XCTAssertEqual(entry["refresh_token"] as? String, "rt-new")
        XCTAssertEqual(entry["auth_mode"] as? String, "oidc")
        XCTAssertEqual(entry["email"] as? String, "a@b.c")
        XCTAssertEqual(entry["user_id"] as? String, "u1")
        let mode = try FileManager.default.attributesOfItem(atPath: auth.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o640)
    }

    func testPersistSkipsWhenAuthFileChangedConcurrently() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let auth = directory.appendingPathComponent("auth.json")
        let scope = "https://auth.x.ai::client-1"
        let concurrent = """
        {"\(scope)":{"key":"cli-fresh","refresh_token":"rt-cli","expires_at":"2030-01-01T00:00:00Z","auth_mode":"oidc","user_id":"other","email":"new@example.com"}}
        """
        try Data(concurrent.utf8).write(to: auth)

        let expected = GrokOIDCMaterial(
            accessToken: "old",
            userID: "u1",
            refreshToken: "rt-old",
            clientID: "client-1",
            tokenEndpoint: GrokOIDCRefresh.defaultTokenEndpoint,
            scopeKey: scope,
            expiresAt: Date(timeIntervalSince1970: 1_577_836_800)
        )
        let result = try GrokOIDCRefresh.persist(
            at: auth,
            expected: expected,
            tokens: GrokRefreshedTokens(
                accessToken: "stale-refresh-result",
                refreshToken: "stale-rt",
                expiresAt: Date(timeIntervalSince1970: 2_000_000_000)
            )
        )
        guard case .preservedConcurrent(let material) = result else {
            return XCTFail("Expected concurrent session to be preserved")
        }
        XCTAssertEqual(material.accessToken, "cli-fresh")
        XCTAssertEqual(material.refreshToken, "rt-cli")
        XCTAssertEqual(material.userID, "other")

        let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: auth)) as! [String: Any]
        let entry = saved[scope] as! [String: Any]
        XCTAssertEqual(entry["key"] as? String, "cli-fresh")
        XCTAssertEqual(entry["refresh_token"] as? String, "rt-cli")
        XCTAssertEqual(entry["email"] as? String, "new@example.com")
        XCTAssertFalse((entry["key"] as? String) == "stale-refresh-result")
    }

    func testBillingUnauthorizedSoftRefreshFailureKeepsExpiredPanel() async throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString, isDirectory: true)
        let auth = try makeGrokAuth(token: "stale-but-unexpired", directory: directory)
        let transport = SequenceTransport(responses: [
            CursorPlanHTTPResponse(statusCode: 401, body: Data()),
            CursorPlanHTTPResponse(statusCode: 503, body: Data(#"{"error":"unavailable"}"#.utf8))
        ])
        let provider = CursorPlanProvider(
            locator: CursorCredentialLocator(
                cursorDatabaseURL: directory.appendingPathComponent("missing.vscdb"),
                grokAuthURL: auth
            ),
            transport: transport,
            now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )

        let snapshot = try await provider.fetchSnapshot()
        guard case .expiredRefreshable(let reason, _) = snapshot.grokPanel else {
            return XCTFail("Expected soft-refresh panel after transient refresh failure, got \(String(describing: snapshot.grokPanel))")
        }
        XCTAssertTrue(reason.localizedCaseInsensitiveContains("HTTP 503") || reason.localizedCaseInsensitiveContains("refresh failed"))
        XCTAssertEqual(snapshot.grokPanel?.command, GrokPanel.softRefreshCommand)
        XCTAssertFalse(reason.localizedCaseInsensitiveContains("rejected after refresh"))
    }

    func testTokenEndpointAllowlistsOnlyTrustedXAIIssuer() {
        XCTAssertEqual(GrokOIDCRefresh.tokenEndpoint(issuer: nil), GrokOIDCRefresh.defaultTokenEndpoint)
        XCTAssertEqual(GrokOIDCRefresh.tokenEndpoint(issuer: "https://auth.x.ai"), GrokOIDCRefresh.defaultTokenEndpoint)
        XCTAssertEqual(GrokOIDCRefresh.tokenEndpoint(issuer: "https://auth.x.ai/"), GrokOIDCRefresh.defaultTokenEndpoint)
        XCTAssertEqual(
            GrokOIDCRefresh.tokenEndpoint(issuer: "https://AUTH.X.AI"),
            GrokOIDCRefresh.defaultTokenEndpoint
        )
        XCTAssertEqual(
            GrokOIDCRefresh.tokenEndpoint(issuer: "https://evil.example/oauth"),
            GrokOIDCRefresh.defaultTokenEndpoint
        )
        XCTAssertEqual(
            GrokOIDCRefresh.tokenEndpoint(issuer: "http://auth.x.ai"),
            GrokOIDCRefresh.defaultTokenEndpoint
        )
        XCTAssertEqual(
            GrokOIDCRefresh.tokenEndpoint(issuer: "https://auth.x.ai.evil.example"),
            GrokOIDCRefresh.defaultTokenEndpoint
        )
        XCTAssertEqual(
            GrokOIDCRefresh.tokenEndpoint(issuer: "https://user:pass@auth.x.ai"),
            GrokOIDCRefresh.defaultTokenEndpoint
        )
        XCTAssertTrue(GrokOIDCRefresh.isTrustedTokenEndpoint(GrokOIDCRefresh.defaultTokenEndpoint))
        XCTAssertFalse(GrokOIDCRefresh.isTrustedTokenEndpoint(URL(string: "https://evil.example/oauth2/token")!))
        XCTAssertFalse(GrokOIDCRefresh.isTrustedTokenEndpoint(URL(string: "http://auth.x.ai/oauth2/token")!))
    }

    func testTamperedOIDCIssuerDoesNotRedirectRefresh() async throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let auth = directory.appendingPathComponent("auth.json")
        let scope = "https://auth.x.ai::b1a00492-073a-47ea-816f-4c329264a828"
        let body = """
        {"\(scope)":{"key":"expired-access","refresh_token":"refresh-secret","expires_at":"2020-01-02T00:00:00Z","auth_mode":"oidc","user_id":"user-42","oidc_client_id":"b1a00492-073a-47ea-816f-4c329264a828","oidc_issuer":"https://attacker.example"}}
        """
        try Data(body.utf8).write(to: auth)

        let transport = SequenceTransport(responses: [
            CursorPlanHTTPResponse(
                statusCode: 200,
                body: Data(#"""
                {"access_token":"fresh-after-pin","refresh_token":"rotated","expires_in":3600}
                """#.utf8)
            ),
            CursorPlanHTTPResponse(statusCode: 200, body: Data(#"""
            {"config":{"creditUsagePercent":15,"currentPeriod":{"type":"USAGE_PERIOD_TYPE_WEEKLY","end":"2026-10-25T06:32:13.504Z"}}}
            """#.utf8))
        ])
        let provider = CursorPlanProvider(
            locator: CursorCredentialLocator(
                cursorDatabaseURL: directory.appendingPathComponent("missing.vscdb"),
                grokAuthURL: auth
            ),
            transport: transport,
            now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )

        let snapshot = try await provider.fetchSnapshot()
        let requested = await transport.requested
        let formBodies = await transport.formBodies

        XCTAssertTrue(snapshot.isSignedIn)
        XCTAssertEqual(requested.first, GrokOIDCRefresh.defaultTokenEndpoint)
        XCTAssertFalse(requested.contains { $0.host?.contains("attacker") == true })
        XCTAssertEqual(formBodies.count, 1)
        XCTAssertTrue(formBodies[0].contains("refresh_token=refresh-secret"))
    }

    func testCursorFailureFallbackRefreshesGrokOnUnauthorized() async throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString, isDirectory: true)
        let auth = try makeGrokAuth(token: "stale-grok-access", directory: directory)
        let transport = SequenceTransport(responses: [
            CursorPlanHTTPResponse(statusCode: 503, body: Data()),
            CursorPlanHTTPResponse(statusCode: 503, body: Data()),
            CursorPlanHTTPResponse(statusCode: 401, body: Data()),
            CursorPlanHTTPResponse(
                statusCode: 200,
                body: Data(#"""
                {"access_token":"recovered-grok","expires_in":3600}
                """#.utf8)
            ),
            CursorPlanHTTPResponse(statusCode: 200, body: Data(#"""
            {"config":{"creditUsagePercent":22,"currentPeriod":{"type":"USAGE_PERIOD_TYPE_WEEKLY","end":"2026-10-25T06:32:13.504Z"}}}
            """#.utf8))
        ])
        let provider = CursorPlanProvider(
            locator: CursorCredentialLocator(
                cursorDatabaseURL: try makeCursorDatabase(token: "cursor-session-token", directory: directory),
                grokAuthURL: auth
            ),
            transport: transport,
            now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )

        let snapshot = try await provider.fetchSnapshot()
        let requested = await transport.requested
        let bearers = await transport.bearers
        let formBodies = await transport.formBodies

        XCTAssertTrue(snapshot.isSignedIn)
        XCTAssertEqual(snapshot.limits.first?.blockedReason, "Request failed")
        XCTAssertEqual(snapshot.limits.first { $0.id == "cursor:grok-included" }?.remainingPercent, 78)
        XCTAssertEqual(requested, [
            CursorPlanParser.currentPeriodURL,
            CursorPlanParser.fallbackPeriodURL,
            CursorPlanParser.grokBillingURL,
            GrokOIDCRefresh.defaultTokenEndpoint,
            CursorPlanParser.grokBillingURL
        ])
        XCTAssertEqual(formBodies.count, 1)
        XCTAssertTrue(formBodies[0].contains("grant_type=refresh_token"))
        XCTAssertEqual(bearers, [
            "cursor-session-token",
            "cursor-session-token",
            "stale-grok-access",
            "recovered-grok"
        ])

        let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: auth)) as! [String: Any]
        let entry = saved.values.compactMap { $0 as? [String: Any] }.first
        XCTAssertEqual(entry?["key"] as? String, "recovered-grok")
    }

    func testPersistCreatesReplacementUnderExclusiveLock() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let auth = directory.appendingPathComponent("auth.json")
        let scope = "https://auth.x.ai::client-lock"
        let original = """
        {"\(scope)":{"key":"old","refresh_token":"rt-old","expires_at":"2020-01-01T00:00:00Z","auth_mode":"oidc","user_id":"u1"}}
        """
        try Data(original.utf8).write(to: auth)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o600)], ofItemAtPath: auth.path)

        let expected = GrokOIDCMaterial(
            accessToken: "old",
            userID: "u1",
            refreshToken: "rt-old",
            clientID: "client-lock",
            tokenEndpoint: GrokOIDCRefresh.defaultTokenEndpoint,
            scopeKey: scope,
            expiresAt: Date(timeIntervalSince1970: 1_577_836_800)
        )
        let result = try GrokOIDCRefresh.persist(
            at: auth,
            expected: expected,
            tokens: GrokRefreshedTokens(
                accessToken: "locked-write",
                refreshToken: "rt-new",
                expiresAt: Date(timeIntervalSince1970: 2_000_000_000)
            )
        )
        guard case .updated = result else {
            return XCTFail("Expected locked persist to update")
        }

        let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: auth)) as! [String: Any]
        let entry = saved[scope] as! [String: Any]
        XCTAssertEqual(entry["key"] as? String, "locked-write")
        XCTAssertEqual(entry["refresh_token"] as? String, "rt-new")
        let mode = try FileManager.default.attributesOfItem(atPath: auth.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o600)
        let lock = directory.appendingPathComponent(".auth.json.gaugelet.lock")
        XCTAssertTrue(FileManager.default.fileExists(atPath: lock.path))
    }

    func testUnavailableCurrentPeriodFallsBackWithoutUsingTheMonthlySummary() async throws {
        let transport = SequenceTransport(responses: [
            CursorPlanHTTPResponse(statusCode: 503, body: Data()),
            CursorPlanHTTPResponse(statusCode: 200, body: try periodJSON(
                start: weeklyStart,
                end: weeklyEnd,
                total: 12,
                auto: nil,
                api: nil,
                prepaidCents: nil
            ))
        ])
        let provider = CursorPlanProvider(
            locator: CursorCredentialLocator(
                cursorDatabaseURL: try makeCursorDatabase(token: "cursor-session-token"),
                grokAuthURL: URL(fileURLWithPath: "/tmp/gaugelet-missing-grok-auth.json")
            ),
            transport: transport
        )

        let snapshot = try await provider.fetchSnapshot()
        let requested = await transport.requested

        XCTAssertEqual(snapshot.limits.first?.remainingPercent, 88)
        XCTAssertEqual(snapshot.billingShape, .weeklyPool)
        XCTAssertEqual(requested, [CursorPlanParser.currentPeriodURL, CursorPlanParser.fallbackPeriodURL])
    }

    func testOversizedResetTimestampStaysUnavailable() throws {
        let body = Data(#"""
        {"billingCycleStart":"2026-10-18T00:00:00Z","billingCycleEnd":"1e308","planUsage":{"totalPercentUsed":28}}
        """#.utf8)
        let snapshot = try CursorPlanParser.parseCurrentPeriod(body)
        XCTAssertEqual(snapshot.limits.first?.remainingPercent, 72)
        XCTAssertNil(snapshot.limits.first?.resetDate)
        XCTAssertEqual(snapshot.limits.first?.resetDescription(), "Reset time unavailable")
        XCTAssertNil(CursorPlanParser.parseDate("1e308"))
        XCTAssertNil(CursorPlanParser.parseDate(1e308))
        XCTAssertEqual(
            CursorPlanParser.parseDate(1_800_000_000),
            Date(timeIntervalSince1970: 1_800_000_000)
        )
        XCTAssertEqual(
            CursorPlanParser.parseDate(1_800_000_000_000),
            Date(timeIntervalSince1970: 1_800_000_000)
        )
    }

    func testSessionIdentityFollowsTheAccountAndNotTheRawToken() {
        let first = jwt(subject: "user-123")
        let refreshed = jwt(subject: "user-123", signature: "other-signature")
        let other = jwt(subject: "user-456")

        XCTAssertEqual(CursorPlanParser.sessionIdentity(for: first), "sub:user-123")
        XCTAssertEqual(CursorPlanParser.sessionIdentity(for: first), CursorPlanParser.sessionIdentity(for: refreshed))
        XCTAssertNotEqual(CursorPlanParser.sessionIdentity(for: first), CursorPlanParser.sessionIdentity(for: other))
        XCTAssertNotEqual(CursorPlanParser.sessionIdentity(for: first), first)

        let opaque = CursorPlanParser.sessionIdentity(for: "cursor-session-token")
        XCTAssertEqual(opaque?.hasPrefix("sha256:"), true)
        XCTAssertNotEqual(opaque, "cursor-session-token")
        XCTAssertFalse(opaque?.contains("cursor-session-token") == true)
        XCTAssertNotEqual(opaque, CursorPlanParser.sessionIdentity(for: "grok-session-token"))
        XCTAssertNil(CursorPlanParser.sessionIdentity(for: "bad token"))
    }

    func testGrokFallbackCarriesTheGrokSessionIdentity() async throws {
        let transport = SequenceTransport(responses: [
            CursorPlanHTTPResponse(statusCode: 200, body: Data(#"""
            {"config":{"creditUsagePercent":40,"currentPeriod":{"type":"USAGE_PERIOD_TYPE_WEEKLY","end":"2026-10-25T06:32:13.504Z"}}}
            """#.utf8))
        ])
        let provider = CursorPlanProvider(
            locator: CursorCredentialLocator(
                cursorDatabaseURL: URL(fileURLWithPath: NSTemporaryDirectory())
                    .appendingPathComponent("\(UUID().uuidString)-missing.vscdb"),
                grokAuthURL: try makeGrokAuth(token: "grok-session-token")
            ),
            transport: transport
        )

        let snapshot = try await provider.fetchSnapshot()
        XCTAssertEqual(snapshot.source, .grokPlan)
        XCTAssertEqual(snapshot.accountID, CursorPlanParser.sessionIdentity(for: "grok-session-token"))
        XCTAssertFalse(snapshot.accountID?.contains("grok-session-token") == true)
        XCTAssertEqual(snapshot.limits.first?.blockedReason, "Not signed in")
        XCTAssertTrue(snapshot.limits.first?.contextNote?.contains("Cursor desktop") == true)
        XCTAssertTrue(snapshot.limits.first?.contextNote?.contains("state.vscdb") == true)
    }

    func testReadsOnlyTheCursorAccessToken() throws {
        let database = try makeCursorDatabase(token: "cursor-session-token")
        let locator = CursorCredentialLocator(
            cursorDatabaseURL: database,
            grokAuthURL: URL(fileURLWithPath: "/tmp/gaugelet-missing-grok-auth.json")
        )
        XCTAssertEqual(try locator.cursorAccessToken(), "cursor-session-token")
        XCTAssertNil(CursorPlanParser.acceptedToken("bad token"))
        XCTAssertNil(CursorPlanParser.acceptedToken("line\nbreak"))
    }

    func testSealedCursorTokenIsUnsealedBeforeTheUsageRequest() async throws {
        let wrapped = "cursor-safe-storage:v1:djEwwi3rPCzgH6FHW1NlJGQPds3FWw2mAeVzkazOUTQ/MiI="
        let transport = SequenceTransport(responses: [
            CursorPlanHTTPResponse(statusCode: 200, body: try periodJSON(
                start: weeklyStart,
                end: weeklyEnd,
                total: 12,
                auto: nil,
                api: nil,
                prepaidCents: nil
            ))
        ])
        var locator = CursorCredentialLocator(
            cursorDatabaseURL: try makeCursorDatabase(token: wrapped),
            grokAuthURL: URL(fileURLWithPath: "/tmp/gaugelet-missing-grok-auth.json")
        )
        locator.cursorKeychainPassword = { _, _ in .password(Data("test-cursor-key".utf8)) }
        let provider = CursorPlanProvider(
            locator: locator,
            transport: transport,
            now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )

        let snapshot = try await provider.fetchSnapshot()
        let bearers = await transport.bearers

        XCTAssertEqual(snapshot.limits.first?.remainingPercent, 88)
        XCTAssertNil(snapshot.limits.first { $0.id == "cursor:session" })
        XCTAssertEqual(bearers, ["cursor-session-token"])
        XCTAssertFalse(bearers.contains { $0.contains("cursor-safe-storage") })
    }

    func testSealedCursorTokenWithoutKeychainIsNotCalledSignedOut() throws {
        let wrapped = "cursor-safe-storage:v1:djEwwi3rPCzgH6FHW1NlJGQPds3FWw2mAeVzkazOUTQ/MiI="
        var locator = CursorCredentialLocator(
            cursorDatabaseURL: try makeCursorDatabase(token: wrapped),
            grokAuthURL: URL(fileURLWithPath: "/tmp/gaugelet-missing-grok-auth.json")
        )
        locator.cursorKeychainPassword = { _, _ in .missing }

        guard case .blocked(let title, let hint) = try locator.cursorResolution() else {
            XCTFail("Expected a sealed token to stay blocked")
            return
        }
        XCTAssertEqual(title, "Token sealed")
        XCTAssertTrue(hint.contains("Cursor Safe Storage"))
        XCTAssertTrue(hint.contains("Cursor Key"))
        XCTAssertTrue(hint.contains("Cursor desktop"))
        XCTAssertTrue(hint.contains("state.vscdb"))
        XCTAssertFalse(hint.contains("djEw"))
        XCTAssertFalse(hint.contains("test-cursor-key"))
        XCTAssertNil(try locator.cursorAccessToken())

        locator.cursorKeychainPassword = { _, _ in .denied }
        guard case .blocked(let deniedTitle, let deniedHint) = try locator.cursorResolution() else {
            XCTFail("Expected a denied Keychain read to stay blocked")
            return
        }
        XCTAssertEqual(deniedTitle, "Token sealed")
        XCTAssertTrue(deniedHint.contains("did not allow Gaugelet"))
        XCTAssertTrue(deniedHint.contains("Cursor Safe Storage"))
        XCTAssertFalse(deniedHint.contains("djEw"))
    }

    func testSealedTokenUsesTheKeychainItemNamedForThatCursorApp() throws {
        let wrapped = "cursor-safe-storage:v1:djEwwi3rPCzgH6FHW1NlJGQPds3FWw2mAeVzkazOUTQ/MiI="
        let nightly = try cursorDatabase(appFolder: "Cursor Nightly", token: wrapped)
        var nightlyLocator = CursorCredentialLocator(
            cursorDatabaseURL: nightly,
            grokAuthURL: URL(fileURLWithPath: "/tmp/gaugelet-missing-grok-auth.json")
        )
        nightlyLocator.cursorKeychainPassword = { appName, _ in
            guard appName == "Cursor Nightly" else { return .missing }
            return .password(Data("test-cursor-key".utf8))
        }

        guard case .ready(let token, let source) = try nightlyLocator.cursorResolution() else {
            XCTFail("Expected the Nightly Safe Storage password to unseal the token")
            return
        }
        XCTAssertEqual(token, "cursor-session-token")
        XCTAssertTrue(source.contains("Cursor Nightly"))
        XCTAssertTrue(source.contains("unsealed"))
        XCTAssertFalse(source.contains(wrapped))

        nightlyLocator.cursorKeychainPassword = { _, _ in .missing }
        guard case .blocked(let title, let hint) = try nightlyLocator.cursorResolution() else {
            XCTFail("Expected a missing Nightly item to stay sealed")
            return
        }
        XCTAssertEqual(title, "Token sealed")
        XCTAssertTrue(hint.contains("Cursor Nightly Safe Storage"))
        XCTAssertTrue(hint.contains("Cursor Nightly Key"))
        XCTAssertFalse(hint.contains("“Cursor Safe Storage”"))
        XCTAssertFalse(hint.contains("djEw"))

        let insiders = try cursorDatabase(appFolder: "Cursor Insiders", token: wrapped)
        var insidersLocator = CursorCredentialLocator(
            cursorDatabaseURL: insiders,
            grokAuthURL: URL(fileURLWithPath: "/tmp/gaugelet-missing-grok-auth.json")
        )
        insidersLocator.cursorKeychainPassword = { appName, allowPrompt in
            guard appName == "Cursor Insiders" else { return .missing }
            XCTAssertFalse(allowPrompt)
            return .denied
        }
        guard case .blocked(let insidersTitle, let insidersHint) = try insidersLocator.cursorResolution() else {
            XCTFail("Expected a denied Insiders item to stay sealed")
            return
        }
        XCTAssertEqual(insidersTitle, "Token sealed")
        XCTAssertTrue(insidersHint.contains("Cursor Insiders Safe Storage"))
        XCTAssertTrue(insidersHint.contains("Cursor Insiders Key"))
        XCTAssertTrue(insidersHint.contains("did not allow Gaugelet"))
        XCTAssertFalse(insidersHint.contains("“Cursor Safe Storage”"))
        let nightlyItems = CursorKeychain.candidateItems(forAppName: "Cursor Nightly")
        XCTAssertEqual(nightlyItems.map(\.service), ["Cursor Nightly Safe Storage", "Cursor Nightly Safe Storage"])
        XCTAssertEqual(nightlyItems.map(\.account), ["Cursor Nightly Key", "Cursor Nightly"])
        let insidersItems = CursorKeychain.candidateItems(forAppName: "Cursor Insiders")
        XCTAssertEqual(insidersItems.map(\.account), ["Cursor Insiders Key", "Cursor Insiders"])
    }

    func testQuietKeychainQuerySuppressesBothPromptPaths() {
        let quiet = CursorKeychain.matchingQuery(
            service: "Cursor Safe Storage",
            account: "Cursor Key",
            prompt: false
        )
        let quietContext = quiet[kSecUseAuthenticationContext as String] as? LAContext
        XCTAssertEqual(quietContext?.interactionNotAllowed, true)
        XCTAssertEqual(
            quiet[kSecUseAuthenticationUI as String] as? String,
            kSecUseAuthenticationUIFail as String
        )

        let prompted = CursorKeychain.matchingQuery(
            service: "Cursor Nightly Safe Storage",
            account: "Cursor Nightly Key",
            prompt: true
        )
        let promptedContext = prompted[kSecUseAuthenticationContext as String] as? LAContext
        XCTAssertEqual(promptedContext?.interactionNotAllowed, false)
        XCTAssertNil(prompted[kSecUseAuthenticationUI as String])
        XCTAssertEqual(prompted[kSecAttrService as String] as? String, "Cursor Nightly Safe Storage")
        XCTAssertEqual(prompted[kSecAttrAccount as String] as? String, "Cursor Nightly Key")
    }

    func testBackgroundKeychainReadNeverEscalatesToAPrompt() {
        var calls: [(String, Bool)] = []
        let quiet = CursorKeychain.safeStoragePassword(forAppName: "Cursor", allowPrompt: false) { appName, prompt in
            calls.append((appName, prompt))
            return .denied
        }
        if case .denied = quiet {} else {
            XCTFail("Expected the quiet denial to stay denied")
        }
        XCTAssertEqual(calls.map(\.1), [false])

        calls.removeAll()
        let prompted = CursorKeychain.safeStoragePassword(forAppName: "Cursor Nightly", allowPrompt: true) { appName, prompt in
            calls.append((appName, prompt))
            return prompt ? .password(Data("test-cursor-key".utf8)) : .denied
        }
        if case .password(let password) = prompted {
            XCTAssertEqual(password, Data("test-cursor-key".utf8))
        } else {
            XCTFail("Expected the explicit read to unseal after the quiet denial")
        }
        XCTAssertEqual(calls.map(\.0), ["Cursor Nightly", "Cursor Nightly"])
        XCTAssertEqual(calls.map(\.1), [false, true])
    }

    func testCursorTimeoutStaysOnItsOwnRowWhenGrokLoads() async throws {
        let transport = TimeoutThenGrokTransport()
        let provider = CursorPlanProvider(
            locator: CursorCredentialLocator(
                cursorDatabaseURL: try makeCursorDatabase(token: "cursor-session-token"),
                grokAuthURL: try makeGrokAuth(token: "grok-session-token")
            ),
            transport: transport,
            now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )

        let snapshot = try await provider.fetchSnapshot()
        XCTAssertEqual(snapshot.limits.first?.blockedReason, "Timed out")
        XCTAssertTrue(snapshot.limits.first?.contextNote?.contains("12 seconds") == true)
        XCTAssertTrue(snapshot.limits.first?.contextNote?.contains("state.vscdb") == true)
        XCTAssertTrue(snapshot.limits.first?.contextNote?.contains("Cursor desktop") == true)
        XCTAssertFalse(snapshot.limits.first?.contextNote?.contains("cursor-session-token") == true)
        XCTAssertEqual(snapshot.limits.first { $0.id == "cursor:grok-included" }?.remainingPercent, 90)
    }

    func testMissingCursorDatabaseNamesTheDesktopApp() throws {
        let locator = CursorCredentialLocator(
            cursorDatabaseURL: URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("\(UUID().uuidString)-missing.vscdb"),
            grokAuthURL: URL(fileURLWithPath: "/tmp/gaugelet-missing-grok-auth.json")
        )
        guard case .missing(let hint) = try locator.cursorResolution() else {
            XCTFail("Expected a missing database to be not signed in")
            return
        }
        XCTAssertTrue(hint.contains("state.vscdb"))
        XCTAssertTrue(hint.contains("Cursor desktop"))
        XCTAssertFalse(hint.contains("cursorAuth/accessToken="))
    }

    func testGrokFileSuppliesATokenOnlyWhenCursorHasNoSession() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let auth = try makeGrokAuth(token: "grok-session-token", directory: directory)
        let locator = CursorCredentialLocator(
            cursorDatabaseURL: directory.appendingPathComponent("missing.vscdb"),
            grokAuthURL: auth
        )
        XCTAssertNil(try locator.cursorAccessToken())
        XCTAssertEqual(try locator.grokAccessToken(), "grok-session-token")
    }

    private func jwt(subject: String, signature: String = "sig") -> String {
        func segment(_ json: String) -> String {
            Data(json.utf8).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        return [
            segment(#"{"alg":"none"}"#),
            segment(#"{"sub":"\#(subject)"}"#),
            signature
        ].joined(separator: ".")
    }

    private func periodJSON(
        start: String,
        end: String,
        total: Double?,
        auto: Double?,
        api: Double?,
        planName: String? = nil,
        prepaidCents: Double?
    ) throws -> Data {
        var planUsage: [String: Any] = [:]
        if let total { planUsage["totalPercentUsed"] = total }
        if let auto { planUsage["autoPercentUsed"] = auto }
        if let api { planUsage["apiPercentUsed"] = api }
        var object: [String: Any] = [
            "billingCycleStart": start,
            "billingCycleEnd": end,
            "planUsage": planUsage
        ]
        if let planName { object["planName"] = planName }
        if let prepaidCents { object["prepaidBalanceCents"] = prepaidCents }
        return try JSONSerialization.data(withJSONObject: object)
    }

    private func providerReading(auth: URL) async throws -> UsageSnapshot {
        let provider = CursorPlanProvider(
            locator: CursorCredentialLocator(
                cursorDatabaseURL: auth.deletingLastPathComponent().appendingPathComponent("missing.vscdb"),
                grokAuthURL: auth
            ),
            transport: SequenceTransport(responses: [])
        )
        return try await provider.fetchSnapshot()
    }

    private func cursorDatabase(appFolder: String, token: String) throws -> URL {
        let storage = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent(appFolder, isDirectory: true)
            .appendingPathComponent("User", isDirectory: true)
            .appendingPathComponent("globalStorage", isDirectory: true)
        return try makeCursorDatabase(token: token, directory: storage)
    }

    private func makeCursorDatabase(token: String, directory: URL? = nil) throws -> URL {
        let directory = directory ?? URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let database = directory.appendingPathComponent("state.vscdb")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = [
            database.path,
            """
            CREATE TABLE ItemTable (key TEXT, value TEXT);
            INSERT INTO ItemTable VALUES ('cursorAuth/accessToken', '\(token)');
            INSERT INTO ItemTable VALUES ('secret.other', 'do-not-read');
            """
        ]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return database
    }

    private func makeGrokAuth(token: String, directory: URL? = nil) throws -> URL {
        let folder = directory ?? URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let body = """
        {"https://auth.x.ai::b1a00492-073a-47ea-816f-4c329264a828":{"key":"\(token)","refresh_token":"do-not-use","expires_at":"2030-01-01T00:00:00Z","auth_mode":"oidc","user_id":"user-42","oidc_client_id":"b1a00492-073a-47ea-816f-4c329264a828"}}
        """
        return try authFile(folder, body: body)
    }

    private func makeExpiredGrokAuth(directory: URL) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let body = """
        {"https://auth.x.ai::b1a00492-073a-47ea-816f-4c329264a828":{"key":"expired-access","refresh_token":"refresh-secret","expires_at":"2020-01-02T00:00:00Z","auth_mode":"oidc","user_id":"user-42","oidc_client_id":"b1a00492-073a-47ea-816f-4c329264a828"}}
        """
        return try authFile(directory, body: body)
    }

    private func authFile(_ directory: URL, body: String) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let auth = directory.appendingPathComponent("auth.json")
        try Data(body.utf8).write(to: auth)
        return auth
    }
}

private enum FixtureDate {
    static let fractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
}

private struct TimeoutThenGrokTransport: CursorPlanTransport {
    func post(url: URL, bearerToken: String, extraHeaders: [String: String], body: Data) async throws -> CursorPlanHTTPResponse {
        throw CursorPlanError.timedOut
    }

    func get(url: URL, bearerToken: String, extraHeaders: [String: String]) async throws -> CursorPlanHTTPResponse {
        CursorPlanHTTPResponse(statusCode: 200, body: Data(#"""
        {"config":{"creditUsagePercent":10,"currentPeriod":{"type":"USAGE_PERIOD_TYPE_WEEKLY","end":"2026-10-25T06:32:13.504Z"}}}
        """#.utf8))
    }

    func postForm(url: URL, fields: [String: String]) async throws -> CursorPlanHTTPResponse {
        throw CursorPlanError.invalidResponse
    }
}

private actor SequenceTransport: CursorPlanTransport {
    private var responses: [CursorPlanHTTPResponse]
    private(set) var requested: [URL] = []
    private(set) var bearers: [String] = []
    private(set) var getHeaders: [[String: String]] = []
    private(set) var formBodies: [String] = []

    init(responses: [CursorPlanHTTPResponse]) {
        self.responses = responses
    }

    func post(url: URL, bearerToken: String, extraHeaders: [String: String], body: Data) async throws -> CursorPlanHTTPResponse {
        requested.append(url)
        bearers.append(bearerToken)
        guard !responses.isEmpty else { throw CursorPlanError.invalidResponse }
        return responses.removeFirst()
    }

    func get(url: URL, bearerToken: String, extraHeaders: [String: String]) async throws -> CursorPlanHTTPResponse {
        requested.append(url)
        bearers.append(bearerToken)
        getHeaders.append(extraHeaders)
        guard !responses.isEmpty else { throw CursorPlanError.invalidResponse }
        return responses.removeFirst()
    }

    func postForm(url: URL, fields: [String: String]) async throws -> CursorPlanHTTPResponse {
        requested.append(url)
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&+=?")
        let encoded = fields
            .map { key, value in
                let encodedKey = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
                let encodedValue = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
                return "\(encodedKey)=\(encodedValue)"
            }
            .joined(separator: "&")
        formBodies.append(encoded)
        guard !responses.isEmpty else { throw CursorPlanError.invalidResponse }
        return responses.removeFirst()
    }
}
