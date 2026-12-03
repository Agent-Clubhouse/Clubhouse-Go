import Foundation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

/// Contract-only rollout. No production route, inbox entry, transfer or preparation is enabled here.
nonisolated enum CompanionReceivedArtifactRollout { static let enabled = false }

nonisolated struct CompanionReceivedArtifact: Identifiable, Sendable, Equatable {
    let id: String
    let name: String
    let size: Int64
    let reportedType: String
    let state: String
    let expiresAt: Int64
    let previewAvailable: Bool
    let previewUnavailableReason: String?
    var previewStatus: String {
        if previewUnavailableReason == "preview_staging_limit" { return "Too large to preview" }
        return previewAvailable ? "Preview available" : "Prepare this on the desktop to preview"
    }
}

nonisolated struct CompanionReceivedArtifactInbox: Sendable {
    static let maximumDisplayed = 200
    let artifacts: [CompanionReceivedArtifact]
    let limited: Bool
    init(json: AnnexJSON, capabilityAvailable: Bool) throws {
        guard capabilityAvailable else { throw AnnexTransportError.unsupportedCapability("receivedArtifacts") }
        guard json["version"]?.integer == 1, case .array(let values)? = json["artifacts"] else { throw AnnexTransportError.malformedResponse }
        var artifacts: [CompanionReceivedArtifact] = [], ids = Set<String>()
        for value in values.prefix(Self.maximumDisplayed) {
            guard let id = value["id"]?.string, UUID(uuidString: id) != nil, ids.insert(id.lowercased()).inserted,
                  let name = value["name"]?.string, !name.isEmpty, name.utf8.count <= 4096,
                  let size = value["size"]?.integer, size >= 0,
                  let type = value["reportedType"]?.string, type.utf8.count <= 128,
                  let state = value["state"]?.string, state.utf8.count <= 128,
                  let expires = value["expiresAt"]?.integer, expires >= 0,
                  case .bool(let available)? = value["previewAvailable"] else { throw AnnexTransportError.malformedResponse }
            artifacts.append(.init(id: id, name: name, size: size, reportedType: type, state: state, expiresAt: expires,
                                   previewAvailable: available, previewUnavailableReason: value["previewUnavailableReason"]?.string))
        }
        self.artifacts = artifacts; limited = values.count > Self.maximumDisplayed
    }
}

nonisolated struct CompanionReceivedArtifactPreview: Sendable {
    let content: CompanionContent
    let reportedType: String
    let typeMismatch: Bool
    let unavailableReason: String?
    init(json: AnnexJSON, capabilityAvailable: Bool, zipCapabilityAvailable: Bool, zipCaps: AnnexZIPListingCaps? = nil) throws {
        guard capabilityAvailable else { throw AnnexTransportError.unsupportedCapability("receivedArtifacts") }
        guard let kind = json["kind"]?.string, let name = json["name"]?.string,
              let size64 = json["size"]?.integer, size64 >= 0, let size = Int(exactly: size64),
              let reported = json["reportedType"]?.string else { throw AnnexTransportError.malformedResponse }
        let tooLarge = json["tooLarge"].boolValue, partial = json["truncated"].boolValue
        let encoded = json["base64"]?.string
        guard (encoded?.utf8.count ?? 0) <= 12 * 1024 * 1024 else { throw AnnexTransportError.responseTooLarge }
        let bytes = encoded.flatMap { Data(base64Encoded: $0) }
        guard encoded == nil || bytes != nil, (bytes?.count ?? 0) <= CompanionContent.maximumPreviewBytes,
              (json["text"]?.string?.utf8.count ?? 0) <= 512 * 1024,
              !(tooLarge && (bytes != nil || json["text"] != nil)) else { throw AnnexTransportError.malformedResponse }
        var content = CompanionContent(kind: kind, name: name, mimeType: json["mimeType"]?.string, size: size,
                                       bytes: bytes, text: json["text"]?.string, truncated: partial, tooLarge: tooLarge)
        switch kind {
        case "zip": content.zipListing = try CompanionZIPListing(json: json, capabilityAvailable: zipCapabilityAvailable, advertisedCaps: zipCaps)
        case "image", "pdf":
            guard bytes == nil || (!partial && bytes?.count == size) else { throw AnnexTransportError.malformedResponse }
        case "text": guard bytes == nil else { throw AnnexTransportError.malformedResponse }
        default:
            // Unknown kinds and reported types never select a renderer or promote a payload.
            content = .init(kind: "other", name: name, size: size, tooLarge: tooLarge)
        }
        content.permitsScriptedHTML = false
        self.content = content; reportedType = reported
        typeMismatch = json["typeMismatch"].boolValue; unavailableReason = json["previewUnavailableReason"]?.string
    }
}

nonisolated enum CompanionReceivedArtifactFailure: String, Sendable {
    case notReady, unavailable, authorization, busy, unsafeStage, zipUnavailable, other
    init(status: Int, json: AnnexJSON) {
        switch (status, json["error"]?.string) {
        case (409, "artifact_not_ready"): self = .notReady
        case (404, "artifact_unavailable"): self = .unavailable
        case (403, "client_certificate_required"), (403, "authorization_revoked"): self = .authorization
        case (429, "preview_busy"): self = .busy
        case (503, "content_unavailable"): self = .unsafeStage
        case (422, "zip_preview_unavailable"): self = .zipUnavailable
        default: self = .other
        }
    }
    var message: String {
        switch self {
        case .notReady: "Prepare this on the desktop to preview"
        case .unavailable: "This received file is no longer available."
        case .authorization: "This desktop no longer authorizes this preview."
        case .busy: "The desktop is busy preparing previews. Try again later."
        case .unsafeStage: "The verified preview cannot be read safely. Open it on your desktop."
        case .zipUnavailable: "This archive cannot be listed safely. Open it on your desktop."
        case .other: "This file cannot be previewed. Open it on your desktop."
        }
    }
}
