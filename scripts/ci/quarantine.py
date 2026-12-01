"""Quarantine registry validation shared by reporters, planners and verdict checks."""
import datetime as dt
import fnmatch
import json
import functools
import re
from pathlib import Path

# Conservative class patterns also cover new methods in these proof areas. Entries
# are always exact bundle/class/method selectors; class/wildcard entries are forbidden.
PROTECTED_CLASSES = (
    'FeedbackTriggersUITests', 'FeedbackDiagnosticsWireUITests', 'FeedbackMenuAttachmentUITests',
    'FramebriarShakeUITests', 'FramebriarShakeDiagnosticsUITests',
    'CompanionPermissionMenuUITests', 'CompanionPermissionStatusUITests',
    'CompanionGrantRequestUITests', 'QA368GrantLayoutUITests', 'CompanionAppLifetimeUITests',
    'CompanionRecoveryIntegrationUITests', 'CompanionUnicodeFocusUITests', 'CompanionComposerPasteUITests',
    '*Privacy*', '*Diagnostic*', '*Keychain*', '*Certificate*', '*Pinning*', '*Pinned*',
    '*Pairing*', '*Trust*', '*Identity*', '*DataLoss*', '*Grant*', '*Permission*', '*Recovery*', '*Persistence*', '*LocalStorage*',
    'CompanionRedesignTests', 'CompanionContentTests', 'CompanionIconStoreTests',
    'CompanionNetworkTests', 'RediscoveryTests', 'ProviderControlV2ValueTests',
    '*Telemetry*', '*Feedback*', '*ComposerPaste*', '*UnicodeFocus*', '*Reset*',
    '*Deletion*', '*Delete*', '*Forget*', '*Approval*', '*Access*',
    'FramebriarIntegrationTests', 'AdversarialTests', 'AnnexNetworkTests',
    'CompanionDispatcherSettings*',
)
PROTECTED_METHODS = ('*/CompanionDispatcherUITests/testBehaviorClearChatAndForgetEverything',
    '*/CompanionAppUpdateUITests/testSettingsWithoutUpdateShowsPlainVersionAndDestructiveForgetKeepsItsConfirmation',
    'ClubhouseTransportTests/TransportFailureModeTests/capabilityDowngradesAreRefusedAndNeverEnableCommands',
    'ClubhouseTransportTests/TransportFailureModeTests/aRefusedCapabilityReReadWithdrawsTheEarlierAuthority',
    'ClubhouseTransportTests/TransportFailureModeTests/aCapabilityReadLostInTransitKeepsTheConfirmedAuthority',
    'ClubhouseTransportTests/TransportFailureModeTests/commandsWithoutCredentialFailBeforeDispatch',
    'ClubhouseTransportTests/TransportFailureModeTests/receiptsThatDoNotProveTheOutcomeAreUnknownAndNeverResent',
    'ClubhouseTransportTests/TransportFailureModeTests/commandsOlderThanTheDesktopsRetentionAreUnknownAndNeverSent',
    'ClubhouseTransportTests/TransportFailureModeTests/failedReceiptOn5xxIsDefinitive',
    'ClubhouseTransportTests/TransportFailureModeTests/tlsClassURLErrorsStopWithTrustRequired',
    'ClubhouseTransportTests/TransportFailureModeTests/snapshotFromAnotherEpochFailsClosed',
    'ClubhouseTransportTests/TransportFailureModeTests/invalidTelemetryAcksAreIgnoredUntilAValidOneBinds',
    'ClubhouseTransportTests/TransportFailureModeTests/failedTelemetryHelloSendReconnectsAndRecordsFailure',
    'ClubhouseTransportTests/TransportFailureModeTests/anUnansweredTelemetryHelloTimesOutAfterFiveSeconds',
    'ClubhouseTransportTests/TransportFailureModeTests/nonJSONReadBodyIsMalformed',
    'ClubhouseTransportTests/TransportFailureModeTests/malformedFrameFailsClosedWithoutReconnecting',
)

DEFAULT_PATH = Path(__file__).with_name('quarantine.json')


@functools.lru_cache(maxsize=1)
def protected_source_methods():
    # Swift Testing's XML can put top-level functions under a generic suite,
    # losing the source filename. Protect those functions independent of suite.
    root = Path(__file__).resolve().parents[2]
    names = set()
    for directory in (root/'Tests', root/'Annex/AnnexTests'):
        for source in directory.rglob('*.swift'):
            if any(fnmatch.fnmatchcase(source.stem, pattern) for pattern in PROTECTED_CLASSES):
                names.update(re.findall(r'\bfunc\s+(\w+)\s*\(', source.read_text(errors='replace')))
    return names


def protected(selector):
    parts = selector.split('/')
    if len(parts) != 3:
        raise ValueError('Expected exact bundle/class/method selector: ' + selector)
    method = parts[2].lower()
    sensitive_method = any(word in method for word in ('keychain', 'certificate', 'privatekey', 'publickey',
        'pinning', 'credential', 'privacy', 'redact', 'dataloss', 'forgeteverything', 'clearchat', 'pairing', 'trustedhost'))
    return parts[2].split('(', 1)[0] in protected_source_methods() or sensitive_method or any(fnmatch.fnmatchcase(parts[1], p) for p in PROTECTED_CLASSES) or any(
        fnmatch.fnmatchcase(selector, p) for p in PROTECTED_METHODS)


def validate(registry, issue_is_open=None):
    if registry.get('schema_version') != 1 or not isinstance(registry.get('tests'), list):
        raise ValueError('Unsupported quarantine registry')
    seen = set()
    for entry in registry['tests']:
        selector = entry['selector']
        if not re.fullmatch(r'[\w.-]+/[\w.]+/\w+', selector) or any(part in ('.', '..') for part in selector.split('/')):
            raise ValueError('Quarantine must name an exact test: ' + selector)
        if protected(selector):
            raise ValueError('Protected test cannot be quarantined: ' + selector)
        if selector in seen:
            raise ValueError('Duplicate quarantine: ' + selector)
        seen.add(selector)
        if not isinstance(entry['issue'], int) or entry['issue'] <= 0 or not entry['reason'].strip():
            raise ValueError('Quarantine needs an issue and reason')
        dt.date.fromisoformat(entry['date'])
        if issue_is_open is not None and not issue_is_open(entry['issue']):
            raise ValueError('Quarantine issue must be open: ' + selector)
    return registry


def load(path=DEFAULT_PATH):
    return validate(json.loads(Path(path).read_text()))


def selectors(path=DEFAULT_PATH):
    return {entry['selector'] for entry in load(path)['tests']}
