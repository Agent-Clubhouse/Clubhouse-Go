import Foundation
import Testing
import CryptoKit
import Framebriar

/// Consumer smoke checks use synthetic records and an injected HTTP adapter only. Never a live endpoint.
@Suite(.serialized) struct AdoptionTests {
    @Test(arguments: [429, 503])
    func retryAfterIsPositiveAndHonorsServerDates(status: Int) async throws {
        for header in [String?.none, "0", "0.2", "Wed, 21 Oct 2020 07:28:00 GMT", "120", "Fri, 15 Jan 2027 08:02:00 GMT"] {
            let rig = try Fixture()
            let client = try rig.client(); await client.resume()
            try await client.connect(invitation: String(repeating: "i", count: 43))
            let telemetry = try Telemetry(client: client, configuration: rig.config, transport: rig.network,
                observeAppLifecycle: false, now: rig.clock.now,
                sleep: { _ in try? await Task.sleep(for: .seconds(3600)) }, random: { 0 })
            defer { telemetry.dispose() }
            await rig.network.replyToTelemetry(status: status, retryAfter: header)
            telemetry.log(.info, "app.adoption.check")
            #expect(await telemetry.flush() == false)
            let delay = telemetry.stats().blockedUntil.timeIntervalSince(rig.clock.now())
            #expect(delay > 0, "No zero-delay telemetry retry burst")
            if header == "120" || header == "Fri, 15 Jan 2027 08:02:00 GMT" {
                #expect(delay == 120, "Both 429 and 503 must honor valid Retry-After")
            }
            #expect(await telemetry.flush() == false)
            #expect(await rig.network.telemetryRequests == 1, "No second request before the deadline")
        }
    }
    @Test func aStaleClearTokenDeletesNothing() async throws {
        let rig = try Fixture(); let client = try rig.client(); await client.resume()
        try await client.connect(invitation: String(repeating: "i", count: 43))
        try await rig.enqueue("First synthetic held report", on: client)
        try await client.connect(invitation: String(repeating: "j", count: 43))
        let before = await client.status()
        let stale = try #require(before.clearToken)
        #expect(before.heldForEnrollment == 1)
        try await rig.enqueue("Second synthetic held report", on: client)
        try await client.connect(invitation: String(repeating: "k", count: 43))
        let ids = try rig.queue.load(scope: rig.config.storageScope).map(\.feedback.id)
        let refused = await client.clearHeldReports(clearToken: stale)
        #expect(refused.code == "stale-release" && refused.cleared == 0)
        #expect(try rig.queue.load(scope: rig.config.storageScope).map(\.feedback.id) == ids)
        let current = await client.status()
        #expect(current.heldForEnrollment == 2 && current.clearToken != stale)
        let cleared = await client.clearHeldReports(clearToken: current.clearToken)
        #expect(cleared.cleared == 2 && cleared.remaining == 0)
        #expect(await rig.network.delivered.isEmpty)
    }
    @Test func savedEnrollmentAndOfflineQueueSurviveUpgradeAndReconnect() async throws {
        let env = ProcessInfo.processInfo.environment
        let root = env["FRAMEBRIAR_ADOPTION_STORE"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.temporaryDirectory.appending(path: "go-framebriar-adoption-\(UUID().uuidString)")
        let restore = env["FRAMEBRIAR_ADOPTION_PHASE"] == "restore"
        let rig = try Fixture(root: root)
        if !restore {
            let previous = try await seed(rig, root: root)
            #expect(previous.client == nil, "The original Client must be gone before a restored Client is created")
            guard previous.client == nil else { return }
        }
        if env["FRAMEBRIAR_ADOPTION_PHASE"] == "seed" { return }
        try await restoreAndDeliver(rig, root: root)
    }
    @Test func enrollmentAndQueuedReportWrittenByPreviousSDKArePreserved() async throws {
        let fixture = try #require(Bundle.module.url(forResource: "enrollment-7b7de7d", withExtension: "json", subdirectory: "Fixtures"))
        let snapshot = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: fixture))
        let root = FileManager.default.temporaryDirectory.appending(path: "go-framebriar-legacy-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let rig = try Fixture(root: root)
        let queueName = try #require(snapshot["queueName"])
        #expect(queueName.range(of: "^[a-f0-9]{64}\\.json$", options: .regularExpression) != nil)
        guard queueName.range(of: "^[a-f0-9]{64}\\.json$", options: .regularExpression) != nil else { return }
        for (key, file) in [("enrollment", rig.enrollment.file),
                ("queue", root.appending(path: "queue").appending(path: queueName)),
                ("witness", root.appending(path: "witness.json"))] {
            let encoded = try #require(snapshot[key])
            let bytes = try #require(Data(base64Encoded: encoded))
            try bytes.write(to: file)
        }
        try await restoreAndDeliver(rig, root: root, expectedRedeems: 0)
    }
    private func seed(_ rig: Fixture, root: URL) async throws -> RetiredClient {
        let client = try rig.client(); let retired = RetiredClient(client)
        await client.resume(); try await client.connect(invitation: String(repeating: "i", count: 43))
        await rig.network.setOffline(true)
        let id = try await rig.enqueue("Persisted synthetic upgrade report", on: client)
        #expect(await client.deliver(id) == .saved(.offline))
        #expect(await client.status().lastReceivedID == nil)
        let rows = try rig.queue.load(scope: rig.config.storageScope)
        let enrollment = try rig.enrollment.load(scope: rig.config.storageScope)
        #expect(rows.count == 1 && rows[0].feedback.id == id && rows[0].attempts == 1)
        let witness = UpgradeWitness(id: id, enrollmentRef: enrollment.enrollmentRef,
            refreshToken: enrollment.refreshToken, attempts: rows[0].attempts,
            enrollmentHash: try hash(rig.enrollment.file), queueHash: try hash(queueFile(root)))
        try JSONEncoder().encode(witness).write(to: root.appending(path: "witness.json"))
        // Synthetic persisted bytes let the next CI head prove a real old-to-new restore.
        let snapshot = ["enrollment": try Data(contentsOf: rig.enrollment.file).base64EncodedString(),
            "queue": try Data(contentsOf: queueFile(root)).base64EncodedString(),
            "queueName": try queueFile(root).lastPathComponent,
            "witness": try Data(contentsOf: root.appending(path: "witness.json")).base64EncodedString()]
        let encoded = try JSONSerialization.data(withJSONObject: snapshot, options: [.sortedKeys])
        print("FRAMEBRIAR_UPGRADE_SEED " + String(decoding: encoded, as: UTF8.self))
        await client.pause()
        return retired
    }
    private func hash(_ file: URL) throws -> String { SHA256.hash(data: try Data(contentsOf: file)).map { String(format: "%02x", $0) }.joined() }
    private func queueFile(_ root: URL) throws -> URL {
        let files = try FileManager.default.contentsOfDirectory(at: root.appending(path: "queue"), includingPropertiesForKeys: nil).filter { $0.pathExtension == "json" }
        return try #require(files.count == 1 ? files.first : nil)
    }
    private func restoreAndDeliver(_ rig: Fixture, root: URL, expectedRedeems: Int? = nil) async throws {
        let witness = try JSONDecoder().decode(UpgradeWitness.self, from: Data(contentsOf: root.appending(path: "witness.json")))
        let record = try rig.enrollment.load(scope: rig.config.storageScope)
        #expect(record.enrolled && record.enrollmentRef == witness.enrollmentRef && record.refreshToken == witness.refreshToken)
        let before = try rig.queue.load(scope: rig.config.storageScope)
        #expect(before.map(\.feedback.id) == [witness.id] && before[0].attempts == witness.attempts)
        rig.clock.advance(60); await rig.network.setOffline(false)
        let restored = try rig.client()
        #expect(try hash(rig.enrollment.file) == witness.enrollmentHash)
        #expect(try hash(queueFile(root)) == witness.queueHash, "Initialization preserves every saved byte")
        await restored.resume()
        let initial = await restored.status()
        #expect(initial.canSubmit && initial.queued == 1)
        try await restored.refreshAccess()
        #expect(await rig.network.redeems == (expectedRedeems ?? (ProcessInfo.processInfo.environment["FRAMEBRIAR_ADOPTION_PHASE"] == "restore" ? 0 : 1)))
        try await restored.flush()
        let received = await restored.status()
        #expect(received.queued == 0 && received.lastReceivedID == witness.id)
        #expect(await rig.network.delivered == [witness.id])
        try await restored.flush()
        #expect(await rig.network.delivered == [witness.id], "Reconnect delivers once, with the same ID and a receipt")
        #expect(try rig.enrollment.load(scope: rig.config.storageScope).enrollmentRef == witness.enrollmentRef)
    }
}

private struct UpgradeWitness: Codable { var id: UUID; var enrollmentRef: String?; var refreshToken: String?; var attempts: Int; var enrollmentHash: String; var queueHash: String }
private final class RetiredClient { weak var client: Client?; init(_ client: Client) { self.client = client } }
private struct Fixture {
    let config = try! Configuration(gameID: "go-sdk-adoption")
    let clock = SampleClock()
    let network: SampleNetwork
    let enrollment: SampleEnrollmentFile
    let queue: FileFeedbackStore
    init(root: URL = FileManager.default.temporaryDirectory.appending(path: "go-framebriar-adoption-\(UUID().uuidString)")) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        enrollment = SampleEnrollmentFile(file: root.appending(path: "enrollment.json"))
        queue = try FileFeedbackStore(directory: root.appending(path: "queue"))
        network = SampleNetwork(clock: clock)
    }
    func client() throws -> Client { try Client(configuration: config, transport: network, enrollmentStore: enrollment, feedbackStore: queue, now: clock.now) }
    @discardableResult func enqueue(_ text: String, on client: Client) async throws -> UUID {
        let report = try ReviewedFeedback(configuration: config, notes: text, capturedAt: clock.now())
        return try await client.enqueue(report, enrollmentRef: enrollment.load(scope: config.storageScope).enrollmentRef)
    }
}
private final class SampleClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date(timeIntervalSince1970: 1_800_000_000) // Fri, 15 Jan 2027 08:00:00 GMT
    func now() -> Date { lock.withLock { date } }
    func advance(_ seconds: Double) { lock.withLock { date += seconds } }
}
private final class SampleEnrollmentFile: EnrollmentStore, @unchecked Sendable {
    let file: URL
    private let lock = NSLock()
    init(file: URL) { self.file = file }
    func load(scope: String) throws -> EnrollmentRecord {
        try lock.withLock {
            do { return try JSONDecoder().decode(EnrollmentRecord.self, from: Data(contentsOf: file)) }
            catch CocoaError.fileReadNoSuchFile { return EnrollmentRecord() }
        }
    }
    func save(_ record: EnrollmentRecord, scope: String) throws {
        try lock.withLock { try JSONEncoder().encode(record).write(to: file, options: .atomic) }
    }
}
private actor SampleNetwork: HTTPTransport {
    let clock: SampleClock
    var offline = false
    var telemetryStatus = 200
    var retryAfter: String?
    private(set) var telemetryRequests = 0
    private(set) var redeems = 0
    private(set) var delivered: [UUID] = []
    init(clock: SampleClock) { self.clock = clock }
    func setOffline(_ value: Bool) { offline = value }
    func replyToTelemetry(status: Int, retryAfter: String?) { telemetryStatus = status; self.retryAfter = retryAfter }
    func send(_ request: URLRequest) throws -> HTTPResponse {
        if offline { throw FramebriarError.network }
        let path = request.url!.path
        var headers = ["content-type": "application/json"]
        let object: [String: Any]
        let status: Int
        if path.contains("/otlp/") {
            telemetryRequests += 1; status = telemetryStatus; object = [:]
            if let retryAfter { headers["retry-after"] = retryAfter }
        } else if path.hasSuffix("/reports") {
            let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            let id = UUID(uuidString: body["id"] as! String)!
            delivered.append(id); status = 200; object = ["id": id.uuidString.lowercased(), "status": "ready", "gameId": "go-sdk-adoption"]
        } else {
            guard path.hasSuffix("access/redeem") || path.hasSuffix("access/refresh") else { throw FramebriarError.network }
            if path.hasSuffix("access/redeem") { redeems += 1 }
            status = 200
            let token = redeems <= 1 ? "r" : redeems == 2 ? "s" : "t"
            object = ["v": 1, "scopeVersion": 2, "gameId": "go-sdk-adoption", "token": String(repeating: "b", count: 43),
                "refreshToken": String(repeating: token, count: 43), "expiresAt": clock.now().addingTimeInterval(3600).ISO8601Format(),
                "refreshExpiresAt": Date(timeIntervalSince1970: 1_800_086_400).ISO8601Format()]
        }
        return HTTPResponse(status: status, headers: headers, body: try JSONSerialization.data(withJSONObject: object))
    }
}
