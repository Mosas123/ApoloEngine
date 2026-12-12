# G5 reference models

These files are deliberately outside `Tests/ApoloEngineTests` and are not part of the Swift package target.

## Gate order

1. Python remains the executable independent oracle.
2. JSON remains the language-neutral expected result set.
3. Swift is reviewed statically for one-to-one formula and lifecycle parity.
4. `GaplessHandoffVectorHarness.swift` decodes every vector family and requires the sealed observation count. It has no entrypoint and remains outside all targets.
5. A later, explicitly authorized gate may add a temporary entrypoint and compile the two reference files plus harness.
6. Only after reference parity may an implementation be designed for production `Sources`.

No file in this directory may import `ApoloEngine`, access a renderer, open media, perform network I/O, or own a production decoder.
