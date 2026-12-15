from pathlib import Path
import shutil,sys
root=Path(sys.argv[1]).resolve()
here=Path(__file__).resolve().parent
shutil.copyfile(here/'CompanionKeyboardAXDiagnosticTests.swift',root/'Annex/AnnexTests/CompanionKeyboardAXDiagnosticTests.swift')
base=root/'Annex/Annex/Companion/Views'
p=base/'CompanionConversationBuildProbe.swift';s=p.read_text()
if 'static var recordFooterAvailableHeight:' not in s:
 s=s.replace('    static var tracePendingDecisions', '    static var recordFooterAvailableHeight: ((CompanionTarget, Double) -> Void)?\n    static var tracePendingDecisions')
if 'static var keyboardAXFreezeBanner' not in s:
 s=s.replace('    static var tracePendingDecisions', '    static var keyboardAXFreezeBanner = false\n    static var tracePendingDecisions')
p.write_text(s)
patches=[
 ('CompanionConversationGrantRequests.swift','let _ = CompanionConversationBuildProbe.recordChrome?(.grantFooter, target)','footer'),
 ('CompanionConversationPendingDecisions.swift','let _ = CompanionConversationBuildProbe.recordChrome?(.pendingDecisions, target)','pending'),
 ('CompanionContentView.swift','let _ = CompanionConversationBuildProbe.recordContentPreviews?(target)','previews'),
 ('CompanionConversationView.swift','let _ = CompanionConversationBuildProbe.record?(.body, target)','conversation'),
 ('CompanionConversationView.swift','let _ = CompanionConversationBuildProbe.record?(.timeline, target)','timeline'),
]
for file,anchor,kind in patches:
 p=base/file;s=p.read_text()
 assert anchor in s,(file,anchor)
 receipt=f'''{anchor}
        let _ = target.hostID.hasPrefix("keyboard-") ? print("KEYBOARD_AX_BODY t=\\(ProcessInfo.processInfo.systemUptime) surface={kind} host=\\(target.hostID) store=\\(ObjectIdentifier(store))") : ()
        let _ = target.hostID.hasPrefix("keyboard-") ? Self._printChanges() : ()'''
 if kind=='footer' and 'recordFooterAvailableHeight?(target' not in s:
  receipt+='\n        let _ = CompanionConversationBuildProbe.recordFooterAvailableHeight?(target, Double(maximumHeight))'
 if kind=='pending':
  receipt+='\n        let _ = target.hostID.hasPrefix("keyboard-") ? print("KEYBOARD_AX_PENDING_INPUT max=\\(maximumHeight) compact=\\(compactHeight)") : ()'
 s=s.replace(anchor,receipt,1);p.write_text(s)
print('Prepared read-only AX body/focus diagnostics',root)

p=base/'CompanionConversationView.swift';s=p.read_text()
if '.companionLayoutProbe("companion-transcript-end")' not in s:
 s=s.replace('.id("latest")', '.id("latest")\n                .companionLayoutProbe("companion-transcript-end")', 1)
 p.write_text(s)

p=base/'CompanionConversationView.swift';s=p.read_text()
anchor='dynamicTypeSize.isAccessibilitySize && keyboardVisible'
assert anchor in s
s=s.replace(anchor, anchor+' && !CompanionConversationBuildProbe.keyboardAXFreezeBanner', 1)
p.write_text(s)
