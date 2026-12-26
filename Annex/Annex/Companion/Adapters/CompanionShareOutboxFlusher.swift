import Foundation
import ClubhouseTransport

@MainActor protocol CompanionShareDelivery {
    func capabilities(for route: CompanionShareTarget.Route) async throws -> AnnexCapabilities
    /// Nil only when the current conversation offers Wake.
    func session(for route: CompanionShareTarget.Route, refresh: Bool) async throws -> String?
    func wake(_ route: CompanionShareTarget.Route) async throws
    func upload(_ attachment: CompanionShareAttachment, data: Data, image: Bool,
                to route: CompanionShareTarget.Route, epoch: String) async throws -> String
    func execute(_ command: AnnexCommand, to route: CompanionShareTarget.Route, recovering: Bool) async throws -> AnnexCommandReceipt
}

@MainActor struct CompanionShareOutboxFlusher {
    let store: CompanionShareOutboxStore
    let delivery: any CompanionShareDelivery
    /// Only the app drains. MainActor ownership spans awaits and is shared by all windows/store instances.
    private static var draining = Set<URL>()

    /// True requests a delayed pass (short network interruption or a racing foreground event).
    @discardableResult
    func flush(online: Set<CompanionShareTarget.Route>, changed: () async -> Void = {}) async throws -> Bool {
        guard Self.draining.insert(store.root).inserted else { return true }
        defer { Self.draining.remove(store.root) }
        try await store.recoverInterrupted()
        var attempted = Set<UUID>()
        var retry = false
        while !Task.isCancelled, let item = try await store.claim(online: online, excluding: attempted) {
            attempted.insert(item.id)
            await changed()
            do {
                try await deliver(item)
            } catch {
                let issue = Self.issue(error)
                if issue == .unavailable { retry = true }
                try await store.deferDelivery(item.id, issue: issue == .unavailable ? nil : issue)
                await changed()
                continue
            }
            try await store.remove(item.id, confirmed: true)
            await changed()
        }
        return retry
    }

    private static func issue(_ error: Error) -> CompanionShareIssue {
        if let problem = error as? CompanionShareIssue { return problem }
        if error is CancellationError || error is URLError { return .unavailable }
        switch error as? AnnexTransportError {
        case .commandNotSent, .disconnected, .queueOverflow, .commandInFlight, .rejected(409, "voice_call_active", _):
            return .unavailable
        case .commandOutcomeUnknown, .duplicateCommandConflict: return .unknown
        case .unsupportedCapability, .rejected(404, _, _): return .unsupported
        case .rejected(413, _, _): return .tooLarge
        case .rejected(409, "not_chat", _): return .notChat
        case .none: return .storage
        default: return .refused
        }
    }

    private func deliver(_ item: CompanionShareItem) async throws {
        try Task.checkCancellation()
        let route = item.target.id
        let caps = try await delivery.capabilities(for: route)
        guard caps.version == 1, caps.controlAuth == "mtls-pinned-client", caps.controlAvailable == true,
              caps.commands.contains("chat.send"), caps.idempotency.scope == "peer-and-epoch",
              caps.idempotency.ttlMs > 0, caps.idempotency.maxEntries > 0 else { throw CompanionShareIssue.refused }
        let text = try await store.message(item)
        let attempt: CompanionShareItem.Attempt
        if let previous = item.attempt {
            // A replay within the original retention window uses the identical command. The transport
            // returns a cached receipt or does receipt-only recovery if it already saw this command.
            guard previous.epoch == caps.epoch, previous.startedAt <= Date(), Date() < previous.expiresAt,
                  Date().timeIntervalSince(previous.startedAt) * 1000 < Double(caps.idempotency.ttlMs) else {
                throw CompanionShareIssue.unknown
            }
            attempt = previous
        } else {
            let images = try Self.imageRoutes(item.attachments, caps: caps)
            let prepared = try await prepare(item, caps: caps, images: images)
            let start = Date()
            attempt = .init(epoch: caps.epoch, sessionID: prepared.session, attachmentIDs: prepared.ids, startedAt: start,
                            expiresAt: start.addingTimeInterval(min(3600, Double(caps.idempotency.ttlMs) / 1000)))
            try Task.checkCancellation()
            try await store.checkpoint(item.id, attempt: attempt)
        }
        let command = AnnexCommand(commandID: item.id.uuidString, epoch: attempt.epoch,
            kind: .send(agentID: route.dispatcherAgentID, sessionID: attempt.sessionID, text: text,
                        attachmentIDs: attempt.attachmentIDs), createdAt: attempt.startedAt)
        let receipt: AnnexCommandReceipt
        do {
            receipt = try await delivery.execute(command, to: route, recovering: item.attempt != nil)
        } catch AnnexTransportError.commandNotSent where item.attempt == nil {
            // Proven pre-dispatch failure. Uploaded ids can expire during an extended disconnect.
            try await store.checkpoint(item.id, attempt: nil)
            throw CompanionShareIssue.unavailable
        } catch AnnexTransportError.commandOutcomeUnknown where item.attempt == nil {
            // Give a lost acknowledgement one automatic reconciliation. Never mint a new id.
            throw CompanionShareIssue.unavailable
        }
        guard receipt.version == 1, receipt.commandId == command.commandID, receipt.epoch == command.epoch,
              receipt.wrongMachine == nil else { throw CompanionShareIssue.unknown }
        switch receipt.status {
        case .completed: return
        case .failed: throw CompanionShareIssue.unknown
        case .rejected: throw CompanionShareIssue.refused
        }
    }

    static func imageRoutes(_ attachments: [CompanionShareAttachment], caps: AnnexCapabilities) throws -> [Bool] {
        var count = 0
        return try attachments.map { file in
            if file.isRaster, let limits = caps.attachments, limits.isUsable,
               limits.imageTypes.contains(file.mimeType), file.bytes <= limits.maxImageBytes, count < limits.maxCount {
                count += 1
                return true
            }
            guard let limits = caps.fileAttachments, limits.isUsable else { throw CompanionShareIssue.unsupported }
            guard file.bytes <= limits.byteLimit else { throw CompanionShareIssue.tooLarge }
            return false
        }
    }

    private func prepare(_ item: CompanionShareItem, caps: AnnexCapabilities, images: [Bool]) async throws
        -> (session: String, ids: [String]) {
        let route = item.target.id
        for pass in 0...1 {
            var session = try await delivery.session(for: route, refresh: pass > 0)
            if session == nil {
                guard caps.commands.contains("agent.start") else { throw CompanionShareIssue.sleeping }
                try await delivery.wake(route)
                session = try await delivery.session(for: route, refresh: true)
            }
            guard let session, !session.isEmpty else { throw CompanionShareIssue.sleeping }
            do {
                var ids: [String] = []
                for (file, image) in zip(item.attachments, images) {
                    try Task.checkCancellation()
                    let bytes = try await store.bytes(file, of: item)
                    let id = try await delivery.upload(file, data: bytes, image: image, to: route, epoch: caps.epoch)
                    guard !ids.contains(id), !id.isEmpty, id.utf8.count <= 128 else { throw CompanionShareIssue.refused }
                    ids.append(id)
                }
                return (session, ids)
            } catch AnnexTransportError.rejected(409, "not_chat", _) where pass == 0 {
                // The runtime stopped between reading the chat and uploading. Re-read Wake permission;
                // unused upload IDs belong to the previous runtime and must not be mixed with new ones.
                continue
            }
        }
        throw CompanionShareIssue.sleeping
    }
}
