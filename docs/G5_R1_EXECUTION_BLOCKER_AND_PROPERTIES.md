# G5 R1 execution blocker and property evidence

## Isolated Swift attempt

The sealed JSON checksum passed. The execution environment then returned `swiftc: command not found` with exit 127 before any Swift source was compiled.

Follow-up discovery found no `swift`, `swiftc`, `xcrun`, or SourceKit frontend in the available system paths. Therefore:

- No Swift syntax/runtime result exists yet.
- No partial executable was produced.
- The temporary directory was removed by its trap.
- The ordinary repository workflow was not used because it would resolve/build the package instead of preserving the three-file isolation boundary.

This is an infrastructure blocker, not a code PASS or code failure.

## Reproducible fail-closed runner

`Tests/ReferenceModels/run_isolated_reference.sh`:

1. Locates the pinned local vector.
2. Verifies SHA-256 before compiler discovery.
3. Exits 127 without compiling if `swiftc` is missing.
4. Compiles exactly reference + harness + runner into `mktemp` when available.
5. Deletes the temporary directory on exit.
6. Never calls SwiftPM, GitHub Actions, ApoloEngine, Sources, dependencies, or IPA tooling.

The shell source passes `bash -n` static validation.

## Additional deterministic evidence

The independent property sweep completed **41,274/41,274 checks** in addition to the sealed **146/146 vector observations**.

Coverage includes:

- Signed sample boundaries across negative and positive positions.
- Mutual exclusion of gap and overlap.
- 10,201 progress/correlation pairs.
- Correlated-energy normalization and mirrored gain symmetry.
- 100 continuous seams and 100 injected value clicks.
- Deterministic detector repeatability.
- Exhaustive 8 × 8 lifecycle classification.
- Terminal-state and prepared-ledger invariants.

These properties increase mathematical confidence but do not replace the pending Swift execution gate.
