"""Adds the measurement hook to a scratch worktree. Usage: apply-hook.py <worktree>. Idempotent."""
import pathlib, subprocess, sys
root = pathlib.Path(sys.argv[1]).resolve()
assert '/.clubhouse/scratch/' in str(root), 'scratch worktrees only'
subprocess.check_call(['git', '-C', str(root), 'checkout', '-q', '--', 'Annex/Annex'])
here = pathlib.Path(__file__).parent
app = root / 'Annex/Annex/AnnexApp.swift'
view = root / 'Annex/Annex/Companion/Views/CompanionAppRoot.swift'
live = (root / 'Annex/Annex/Companion/Adapters/CompanionLiveService.swift').read_text()

def sub(text, old, new, count=1):
    assert text.count(old) == count, (old[:80], text.count(old))
    return text.replace(old, new)

a = app.read_text()
a = sub(a, 'let testMode = ProcessInfo', 'let testMode = SyncMeasureLog.on || ProcessInfo')
a = sub(a, 'registry: testMode ? AnnexTransportRegistry()', 'registry: testMode && !SyncMeasureLog.on ? AnnexTransportRegistry()')
a = sub(a, 'AnnexTelemetry.shared.record(.appLaunch)', 'SyncMeasureLog.install()\n        AnnexTelemetry.shared.record(.appLaunch)')
app.write_text(a)

v = view.read_text()
v = sub(v, 'let testMode = ProcessInfo', 'let testMode = SyncMeasureLog.on || ProcessInfo')
v = sub(v, '                await runtime.start()\n', '                #if DEBUG\n                SyncMeasure.attach(runtime)\n                #endif\n                await runtime.start()\n')
# Never browse Bonjour: the user's real desktop advertises on this Mac's network.
v = sub(v, '        let discovery = AnnexDiscovery()\n', '        if SyncMeasureLog.on { return }\n        let discovery = AnnexDiscovery()\n')
if 'func updateNetworkPath(' in live:
    path = ('for name in ["en-measure-\\(id)"] { runtime.service.updateNetworkPath(AnnexNetworkPathSnapshot('
            'isSatisfied: true, isConstrained: false, isExpensive: false, interfaceSignature: name)) }')
else:
    path = 'SyncMeasureLog.shared.write("nopath", [:])'
v += (here / 'SyncMeasure.swift').read_text().replace('SYNC_MEASURE_PATH', path).replace('import Darwin\n', '')
v = v.replace('import SwiftUI\n', 'import SwiftUI\nimport Darwin\n', 1)
view.write_text(v)
print('hook applied', root.name, 'path-injection' if 'updateNetworkPath(' in path else 'no-path')
