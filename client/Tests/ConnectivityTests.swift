import XCTest
@testable import CloudStream

/// Path debounce and the offline download hold.
@MainActor
final class ConnectivityTests: XCTestCase {
    func testBriefDropIsIgnored() async throws {
        let monitor = ConnectivityMonitor()
        monitor.handle(online: false, expensive: false, constrained: false, debounce: .milliseconds(200))
        monitor.handle(online: true, expensive: false, constrained: false)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(monitor.isOnline, "a flap shorter than the debounce must not go offline")
    }

    func testSustainedDropGoesOfflineAndRecoversImmediately() async throws {
        let monitor = ConnectivityMonitor()
        monitor.handle(online: false, expensive: false, constrained: false, debounce: .milliseconds(20))
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertFalse(monitor.isOnline)
        XCTAssertTrue(DownloadService.shared.isNetworkSuspended)

        monitor.handle(online: true, expensive: true, constrained: false)
        XCTAssertTrue(monitor.isOnline)
        XCTAssertTrue(monitor.isExpensive)
        XCTAssertFalse(DownloadService.shared.isNetworkSuspended)
    }

    /// F-003: speeds measured on one network say nothing about the next.
    func testAnotherNetworkOrAWakeForgetsMeasuredSpeeds() {
        let monitor = ConnectivityMonitor()
        defer { ConnectionSpeed.shared.reset() }
        monitor.handle(online: true, expensive: false, constrained: false, network: "en0,192.168.1.1")
        ConnectionSpeed.shared.record(host: "cdn.example", bytesPerSecond: 5e6)
        monitor.handle(online: true, expensive: false, constrained: false, network: "en0,192.168.1.1")
        XCTAssertNotNil(ConnectionSpeed.shared.rate(of: "cdn.example"), "the same network")
        monitor.handle(online: true, expensive: true, constrained: false, network: "en0,172.20.10.1")
        XCTAssertNil(ConnectionSpeed.shared.rate(of: "cdn.example"), "a phone's hotspot is another line")
        ConnectionSpeed.shared.record(host: "cdn.example", bytesPerSecond: 5e6)
        monitor.noteWake()
        XCTAssertNil(ConnectionSpeed.shared.rate(of: "cdn.example"), "the Mac may have woken somewhere else")
    }

    func testAChangeAReturnAndAWakeTogetherTellTheEngineOnce() async throws {
        let monitor = ConnectivityMonitor()
        defer { monitor.stop(); ConnectionSpeed.shared.reset() }
        var told = 0
        monitor.tellEngine = { told += 1 }
        monitor.handle(online: true, expensive: false, constrained: false, network: "en0,192.168.1.1")
        try await Task.sleep(for: ConnectivityMonitor.engineNoticeDelay + .milliseconds(300))
        XCTAssertEqual(told, 0, "the network found at launch is no change")

        monitor.handle(online: true, expensive: false, constrained: false, network: "en0,10.0.0.1")
        monitor.handle(online: true, expensive: false, constrained: false, network: "en0,utun4,10.0.0.1")
        monitor.noteWake()
        try await Task.sleep(for: ConnectivityMonitor.engineNoticeDelay + .milliseconds(300))
        XCTAssertEqual(told, 1, "one call for all three")

        monitor.handle(online: false, expensive: false, constrained: false, debounce: .milliseconds(10))
        try await Task.sleep(for: .milliseconds(100))
        monitor.handle(online: true, expensive: false, constrained: false, network: "en0,utun4,10.0.0.1")
        try await Task.sleep(for: ConnectivityMonitor.engineNoticeDelay + .milliseconds(300))
        XCTAssertEqual(told, 2, "the network came back")
    }

    func testDoHURLValidation() {
        XCTAssertTrue(NetworkSettingsView.isValidDoHURL("https://dns.example/dns-query"))
        XCTAssertFalse(NetworkSettingsView.isValidDoHURL("http://dns.example/dns-query"))
        XCTAssertFalse(NetworkSettingsView.isValidDoHURL("dns.example"))
    }

    func testNetworkSettingsDecodes() throws {
        let json = #"{"dns":"quad9","customDohUrl":null,"httpCacheMb":50,"resolvers":[{"id":"system","label":"System"}],"cacheSizeBytes":1024}"#
        let settings = try JSONDecoder().decode(NetworkSettingsDto.self, from: Data(json.utf8))
        XCTAssertEqual(settings.dns, "quad9")
        XCTAssertEqual(settings.resolvers.first?.id, "system")
        XCTAssertNil(settings.resolvers.first?.filtering, "an older engine sends no filtering flag")
        XCTAssertEqual(settings.cacheSizeBytes, 1024)
    }

    /// Filtering resolvers are marked in the picker and the footer.
    func testFilteringResolversAreMarked() throws {
        let json = #"[{"id":"system","label":"System","filtering":false},{"id":"cloudflare","label":"Cloudflare","filtering":false},{"id":"adguard","label":"AdGuard","filtering":true}]"#
        let options = try JSONDecoder().decode([ResolverOptionDto].self, from: Data(json.utf8))
        XCTAssertEqual(options.map { NetworkSettingsView.resolverLabel($0) },
                       ["System Default", "Cloudflare", "AdGuard (may block streaming sites)"])

        let plain = NetworkSettingsView.resolverFooter(selected: options[1])
        XCTAssertTrue(plain.contains("only if the encrypted resolver can't be reached"))
        XCTAssertFalse(plain.contains("blocks some sites"))
        let filtering = NetworkSettingsView.resolverFooter(selected: options[2])
        XCTAssertTrue(filtering.contains("AdGuard blocks some sites"))
        XCTAssertTrue(filtering.contains("choose Cloudflare or System Default"))
        XCTAssertFalse(NetworkSettingsView.resolverFooter(selected: nil).contains("blocks some sites"))
    }

    /// The network counts as settled again only a while after waking.
    @MainActor
    func testTheNetworkIsUnsettledForAWhileAfterWaking() {
        let monitor = ConnectivityMonitor()
        XCTAssertTrue(monitor.isSettled)
        monitor.noteWake()
        XCTAssertFalse(monitor.isSettled)
        monitor.noteWake(at: .now - ConnectivityMonitor.wakeGrace - .seconds(1))
        XCTAssertTrue(monitor.isSettled)
    }
}
