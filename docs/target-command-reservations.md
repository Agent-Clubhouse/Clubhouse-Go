# Target command reservation audit (#822)

`pendingCommands` is a read-only Set projection of `pendingCommandOwners`. There is one UUID lease per target. Admission refuses an occupied target or a shut-down Store. `releaseCommand` removes membership only when its UUID is still current. Direct Set mutations no longer compile.

Host/chat removal retires that target's lease; shutdown retires all leases. These are the only unconditional removals. A replacement call always receives a new UUID. Approval completion additionally checks its attempt, retirement generation, epoch, session and exact submitting payload.

The following covers every former `pendingCommands.insert`, `.remove` and defer site in `CompanionStore`:

| Site | Admission and release | Continuation checks |
| --- | --- | --- |
| Wake without a message | Local lease, matching defer | Own lease before follow-up history or error handling |
| Submit/send/retry | Local lease, matching defer | Own lease after uploads/sends and before receipt/error state; retired uploads cannot cache IDs, renew or issue another upload/send |
| Sleep | Local lease, matching defer | Own lease before retiring confirmation, starting refresh or handling native refusal |
| Cancel | Local lease, matching defer | Own lease before native error state |
| Approval answers | Attempt UUID is also the shared lease; matching defer | Full submitting presentation and both ownership records before success/catch mutation |
| Model/effort/Access controls | Local lease, matching defer | Own lease before refusal/resync/follow-up reads |
| Question answers | Local lease, matching defer | Own lease and full submitting presentation before success/catch mutation |
| Dispatcher chat action claim | Claim UUID owns the lease; confirmation releases only that UUID | Retired claims cannot release a fresh command or invoke Cancel/Sleep |
| Dispatcher new-chat claim | Claim UUID owns the lease; confirmation releases only that UUID | Retired claims cannot enter reset admission |
| Dispatcher recovery reset | New local lease, matching defer | Own lease before result/stale/error state. The separate host reset flag remains set until this call ends; it blocks replacement reset admission and has one remover |
| Settings mutation wrappers | Existing settings reservation UUID also owns the shared lease | Existing kind-specific matching release is preserved; shared release separately checks the same UUID |
| Remove queued message | Local lease, matching defer | Own lease before queue/result/error state and follow-up history |
| Removal / shutdown | Explicit retirement, no native callback owns this action | Removes leases synchronously; later callbacks cannot release replacement membership |

Regression tests hold an old Cancel or Send, retire/restore its host, hold approval B, then finish the old command. B remains pending, C returns Not sent/command-in-flight without another service call, and B resolves normally. Shutdown tests cover both commands and success/refusal, retain closed drafts and prevent new sends. Existing approval, question, cross-entry settings, recovery, attachment and queue tests remain in the full proof.
