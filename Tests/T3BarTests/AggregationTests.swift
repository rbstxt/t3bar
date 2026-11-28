import XCTest
@testable import T3Bar

final class AggregationTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func window(_ id: String, _ kind: WindowKind, _ label: String, used: Double,
                        resetIn hours: Double? = nil, minutes: Int? = nil) -> LimitWindow {
        LimitWindow(id: id, kind: kind, label: label, usedPercent: used,
                    resetsAt: hours.map { now.addingTimeInterval($0 * 3600) }, durationMins: minutes)
    }

    private func limits(_ windows: [LimitWindow], unavailable: String? = nil) -> UsageLimits {
        UsageLimits(checkedAt: now, windows: windows, unavailableReason: unavailable,
                    unavailableMessage: nil, credentialFingerprint: nil)
    }

    private func provider(_ driver: String, name: String, email: String? = nil, plan: String? = nil,
                          limits: UsageLimits?) -> ProviderStatus {
        ProviderStatus(instanceId: driver, driver: driver, displayName: name, enabled: true, installed: true,
                       status: "ready", email: email, plan: plan, workspaceId: nil, accentColor: nil, limits: limits)
    }

    func testHubAccountsAverageIntoOneCodexSection() {
        // Codex itself reports "unsupported"; its numbers come from two hub accounts.
        let codex = provider("codex", name: "Codex", limits: limits([], unavailable: "unsupported"))
        let hub = HubSource(id: "hub", label: "hub", accounts: [
            HubAccount(id: "a", driver: "codex", email: "hana@giga.example", plan: "ChatGPT Plus Subscription",
                       workspaceId: "w1", limits: limits([
                        window("primary", .session, "Session", used: 6, resetIn: 3, minutes: 300),
                        window("secondary", .weekly, "Weekly", used: 1, resetIn: 160, minutes: 10080),
                       ])),
            HubAccount(id: "b", driver: "codex", email: "taro@corp.example", plan: "ChatGPT Plus Subscription",
                       workspaceId: "w2", limits: limits([
                        window("primary", .weekly, "Weekly", used: 23, resetIn: 150, minutes: 10080),
                       ])),
        ], error: nil)

        let groups = Aggregator.groups(providers: [codex], sources: [hub], now: now)
        XCTAssertEqual(groups.map(\.name), ["Codex"])
        let codexGroup = groups[0]
        XCTAssertTrue(codexGroup.hasManyAccounts)
        XCTAssertEqual(codexGroup.plan, "Plus")
        XCTAssertEqual(codexGroup.windows.map(\.label), ["Session", "Weekly"])
        XCTAssertEqual(codexGroup.windows[0].remainingPercent, 94)
        // Codex groups by kind, so the two weekly windows share one row: (99 + 77) / 2.
        XCTAssertEqual(codexGroup.windows[1].remainingPercent, 88)
        XCTAssertEqual(codexGroup.windows[1].members.map(\.account.initials), ["HG", "TC"])
        XCTAssertEqual(codexGroup.tightest?.remainingPercent, 88)
    }

    func testSameLoginFromProviderAndHubIsOneAccount() {
        let direct = provider("codex", name: "Codex", email: "Me@Mail.example",
                              limits: limits([window("primary", .session, "Session", used: 10)]))
        var newer = limits([window("primary", .session, "Session", used: 40)])
        newer.checkedAt = now.addingTimeInterval(60)
        let hub = HubSource(id: "hub", label: "hub", accounts: [
            HubAccount(id: "x", driver: "codex", email: "me@mail.example", plan: nil, workspaceId: nil, limits: newer),
        ], error: nil)

        let group = Aggregator.groups(providers: [direct], sources: [hub], now: now)[0]
        XCTAssertFalse(group.hasManyAccounts)
        XCTAssertEqual(group.windows[0].remainingPercent, 60, "the newer reading wins")
    }

    func testPaceAndExpectedMarker() {
        // 2 of 5 hours gone (40%) but 70% used: well ahead of a steady pace.
        let claude = provider("claudeAgent", name: "Claude", limits: limits([
            window("five_hour", .session, "Session", used: 70, resetIn: 3, minutes: 300),
            window("seven_day", .weekly, "Weekly", used: 10, resetIn: 84, minutes: 10080),
        ]))
        let group = Aggregator.groups(providers: [claude], sources: [], now: now)[0]
        XCTAssertEqual(group.windows[0].pace, .ahead)
        XCTAssertEqual(group.windows[0].members[0].expectedRemaining ?? 0, 0.6, accuracy: 0.001)
        XCTAssertEqual(group.windows[1].pace, .under)
    }

    func testSpentWeeklyEmptiesSession() {
        let claude = provider("claudeAgent", name: "Claude", limits: limits([
            window("five_hour", .session, "Session", used: 20, resetIn: 2, minutes: 300),
            window("seven_day", .weekly, "Weekly", used: 100, resetIn: 30, minutes: 10080),
        ]))
        let group = Aggregator.groups(providers: [claude], sources: [], now: now)[0]
        XCTAssertEqual(group.windows[0].remainingPercent, 0)
        XCTAssertEqual(group.windows[0].nextReset, now.addingTimeInterval(30 * 3600))
        XCTAssertNil(group.windows[0].pace)
    }

    func testHidesUnsupportedAndDisabledButExplainsFailures() {
        var disabled = provider("kiro", name: "Kiro", limits: limits([window("w", .weekly, "Weekly", used: 5)]))
        disabled.enabled = false
        let unsupported = provider("pi", name: "Pi", limits: limits([], unavailable: "unsupported"))
        let failed = provider("grok", name: "Grok", limits: limits([], unavailable: "probeFailed"))
        let groups = Aggregator.groups(providers: [disabled, unsupported, failed], sources: [], now: now)
        XCTAssertEqual(groups.map(\.name), ["Grok"])
        XCTAssertNotNil(groups[0].notice)
        XCTAssertTrue(groups[0].windows.isEmpty)
    }

    func testCursorDropsDuplicateOverall() {
        let cursor = provider("cursor", name: "Cursor", limits: limits([
            window("autoPercentUsed", .monthly, "Cursor Models", used: 46.7, resetIn: 100),
            window("totalPercentUsed", .monthly, "Overall", used: 46.7, resetIn: 100),
        ]))
        let group = Aggregator.groups(providers: [cursor], sources: [], now: now)[0]
        XCTAssertEqual(group.windows.map(\.label), ["Overall"])
        XCTAssertEqual(group.windows[0].remainingPercent, 53)
    }

    func testProjectsRunOutOnlyWhenItBeatsTheReset() {
        // 2h of 5h gone, 70% used: 30% left at 35%/h runs out in ~51 minutes, before the 3h reset.
        let fast = window("five_hour", .session, "Session", used: 70, resetIn: 3, minutes: 300)
        let empties = Aggregator.projectedEmpty(fast, now: now)
        XCTAssertEqual(empties?.timeIntervalSince(now) ?? 0, 30 / 35 * 3600, accuracy: 1)

        // 10% used over 3.5 days of a week lasts well past the reset.
        let slow = window("seven_day", .weekly, "Weekly", used: 10, resetIn: 84, minutes: 10080)
        XCTAssertNil(Aggregator.projectedEmpty(slow, now: now))

        // Five minutes in, the rate means nothing yet.
        let early = window("five_hour", .session, "Session", used: 20, resetIn: 4.92, minutes: 300)
        XCTAssertNil(Aggregator.projectedEmpty(early, now: now))

        // Spent already: the reset time is what matters, not a forecast.
        let spent = window("five_hour", .session, "Session", used: 100, resetIn: 1, minutes: 300)
        XCTAssertNil(Aggregator.projectedEmpty(spent, now: now))

        let claude = provider("claudeAgent", name: "Claude", limits: limits([fast, slow]))
        let group = Aggregator.groups(providers: [claude], sources: [], now: now)[0]
        XCTAssertNotNil(group.windows[0].emptiesAt)
        XCTAssertNil(group.windows[1].emptiesAt)
    }

    func testSumsResetCreditsAndKeepsOldestReading() throws {
        let json = """
        {"checkedAt":"2026-11-20T07:15:42.231Z","windows":[{"id":"primary","kind":"weekly","label":"Weekly","usedPercent":23}],
         "resetCredits":{"availableCount":1,"nextExpiresAt":"2026-12-12T20:45:21.790Z"}}
        """
        var a = try XCTUnwrap(LimitsDecoder.limits(JSONSerialization.jsonObject(with: Data(json.utf8))))
        XCTAssertEqual(a.resetCredits, 1)
        XCTAssertNotNil(a.resetCreditsExpireAt)
        var b = a
        b.checkedAt = a.checkedAt.addingTimeInterval(600)
        b.resetCredits = 2
        let hub = HubSource(id: "hub", label: "hub", accounts: [
            HubAccount(id: "a", driver: "codex", email: "a@x.example", plan: nil, workspaceId: nil, limits: a),
            HubAccount(id: "b", driver: "codex", email: "b@x.example", plan: nil, workspaceId: nil, limits: b),
        ], error: nil)
        let group = Aggregator.groups(providers: [], sources: [hub], now: now)[0]
        XCTAssertEqual(group.credits.map(\.count), [1, 2])
        XCTAssertEqual(group.credits.map(\.account.initials), ["AX", "BX"])
        XCTAssertEqual(group.checkedAt, a.checkedAt)
    }

    func testPlanLabels() {
        XCTAssertEqual(Aggregator.shortPlan("ChatGPT Pro 200 Subscription", provider: "Codex"), "Pro 200")
        XCTAssertEqual(Aggregator.shortPlan("Claude Pro", provider: "Claude"), "Pro")
        XCTAssertNil(Aggregator.shortPlan("Cursor account", provider: "Cursor"))
        XCTAssertNil(Aggregator.shortPlan("Google account", provider: "Antigravity"))
    }

    func testDecodesServerJSON() throws {
        let json = """
        {"instanceId":"claudeAgent","driver":"claudeAgent","displayName":"Claude","enabled":true,"installed":true,
         "status":"ready","auth":{"status":"authenticated","label":"Max"},
         "usageLimits":{"checkedAt":"2026-11-20T07:15:28.863Z","windows":[
           {"id":"five_hour","kind":"session","label":"Session","usedPercent":28,"resetsAt":"2026-11-20T10:30:00.134Z","windowDurationMins":300},
           {"id":"x","kind":"future-kind","label":"New","usedPercent":140}]}}
        """
        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let p = try XCTUnwrap(LimitsDecoder.provider(raw))
        XCTAssertEqual(p.plan, "Max")
        XCTAssertEqual(p.limits?.windows.count, 2)
        XCTAssertEqual(p.limits?.windows[1].kind, .other)
        XCTAssertEqual(p.limits?.windows[1].usedPercent, 100)
        XCTAssertNotNil(p.limits?.windows[0].resetsAt)
    }
}

@MainActor
final class RouterUsageTests: XCTestCase {
    func testDecodesRouterUsageIntoAGroup() throws {
        let json = #"{"model":"m","provider":{"id":"mistral","name":"Mistral（Vibe 枠）"},"usageLimits":{"checkedAt":"2026-11-28T22:30:31.290Z","windows":[{"id":"vibe","kind":"monthly","label":"Vibe & Studio（月間）","usedPercent":37.8,"resetsAt":"2026-12-01T00:00:00Z","windowDurationMins":43200}]}}"#
        let status = try XCTUnwrap(RouterUsage.decode(Data(json.utf8)))
        let groups = Aggregator.groups(providers: [status], sources: [], now: Date(timeIntervalSince1970: 1_796_000_000))
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups[0].name, "1zrouter")
        XCTAssertEqual(groups[0].plan, "Mistral（Vibe 枠）")
        XCTAssertEqual(groups[0].windows.first?.remainingPercent, 62)
    }

    func testPayAsYouGoShowsANotice() throws {
        let json = #"{"model":"m","provider":{"id":"x","name":"X"},"usageLimits":{"checkedAt":"2026-11-28T22:30:31.290Z","windows":[],"unavailable":{"reason":"unsupported","message":"枠なし"}}}"#
        let status = try XCTUnwrap(RouterUsage.decode(Data(json.utf8)))
        let groups = Aggregator.groups(providers: [status], sources: [], now: Date())
        XCTAssertEqual(groups.first?.notice, "枠なし")
    }
}

@MainActor
final class AntigravityUsageTests: XCTestCase {
    private let json = #"{"conversation_id":"","status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-weekly","window":"weekly","remaining_fraction":0.3568,"reset_time":"2026-12-03T12:57:13Z"},{"id":"gemini-5h","window":"5h","remaining_fraction":1,"reset_time":"2026-11-29T04:33:46Z"}]},{"name":"Claude and GPT models","buckets":[{"id":"3p-weekly","window":"weekly","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"},{"id":"3p-5h","window":"5h","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"}]}]}}}"#

    func testDecodesTheCliOutput() throws {
        let limits = try XCTUnwrap(AntigravityUsage.decode(Data(json.utf8), now: Date()))
        let byId = Dictionary(uniqueKeysWithValues: limits.windows.map { ($0.id, $0) })
        XCTAssertEqual(byId["gemini-weekly"]?.label, "Gemini · Weekly")
        XCTAssertEqual(byId["gemini-weekly"]?.kind, .weekly)
        XCTAssertEqual(byId["gemini-weekly"]?.usedPercent ?? 0, 64.32, accuracy: 0.01)
        XCTAssertEqual(byId["gemini-5h"]?.kind, .session)
        XCTAssertEqual(byId["3p-5h"]?.label, "Claude & GPT · 5-hour")
        XCTAssertNil(byId["3p-weekly"]?.resetsAt) // the epoch means "never used"
    }

    func testReplacesT3CodesAntigravityNumbers() throws {
        let cli = try XCTUnwrap(AntigravityUsage.decode(Data(json.utf8), now: Date()))
        let stale = UsageLimits(checkedAt: Date(), windows: [
            LimitWindow(id: "gemini-weekly", kind: .weekly, label: "Gemini · Weekly", usedPercent: 2, resetsAt: nil, durationMins: nil),
        ])
        let t3 = ProviderStatus(instanceId: "agy", driver: "antigravity", displayName: "Antigravity", enabled: true,
                                installed: true, status: "ready", email: "a@b.c", plan: nil, workspaceId: nil,
                                accentColor: nil, limits: stale)
        let other = ProviderStatus(instanceId: "c", driver: "codex", displayName: nil, enabled: true, installed: true,
                                   status: "ready", email: nil, plan: nil, workspaceId: nil, accentColor: nil, limits: nil)
        let hub = HubSource(id: "h", label: "h", accounts: [HubAccount(id: "x", driver: "antigravity", limits: stale)], error: nil)
        let (list, hubs) = UsageStore.overridingAntigravity([t3, other], [hub], with: cli)
        XCTAssertEqual(list.map(\.driver), ["antigravity", "codex"])
        XCTAssertEqual(list[0].limits, cli)
        XCTAssertTrue(hubs[0].accounts.isEmpty)
        let group = try XCTUnwrap(Aggregator.groups(providers: list, sources: hubs, now: Date()).first)
        XCTAssertEqual(group.name, "Antigravity")
        XCTAssertEqual(group.windows.first { $0.id.hasSuffix("gemini-weekly") }?.remainingPercent, 36)
    }

    func testWithoutTheCliT3CodesNumbersStay() {
        let (list, _) = UsageStore.overridingAntigravity([], [], with: nil)
        XCTAssertTrue(list.isEmpty)
    }
}
