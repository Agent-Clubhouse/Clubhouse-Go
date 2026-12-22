import SwiftUI

// The call screen's voice indicator (#1024, Cosmic since #1044). Replaces the call screen's avatar ring.
// Visual only: reads the call, never changes it, never answers approvals, uploads nothing. The palette comes
// from the LOCAL cached Dispatcher picture or the agent colour; no picture leaves the phone.

struct CompanionVoiceIndicatorView: View {
    @Bindable var voice: CompanionVoiceController
    let agent: CompanionAgent?
    let name: String

    var body: some View {
        CompanionCosmicV2View(voice: voice, agent: agent, name: name)
    }
}
