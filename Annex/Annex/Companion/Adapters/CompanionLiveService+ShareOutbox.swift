import Foundation
import ClubhouseTransport

extension CompanionLiveService {
    /// Rejoin the registry to the installed service at every network boundary. Never cache a bare
    /// transport in the outbox, use a superseded registration, or follow a wrong_machine response.
    func shareTransport(for route: CompanionShareTarget.Route,
                        registry: AnnexTransportRegistry) async throws -> CompanionLeasedTransport {
        let before = pairingSnapshot()
        let registrations = await registry.all()
        guard isCurrent(before, hostID: route.hostID),
              let registration = registrations.first(where: { $0.host.hostID == route.hostID }),
              registration.contentPermissionScope == route.permissionScope,
              let lease = installedLease(for: registration) else {
            throw CompanionShareIssue.unavailable
        }
        try Task.checkCancellation()
        return lease
    }
}

@MainActor struct CompanionLiveShareDelivery: CompanionShareDelivery {
    let service: CompanionLiveService
    let registry: AnnexTransportRegistry
    let store: CompanionStore

    private func current(_ route: CompanionShareTarget.Route, epoch: String? = nil) throws -> CompanionTarget {
        guard store.shareCatalog.ready.contains(route),
              let host = store.hosts.first(where: { $0.id == route.hostID }),
              let target = host.dispatcherAgent?.id, target.agentID == route.dispatcherAgentID,
              epoch == nil || host.controlEpoch == epoch, !store.isDispatcherVoiceLocked(target),
              !store.pendingCommands.contains(target) else { throw CompanionShareIssue.unavailable }
        return target
    }

    func capabilities(for route: CompanionShareTarget.Route) async throws -> AnnexCapabilities {
        let transport = try await service.shareTransport(for: route, registry: registry)
        guard let caps = await transport.negotiatedCapabilities() else { throw CompanionShareIssue.unavailable }
        _ = try current(route, epoch: caps.epoch)
        return caps
    }

    func session(for route: CompanionShareTarget.Route, refresh: Bool) async throws -> CompanionShareSession? {
        let target = try current(route)
        guard !store.conversation(for: target).isLoading else { throw CompanionShareIssue.unavailable }
        if refresh || store.shareCatalog.sleeping.contains(route) {
            await store.load(target, force: true)
        } else {
            await store.loadOnOpen(target)
        }
        guard try current(route) == target, store.canOperate(target) else { throw CompanionShareIssue.unavailable }
        if store.canWake(target) { return nil }
        guard store.canSend(target), let session = store.conversation(for: target).sessionID else {
            throw CompanionShareIssue.sleeping
        }
        return .init(id: session, supportsImages: store.attachmentLimits(for: target) != nil)
    }

    func wake(_ route: CompanionShareTarget.Route) async throws {
        _ = try await service.shareTransport(for: route, registry: registry)
        let target = try current(route)
        guard store.canWake(target) else { throw CompanionShareIssue.unavailable }
        // The normal Wake path reserves the target, honors canStart and reloads the live session.
        await store.wake(target, .wake)
    }

    func upload(_ attachment: CompanionShareAttachment, data: Data, image: Bool,
                to route: CompanionShareTarget.Route, epoch: String) async throws -> String {
        let transport = try await service.shareTransport(for: route, registry: registry)
        let target = try current(route, epoch: epoch)
        guard store.canOperate(target) else { throw CompanionShareIssue.unavailable }
        do {
            if image {
                return try await transport.upload(agentID: target.agentID, data: data, mimeType: attachment.mimeType).attachmentId
            }
            return try await transport.uploadFile(agentID: target.agentID, data: data, filename: attachment.filename).attachmentId
        } catch where !transport.isLive {
            throw CompanionShareIssue.unavailable
        }
    }

    func execute(_ command: AnnexCommand, to route: CompanionShareTarget.Route, recovering: Bool) async throws -> AnnexCommandReceipt {
        let target: CompanionTarget
        let transport: any AnnexTransporting
        do {
            target = try current(route, epoch: command.epoch)
            await store.loadOnOpen(target)
            transport = try await service.shareTransport(for: route, registry: registry)
            guard try current(route, epoch: command.epoch) == target else { throw CompanionShareIssue.unavailable }
        } catch {
            // No command left the device in this call. Only a first attempt may drop its
            // checkpoint, so even an extended disconnect here can resume with fresh upload IDs.
            throw AnnexTransportError.commandNotSent
        }
        guard case .send(_, let session, _, _, _) = command.kind,
              store.conversation(for: target).sessionID == session else {
            guard recovering else { throw AnnexTransportError.commandNotSent }
            // A late recovery must never post into another chat.
            return try await transport.recoverCommandReceipt(command)
        }
        return try await store.executeShare(command, target: target, transport: transport)
    }
}
