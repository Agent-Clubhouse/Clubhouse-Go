# Reviewed execution-policy UI proof

Source: cb1618a5404d6ea75dd785d721b2baf07d31e92a, rebased onto main aaee889eb (#783/#791/#801, retaining #786).

Native build and all eight policy UI cases passed, with only the strict hardware-Escape expected failure tracked in #789. The non-expected-failure assertions still require zero submits and unchanged policy on cancellation; the positive Apply probe reaches one. A retained refused draft requires another explicit Apply when the other axis changes. Reset confirmation warns about potentially broader inherited desktop defaults up to full access, only when an override is being removed.

Deinit units:20 passed. Debug binary:43 ARC-only protections, two deferred main-actor protections,31 reviewed isolated paths retained. All compilation and simulator checks used /tmp/go-slot v5.3. Package results and the unchanged coverage ratchet are recorded separately in PR790; this document claims UI/deinit proof only.

Synthetic --companion-preview data on the owned iOS26.5 simulator. The Policy apply count row exists only under the DEBUG cancellation-proof launch flag. No live host mutation or verified CLI policy activation is claimed. Historical captures without `reviewed` remain their original evidence; before image is from pre-feature2efc540a3.
