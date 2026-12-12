# G5 R1 temporary runner static review

Status: source ready; execution not authorized.

## Scope

The runner exists only to provide an entrypoint for the already-isolated Swift reference and harness. It is not part of `Package.swift` and cannot be reached by ApoloEngine.

## Input boundary

- Requires exactly one command-line argument.
- Standardizes the local file URL.
- Requires a regular file.
- Accepts only 1 through 1,048,576 bytes before reading.
- Performs no URLSession, socket, HTTP, provider, media, decoder, or renderer operation.
- The harness then requires schema 2, contract 3.1, every required JSON family, and exactly 146 observations.
- The authorized JSON bytes are pinned by SHA-256: `43307ea015eb67cd2ee9b8ad323f10157b86a9aaef4df98fbda56deef5f7f514`.

## Output boundary

On success the runner emits exactly one semantic result:

`G5 R1 Swift reference: PASS (schema 2, contract 3.1, 146 observations)`

Errors throw before a PASS can be printed. The runner does not weaken tolerances, skip malformed vectors, or convert unexpected errors into success.

## Future execution boundary

The first authorized command may pass only these three source files to `swiftc`:

1. `GaplessHandoffReference.swift`
2. `GaplessHandoffVectorHarness.swift`
3. `GaplessHandoffVectorRunner.swift`

It must not invoke SwiftPM, resolve dependencies, compile `Sources`, run GitHub Actions, open a PR, or generate an IPA. The output binary belongs in a temporary directory and is not committed.

No command described here has been executed during R1 static review.
