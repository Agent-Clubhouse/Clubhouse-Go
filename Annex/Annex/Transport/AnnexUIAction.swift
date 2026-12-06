import Foundation

/// Content-free user intent. These values are a stable telemetry vocabulary, never accessibility IDs,
/// screen titles, target IDs, provider/model names, or user-entered text.
nonisolated public struct AnnexUIAction: Codable, Equatable, Sendable {
    public enum Screen: String, Codable, CaseIterable, Sendable {
        case home, dispatcher, needsYou, agents, search, project, conversation
        case agentDetails, agentSettings, newAgent, projectInfo, wakeAgent, review, archive, changes
        case settings, desktopSettings, desktopUpdate, dispatcherSettings, providerSettings, planLimits, helperPresets
        case feedback, feedbackPrompt, feedbackEnrollment, connectionDiagnostics, diagnosticsExport, telemetryDestination
        case welcome, demo, pairing, terminal, content
    }

    public enum Control: String, Codable, CaseIterable, Sendable {
        case homeTab, dispatcherTab, needsYouTab, searchTab, messageDispatcher
        case openSettings, openAgent, openAgentDetails, openAgentSettings
        case newAgent, wakeAgent, wakeAndResume, startNewSession, sleepAgent, refreshSleepState
        case openAgentTerminal, openProjectTerminal, restartTerminal, copyTerminalOutput, toggleTerminalKeyboard
        case terminalEscape, terminalTab, terminalControl, terminalUp, terminalDown, terminalLeft, terminalRight
        case terminalInterrupt, terminalSymbol, pasteTerminalInput, openDemo
        case close, back, cancel, done, save, confirm, submit
        case send, steer, queue, interrupt, removeQueued
        case approve, decline, allowOnce, allowAlways, deny
        case openFeedback
        case pinProject, unpinProject, markProjectInactive, markProjectActive, openProjectInfo, dismissFinished, clearFinished
        case retry, reconnect, refresh, copy, share, forgetDesktop, revokeSession, checkForUpdates, restartForUpdate, cancelUpdate
        case checkProviderResult, saveProvider
        case selectDesktop, selectProject, selectProvider, selectModel, selectRuntime, selectAccess, selectColor
        case selectContextWindow, resetContextWindow, selectAutoSleep, selectBehavior
        case selectEffort, toggleModelSelection, renameDispatcher, selectPersonality, savePersonality, revertPersonality
        case clearDispatcherChat, forgetDispatcherMemory
        case resetAllHelperPresets, resetProviderPresets, resetHelperPreset, toggleHelperFallback
        case toggleDispatcher, renameAgent, selectEmoji, toggleHelpers
        case expandHelpers, expandQuietAgents, expandSleepingAgents, expandFinishedAgents
        case connectDesktop, scanPairingCode, enterPairingAddress, trustDesktop, pairDesktop
        case inspectDesktop, toggleRememberDesktop, renamePhone
        case clearFeedback, sendHeldFeedback, clearHeldFeedback
        case toggleShakeFeedback, toggleShakeScreenshot, toggleScreenshotFeedback
        case selectDiagnosticCapture, openDiagnosticExport, clearDiagnostics, saveTelemetryDestination, toggleCollectorExport, removeTelemetryDestination
        case openLink
    }

    public let screen: Screen
    public let control: Control

    public init(screen: Screen, control: Control) {
        self.screen = screen
        self.control = control
    }
}
