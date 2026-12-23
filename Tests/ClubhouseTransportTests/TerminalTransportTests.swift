import Foundation
import Testing
@testable import ClubhouseTransport

// MARK: Input chunking

@Test func shortInputIsSentWhole() {
    #expect(AnnexTerminalInput.chunks("ls -la\r") == ["ls -la\r"])
    #expect(AnnexTerminalInput.chunks("").isEmpty)
}

@Test func longInputIsSplitUnderTheDesktopCap() {
    let text = String(repeating: "a", count: 150_000)
    let chunks = AnnexTerminalInput.chunks(text)
    #expect(chunks.count == 3)
    #expect(chunks.allSatisfy { $0.utf16.count <= 65_536 })
    #expect(chunks.joined() == text)
}

@Test func chunksNeverSplitASurrogatePair() {
    // Each emoji is two UTF-16 units; an odd cap would cut one in half if chunking counted units blindly.
    let text = "x" + String(repeating: "😀", count: 20)
    let chunks = AnnexTerminalInput.chunks(text, maxLength: 5)
    #expect(chunks.joined() == text)
    #expect(chunks.allSatisfy { $0.utf16.count <= 5 })
    #expect(chunks.allSatisfy { String($0.unicodeScalars).unicodeScalars.allSatisfy { $0.value != 0xFFFD } })
    #expect(chunks.first == "x😀😀")
}

// MARK: Attach stitching

@Test func outputAtOrBeforeTheSnapshotIsDropped() {
    #expect(AnnexTerminalOutput.unseen("old", outputSeq: 10, snapshotSeq: 10) == nil)
    #expect(AnnexTerminalOutput.unseen("old", outputSeq: 4, snapshotSeq: 10) == nil)
}

@Test func outputAfterTheSnapshotIsKeptAndAStraddlingFrameIsTrimmed() {
    #expect(AnnexTerminalOutput.unseen("new", outputSeq: 13, snapshotSeq: 10) == "new")
    #expect(AnnexTerminalOutput.unseen("abcdef", outputSeq: 12, snapshotSeq: 10) == "ef")
    #expect(AnnexTerminalOutput.unseen("any", outputSeq: nil, snapshotSeq: 10) == "any")
    #expect(AnnexTerminalOutput.unseen("any", outputSeq: 3, snapshotSeq: nil) == "any")
}

@Test func aStraddleInsideASurrogatePairStartsAtTheNextScalar() {
    // "a😀b" is 4 units; the last 2 units are the emoji's low half and "b".
    #expect(AnnexTerminalOutput.unseen("a😀b", outputSeq: 4, snapshotSeq: 2) == "b")
    #expect(AnnexTerminalOutput.unseen("a😀b", outputSeq: 4, snapshotSeq: 1) == "😀b")
}

// MARK: Frames and capability

@Test func framesMatchTheDesktopProtocol() throws {
    func decode(_ frame: AnnexTerminalFrame) throws -> AnnexJSON { try JSONDecoder().decode(AnnexJSON.self, from: frame.encoded()) }
    let project = try decode(.spawnShell(sessionID: "s1", projectID: "p1", agentID: nil))
    #expect(project["type"]?.string == "pty:spawn-shell")
    #expect(project["payload"] == .object(["sessionId": .string("s1"), "projectId": .string("p1")]))
    let agent = try decode(.spawnShell(sessionID: "s1", projectID: "p1", agentID: "a1"))
    #expect(agent["payload"]?["agentId"]?.string == "a1")
    #expect(try decode(.input(id: "s1", data: "x"))["payload"] == .object(["agentId": .string("s1"), "data": .string("x")]))
    #expect(try decode(.resize(id: "s1", cols: 80, rows: 24))["payload"]?["cols"] == .integer(80))
    #expect(try decode(.close(sessionID: "s1"))["type"]?.string == "pty:close")
    #expect(try decode(.attach(agentID: "a1"))["payload"] == .object(["agentId": .string("a1")]))
    let reattach = try decode(.reattachShell(sessionID: "s1", cols: 44, rows: 12))
    #expect(reattach["type"]?.string == "pty:reattach-shell")
    #expect(reattach["payload"] == .object(["sessionId": .string("s1"), "cols": .integer(44), "rows": .integer(12)]))
    #expect(AnnexTerminalFrame.id(of: AnnexEnvelope(type: "pty:reattach-shell:ack", payload: .object(["sessionId": .string("s1")]))) == "s1")
    #expect(AnnexTerminalFrame.id(of: AnnexEnvelope(type: "error", payload: .object(["op": .string("pty:input"), "agentId": .string("s1")]))) == "s1")
}

private func capabilities(_ terminal: String?, shellReattach: String? = nil) throws -> AnnexCapabilities {
    let block = (terminal.map { #","terminal":\#($0)"# } ?? "") + (shellReattach.map { #","shellReattach":\#($0)"# } ?? "")
    let json = #"{"version":1,"epoch":"e","controlAuth":"mtls-pinned-client","client":{"version":"0.43.0"},"controlAvailable":true,"commands":[],"idempotency":{"scope":"s","maxEntries":1,"ttlMs":1}\#(block)}"#
    return try JSONDecoder().decode(AnnexCapabilities.self, from: Data(json.utf8))
}

@Test func terminalCapabilityGatesTerminals() throws {
    #expect(try capabilities(nil).supportsTerminal == false)
    let full = try capabilities(#"{"version":1,"projectShell":true,"agentShell":true,"agentAttach":false,"maxShellsPerConnection":8,"maxInputLength":4096}"#)
    #expect(full.supportsTerminal)
    #expect(full.terminal?.agentAttach == false)
    #expect(full.terminal?.maxInputLength == 4096)
    // A malformed or future block grants nothing, without failing the rest of the document.
    #expect(try capabilities(#"{"version":"one","projectShell":"yes"}"#).supportsTerminal == false)
    #expect(try capabilities(#"{"version":2,"projectShell":true}"#).supportsTerminal == false)
    #expect(try capabilities(#"{"version":1,"projectShell":true}"#).terminal?.maxInputLength == 65_536)
}

private let usableTerminal = #"{"version":1,"projectShell":true,"agentShell":true,"agentAttach":false}"#

@Test func shellReattachCapabilityIsDecodedTolerantlyAndGatesOnKnownVersions() throws {
    // Absent: no reattach, and everything else is as before.
    let absent = try capabilities(usableTerminal)
    #expect(absent.shellReattach == nil && !absent.supportsShellReattach && absent.supportsTerminal)
    // Valid.
    let valid = try capabilities(usableTerminal, shellReattach: #"{"version":1,"graceSeconds":120}"#)
    #expect(valid.shellReattach == .init(version: 1, graceSeconds: 120) && valid.supportsShellReattach)
    // Malformed blocks grant nothing and don't fail the document.
    for block in [#""yes""#, "42", "[]", "null", #"{"version":"1","graceSeconds":120}"#, #"{"version":1,"graceSeconds":"long"}"#, #"{"version":1}"#, #"{"graceSeconds":120}"#, "{}"] {
        let caps = try capabilities(usableTerminal, shellReattach: block)
        #expect(!caps.supportsShellReattach, "\(block)")
        #expect(caps.supportsTerminal, "\(block) leaves terminals alone")
    }
    // No grace, or a version this phone doesn't know (1 only), is the legacy path.
    #expect(try !capabilities(usableTerminal, shellReattach: #"{"version":1,"graceSeconds":0}"#).supportsShellReattach)
    #expect(try !capabilities(usableTerminal, shellReattach: #"{"version":1,"graceSeconds":-5}"#).supportsShellReattach)
    #expect(try !capabilities(usableTerminal, shellReattach: #"{"version":2,"graceSeconds":120}"#).supportsShellReattach)
    #expect(try !capabilities(usableTerminal, shellReattach: #"{"version":0,"graceSeconds":120}"#).supportsShellReattach)
    // Without terminals there is nothing to reattach.
    #expect(try !capabilities(nil, shellReattach: #"{"version":1,"graceSeconds":120}"#).supportsShellReattach)
    #expect(try !capabilities(#"{"version":2,"projectShell":true}"#, shellReattach: #"{"version":1,"graceSeconds":120}"#).supportsShellReattach)
}

// MARK: Transport

private actor TerminalSocket: AnnexWebSocket {
    private var messages = [Data(#"{"type":"snapshot","payload":{"lastSeq":0,"projects":[],"agents":{}}}"#.utf8)]
    private var pending: CheckedContinuation<Data, Error>?
    private var holdInput = false
    private var inputSend: CheckedContinuation<Void, Never>?
    private(set) var sent: [AnnexJSON] = []
    func receive() async throws -> Data {
        if !messages.isEmpty { return messages.removeFirst() }
        return try await withCheckedThrowingContinuation { pending = $0 }
    }
    func push(_ json: String) {
        let data = Data(json.utf8)
        if let pending { self.pending = nil; pending.resume(returning: data) } else { messages.append(data) }
    }
    func holdNextInput() { holdInput = true }
    func releaseInput() { inputSend?.resume(); inputSend = nil }
    func send(_ data: Data) async throws {
        let frame = try JSONDecoder().decode(AnnexJSON.self, from: data)
        sent.append(frame)
        if holdInput, frame["type"]?.string == "pty:input" {
            holdInput = false
            await withCheckedContinuation { inputSend = $0 }
        }
    }
    func ping() {}
    func close() { pending?.resume(throwing: AnnexTransportError.disconnected); pending = nil }
}

private actor TerminalIO: AnnexIO {
    let identity = AnnexPairingIdentity()
    let terminal: Bool
    let maxInputLength: Int
    let shellReattach: AnnexJSON?
    let socket = TerminalSocket()
    init(terminal: Bool, maxInputLength: Int, shellReattach: AnnexJSON? = nil) {
        self.terminal = terminal; self.maxInputLength = maxInputLength; self.shellReattach = shellReattach
    }
    func perform(_ request: URLRequest) throws -> AnnexHTTPResponse {
        let body: AnnexJSON
        if request.url?.path.hasSuffix("identity") == true {
            body = try .object(["publicKey": .string(identity.publicKeyBase64), "fingerprint": .string(AnnexPairingIdentity.fingerprint(publicKeyBase64: identity.publicKeyBase64))])
        } else {
            var caps: [String: AnnexJSON] = ["version": .integer(1), "epoch": .string("e"), "controlAuth": .string("mtls-pinned-client"), "client": .object(["version": .string("0.43.0")]), "controlAvailable": .bool(true),
                                             "commands": .array([]), "idempotency": .object(["scope": .string("s"), "maxEntries": .integer(1), "ttlMs": .integer(3_600_000)])]
            if terminal {
                caps["terminal"] = .object(["version": .integer(1), "projectShell": .bool(true), "agentShell": .bool(true), "agentAttach": .bool(true),
                                            "maxShellsPerConnection": .integer(8), "maxInputLength": .integer(Int64(maxInputLength))])
            }
            if let shellReattach { caps["shellReattach"] = shellReattach }
            body = .object(caps)
        }
        return try AnnexHTTPResponse(status: 200, data: JSONEncoder().encode(body))
    }
    func openWebSocket(_ request: URLRequest) -> any AnnexWebSocket { socket }
}

private func connected(terminal: Bool, maxInputLength: Int = 4, shellReattach: AnnexJSON? = nil) async throws -> (AnnexTransport, TerminalIO, AsyncThrowingStream<AnnexTransportEvent, Error>, AsyncStream<AnnexTerminalEvent>) {
    let io = TerminalIO(terminal: terminal, maxInputLength: maxInputLength, shellReattach: shellReattach)
    let fingerprint = try AnnexPairingIdentity.fingerprint(publicKeyBase64: io.identity.publicKeyBase64)
    let host = try TrustedAnnexHost(endpoint: AnnexEndpoint(host: "127.0.0.1", port: 4321), verifiedHostID: fingerprint,
                                    verifiedCertificatePin: AnnexCertificatePin(sha256: String(repeating: "ab", count: 32)))
    let credentials = MemoryAnnexCredentialStore()
    await credentials.save(try AnnexCredential(bearerToken: "fake-only"), for: host.hostID)
    let transport = AnnexTransport(host: host, credentials: credentials, io: io)
    let events = await transport.events()
    let terminalEvents = await transport.terminalEvents()
    try await transport.connect()
    for try await event in events { if case .message(let envelope) = event, envelope.type == "snapshot" { break } }
    return (transport, io, events, terminalEvents)
}

@Test func terminalFramesTravelOnTheirOwnStream() async throws {
    let (transport, io, events, terminalEvents) = try await connected(terminal: true)
    await io.socket.push(#"{"type":"pty:data","payload":{"agentId":"s1","data":"hi","outputSeq":2}}"#)
    await io.socket.push(#"{"type":"error","payload":{"message":"session_not_found","op":"pty:close","sessionId":"s1"}}"#)
    await io.socket.push(#"{"type":"agent:status","payload":{"id":"a1","status":"running"}}"#)
    var frames: [String] = []
    for await event in terminalEvents {
        if case .frame(let envelope) = event { frames.append(envelope.type) }
        if frames.count == 2 { break }
    }
    #expect(frames == ["pty:data", "error"])
    // The chat stream sees the next ordinary message, and no terminal frames.
    for try await event in events {
        if case .message(let envelope) = event, envelope.type != "snapshot" { #expect(envelope.type == "agent:status"); break }
    }
    await transport.disconnect()
}

@Test func sendTerminalSplitsInputUnderTheAdvertisedCap() async throws {
    let (transport, io, _, _) = try await connected(terminal: true)
    try await transport.sendTerminal(.input(id: "s1", data: "abcdefghij"))
    let inputs = await io.socket.sent.filter { $0["type"]?.string == "pty:input" }.compactMap { $0["payload"]?["data"]?.string }
    #expect(inputs == ["abcd", "efgh", "ij"])
    await transport.disconnect()
    await #expect(throws: AnnexTransportError.self) { try await transport.sendTerminal(.input(id: "s1", data: "x")) }
}

@Test func sendTerminalNeedsTheCapability() async throws {
    let (transport, _, _, _) = try await connected(terminal: false)
    await #expect(throws: AnnexTransportError.unsupportedCapability("terminal")) {
        try await transport.sendTerminal(.spawnShell(sessionID: "s1", projectID: "p1", agentID: nil))
    }
    await transport.disconnect()
}

@Test(arguments: [0, 1]) func fullInputFrameBoundary(extraByte: Int) async throws {
    let id = "s1"
    let boundary = try 65_536 - AnnexTerminalFrame.input(id: id, data: "").encoded().count
    let (transport, io, _, _) = try await connected(terminal: true, maxInputLength: 65_536)
    let text = String(repeating: "a", count: boundary + extraByte)
    try await transport.sendTerminal(.input(id: id, data: text))
    let inputs = await io.socket.sent.filter { $0["type"]?.string == "pty:input" }
    #expect(inputs.count == 1 + extraByte)
    #expect(try JSONEncoder().encode(inputs[0]).count == 65_536)
    #expect(inputs.compactMap { $0["payload"]?["data"]?.string }.joined() == text)
    await transport.disconnect()
}

@Test func anUnfitTerminalIDFailsBeforeSending() async throws {
    let (transport, io, _, _) = try await connected(terminal: true)
    await #expect(throws: AnnexTransportError.rejected(status: 413, code: "terminal_input_too_large")) {
        try await transport.sendTerminal(.input(id: String(repeating: "x", count: 65_536), data: "x"))
    }
    #expect(await io.socket.sent.allSatisfy { $0["type"]?.string != "pty:input" })
    await transport.disconnect()
}

@Test func pastedUnicodeAndEscapesFitEncodedFrames() async throws {
    let (transport, io, _, _) = try await connected(terminal: true, maxInputLength: 65_536)
    let pasted = "\u{1B}[200~" + String(repeating: "😀\r\"\\/\u{00}", count: 15_000) + "\u{1B}[201~"
    try await transport.sendTerminal(.input(id: "session-with-a-longer-id", data: pasted))
    let inputs = await io.socket.sent.filter { $0["type"]?.string == "pty:input" }
    #expect(inputs.count > 1)
    for frame in inputs {
        #expect(try JSONEncoder().encode(frame).count <= 65_536)
        #expect((frame["payload"]?["data"]?.string?.utf16.count ?? 0) <= 65_536)
    }
    let received = inputs.compactMap { $0["payload"]?["data"]?.string }
    #expect(received.joined() == pasted)
    #expect(received.filter { $0.contains("\u{1B}[200~") }.count == 1)
    #expect(received.filter { $0.contains("\u{1B}[201~") }.count == 1)
    await transport.disconnect()
}

@Test func encodedInputBoundaryAndUnicodeScalars() throws {
    for size in [65_534, 65_535] {
        let text = String(repeating: "a", count: size)
        let chunks = AnnexTerminalInput.chunks(text)
        #expect(chunks.count == (size == 65_534 ? 1 : 2))
        #expect(chunks.joined() == text)
        for chunk in chunks { #expect(try JSONEncoder().encode(chunk).count <= 65_536) }
    }
    let allEscapes = String((0...31).compactMap(UnicodeScalar.init).map(Character.init)) + "\"\\/é😀"
    let chunks = AnnexTerminalInput.chunks(String(repeating: allEscapes, count: 100), maxEncodedBytes: 17)
    #expect(chunks.joined() == String(repeating: allEscapes, count: 100))
    for chunk in chunks { #expect(try JSONEncoder().encode(chunk).count <= 17) }
}

@Test func aReceivedInputRefusalStopsRemainingChunksAndAllowsFreshInput() async throws {
    let (transport, io, _, terminalEvents) = try await connected(terminal: true)
    await io.socket.holdNextInput()
    let send = Task { try await transport.sendTerminal(.input(id: "s1", data: "abcdefghijkl")) }
    for _ in 0..<1000 {
        if await io.socket.sent.contains(where: { $0["type"]?.string == "pty:input" }) { break }
        await Task.yield()
    }
    await io.socket.push(#"{"type":"error","payload":{"message":"pty:input data exceeds 64KB limit","op":"pty:input","agentId":"s1"}}"#)
    for await event in terminalEvents {
        if case .frame(let envelope) = event, envelope.type == "error" { break }
    }
    await io.socket.releaseInput()
    await #expect(throws: AnnexTransportError.rejected(status: 400, code: "terminal_input_rejected")) { try await send.value }
    let sent = await io.socket.sent.filter { $0["type"]?.string == "pty:input" }
    #expect(sent.count == 1)
    #expect(sent.first?["payload"]?["data"]?.string == "abcd")
    try await transport.sendTerminal(.input(id: "s1", data: "new"))
    #expect(await io.socket.sent.last?["payload"]?["data"]?.string == "new")
    await transport.disconnect()
}

@Test func reattachNeedsAKnownShellReattachVersion() async throws {
    let known = try await connected(terminal: true, shellReattach: .object(["version": .integer(1), "graceSeconds": .integer(120)]))
    #expect(await known.0.supportsShellReattach() == true)
    try await known.0.sendTerminal(.reattachShell(sessionID: "s1", cols: 44, rows: 12))
    let sent = await known.1.socket.sent.last
    #expect(sent?["type"]?.string == "pty:reattach-shell")
    #expect(sent?["payload"] == .object(["sessionId": .string("s1"), "cols": .integer(44), "rows": .integer(12)]))
    await known.0.disconnect()
    #expect(await known.0.supportsShellReattach() == nil, "Not known while disconnected: neither yes nor no")

    // A version this phone doesn't know, and a desktop without the block: the legacy path, and nothing is sent.
    for block: AnnexJSON? in [.object(["version": .integer(2), "graceSeconds": .integer(120)]), nil, .object(["version": .integer(1), "graceSeconds": .integer(0)])] {
        let (transport, io, _, _) = try await connected(terminal: true, shellReattach: block)
        #expect(await transport.supportsShellReattach() == false)
        await #expect(throws: AnnexTransportError.unsupportedCapability("shellReattach")) {
            try await transport.sendTerminal(.reattachShell(sessionID: "s1", cols: 44, rows: 12))
        }
        #expect(await !io.socket.sent.contains { $0["type"]?.string == "pty:reattach-shell" }, "Nothing reattach-shaped reached the socket")
        // Ordinary spawns still work.
        try await transport.sendTerminal(.spawnShell(sessionID: "s1", projectID: "p1", agentID: nil))
        #expect(await io.socket.sent.last?["type"]?.string == "pty:spawn-shell")
        await transport.disconnect()
    }
}

// MARK: Voice heartbeat (same event socket)

/// The real transport puts exactly the desktop's frame on the connected /ws socket (voice-broker-v1 §7):
/// envelope {type, payload}; payload EXACTLY {type, sessionId, seq}.
@Test func voiceHeartbeatGoesOnTheEventSocketInTheExactShape() async throws {
    let (transport, io, _, _) = try await connected(terminal: false)
    let session = "vb_" + String(repeating: "0a", count: 16)
    try await transport.sendVoiceHeartbeat(sessionID: session, seq: 1)
    try await transport.sendVoiceHeartbeat(sessionID: session, seq: 2_147_483_647)
    let beats = await io.socket.sent.filter { $0["type"]?.string == "voice.heartbeat" }
    #expect(beats.count == 2)
    for beat in beats { guard case .object(let envelope) = beat else { Issue.record("not an object"); continue }
        #expect(Set(envelope.keys) == ["type", "payload"])
        guard case .object(let payload)? = envelope["payload"] else { Issue.record("no payload"); continue }
        #expect(Set(payload.keys) == ["type", "sessionId", "seq"])
        #expect(payload["type"] == .string("voice.heartbeat") && payload["sessionId"] == .string(session))
    }
    #expect(beats.map { $0["payload"]?["seq"] } == [.integer(1), .integer(2_147_483_647)])
    // Out of the host's range, or not a plain token: nothing is sent.
    for (id, seq) in [(session, 0), (session, 2_147_483_648), (session, -1), ("", 1), ("vb_x\"}", 1), (String(repeating: "a", count: 129), 1)] {
        await #expect(throws: AnnexTransportError.commandNotSent) { try await transport.sendVoiceHeartbeat(sessionID: id, seq: seq) }
    }
    #expect(await io.socket.sent.filter { $0["type"]?.string == "voice.heartbeat" }.count == 2)
    // Not connected: refused, never queued for later.
    await transport.disconnect()
    await #expect(throws: AnnexTransportError.disconnected) { try await transport.sendVoiceHeartbeat(sessionID: session, seq: 3) }
    #expect(await io.socket.sent.filter { $0["type"]?.string == "voice.heartbeat" }.count == 2)
}

/// #1062: the single post-goodbye drain beat uses the same `voice.heartbeat` frame and event socket, adding
/// only `playbackDrained: true` to the payload while normal heartbeats keep the exact three-key shape.
@Test func voiceHeartbeatPlaybackDrainedAddsOnlyPlaybackDrainedTrue() async throws {
    let (transport, io, _, _) = try await connected(terminal: false)
    let session = "vb_" + String(repeating: "1b", count: 16)
    try await transport.sendVoiceHeartbeat(sessionID: session, seq: 1)
    try await transport.sendVoiceHeartbeat(sessionID: session, seq: 2, playbackDrained: true)
    let beats = await io.socket.sent.filter { $0["type"]?.string == "voice.heartbeat" }
    #expect(beats.count == 2)

    guard case .object(let normalPayload)? = beats[0]["payload"] else { Issue.record("missing normal payload"); return }
    #expect(Set(normalPayload.keys) == ["type", "sessionId", "seq"])
    #expect(normalPayload["playbackDrained"] == nil)

    guard case .object(let drainEnvelope) = beats[1],
          case .object(let drainPayload)? = drainEnvelope["payload"] else { Issue.record("missing drain payload"); return }
    #expect(Set(drainEnvelope.keys) == ["type", "payload"])
    #expect(Set(drainPayload.keys) == ["type", "sessionId", "seq", "playbackDrained"])
    #expect(drainPayload["type"] == .string("voice.heartbeat"))
    #expect(drainPayload["sessionId"] == .string(session))
    #expect(drainPayload["seq"] == .integer(2))
    #expect(drainPayload["playbackDrained"] == .bool(true))

    // Validation and disconnected checks still apply identically when playbackDrained is true.
    await #expect(throws: AnnexTransportError.commandNotSent) {
        try await transport.sendVoiceHeartbeat(sessionID: "", seq: 3, playbackDrained: true)
    }
    await transport.disconnect()
    await #expect(throws: AnnexTransportError.disconnected) {
        try await transport.sendVoiceHeartbeat(sessionID: session, seq: 3, playbackDrained: true)
    }
    #expect(await io.socket.sent.filter { $0["type"]?.string == "voice.heartbeat" }.count == 2)
}
