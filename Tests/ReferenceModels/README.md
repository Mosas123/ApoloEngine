# G5 reference models

These files are deliberately outside `Tests/ApoloEngineTests` and are not part of the Swift package target.

## Gate order

1. Python remains the executable independent oracle.
2. JSON remains the language-neutral expected result set.
3. Swift is reviewed statically for one-to-one formula and lifecycle parity.
4. A later, explicitly authorized gate may connect the Swift reference model to the vectors and compile it.
5. Only after reference parity may an implementation be designed for production `Sources`.

No file in this directory may import `ApoloEngine`, access a renderer, open media, perform network I/O, or own a production decoder.
