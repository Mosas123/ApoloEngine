# G5 reference models

These files are deliberately outside `Tests/ApoloEngineTests` and are not part of the Swift package target.

## Gate order

1. Python remains the executable independent oracle.
2. JSON remains the language-neutral expected result set.
3. Swift is reviewed statically for one-to-one formula and lifecycle parity.
4. `GaplessHandoffVectorHarness.swift` decodes every vector family and requires the sealed observation count. It has no entrypoint and remains outside all targets.
5. `GaplessHandoffVectorRunner.swift` is the reviewed temporary entrypoint. It accepts one bounded local JSON file and has no network or package access.
6. A later, explicitly authorized gate may compile exactly reference + harness + runner.
7. Only after reference parity may an implementation be designed for production `Sources`.

The future compile command is recorded for review only and must not be run before authorization:

```sh
swiftc \
  Tests/ReferenceModels/GaplessHandoffReference.swift \
  Tests/ReferenceModels/GaplessHandoffVectorHarness.swift \
  Tests/ReferenceModels/GaplessHandoffVectorRunner.swift \
  -o /tmp/g5-reference
```

The future executable must receive the pinned vector path as its sole argument. It must not invoke `swift build` or `swift test`.

Before that future compile, the vector directory must satisfy:

```sh
sha256sum -c gapless_handoff_v3_1.sha256
```

`run_isolated_reference.sh` implements this exact boundary and fails with exit 127 before compilation when `swiftc` is unavailable.

`gapless_handoff_properties.py` adds deterministic property sweeps without replacing the sealed JSON oracle.

No file in this directory may import `ApoloEngine`, access a renderer, open media, perform network I/O, or own a production decoder.
