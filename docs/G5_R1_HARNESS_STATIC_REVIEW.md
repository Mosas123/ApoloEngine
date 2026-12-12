# G5 R1 vector harness static review

Status: candidate accepted for version control; not compiled or executed.

## Isolation

- Location: `Tests/ReferenceModels`, outside the declared SwiftPM test target.
- No `@main` and no top-level execution.
- Imports only Foundation.
- Does not import ApoloEngine, AVFoundation, CoreMedia, AudioToolbox, or ApoloFFmpeg.
- Does not access network, files by path, renderer, decoder, queue, or production ownership.
- Accepts already-provided `Data`; a future temporary runner will own file loading.

## Schema lock

The JSON document must declare all of the following:

- `schemaVersion == 2`
- `contractVersion == 3.1`
- `expectedObservationCount == 146`

Unknown/missing required fields fail JSON decoding. A valid subset cannot silently pass because the final observation count must match the sealed document count.

## Covered families

1. Valid sample boundaries.
2. Rejected sample arithmetic.
3. Valid correlation weights.
4. Rejected correlation inputs.
5. Valid discontinuity measurements.
6. Rejected discontinuity inputs.
7. G4 invalidation expectations.
8. Prepared-resource ownership ledger.
9. Valid lifecycle transitions.
10. Forbidden lifecycle transitions.

## Static safety checks

- Boundary expected values compare exactly as `Int64`.
- Floating results use vector-provided absolute tolerance only; no relative tolerance hides near-zero errors.
- Rejection fixtures pass only for `G5ReferenceError`; unrelated errors propagate.
- Ownership states must be unique and cover every `G5PreparedState` case.
- Invalidation cannot simultaneously preserve and invalidate a successor.
- Preserving events cannot change a successor guard.
- Same-item seek must invalidate the boundary plan and preserve the successor.

## Remaining executable gate

The first authorized Swift run should compile only:

1. `GaplessHandoffReference.swift`
2. `GaplessHandoffVectorHarness.swift`
3. A temporary runner that loads the sealed JSON

It must not resolve `Package.swift`, build ApoloEngine, fetch ApoloFFmpeg, touch `Sources`, or create an IPA. Expected output is one report containing schema 2, contract 3.1, and 146 observations.
