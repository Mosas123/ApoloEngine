# G5 isolated reference lab activation plan

Status: reviewed draft only. The file lives at `ci-drafts/g5-reference-lab.yml` and is not an active GitHub workflow.

## Why it is inactive

GitHub requires a `workflow_dispatch` workflow to exist on the default branch before it can be run manually. Keeping the candidate under `ci-drafts/` allows full review without creating an Actions entry or triggering any workflow.

## Security and scope

- Trigger: `workflow_dispatch` only.
- Runner: pinned `macos-15` GA label.
- Repository permission: `contents: read` only.
- Checkout action: `actions/checkout` v4.4.0 pinned to full commit `11d5960a326750d5838078e36cf38b85af677262`.
- Checkout credentials are not persisted.
- Checkout ref is hard-coded to `g5/transition-contract-v31-draft`.
- Operator must supply the exact lowercase 40-character branch HEAD SHA.
- Timeout: 10 minutes.
- No cache, artifact upload, secrets, package resolution, SwiftPM, Xcode build, ApoloFFmpeg, Sources, engine tests, or IPA tooling.
- The sealed vector SHA-256 is checked twice before Swift execution.
- The final step proves the checkout has no tracked or untracked mutation.

## Activation gate

Activation is a separate, explicit change:

1. Copy the reviewed bytes to `.github/workflows/g5-reference-lab.yml` on the default branch.
2. Use a commit message containing `[skip ci]` so existing `push`/`pull_request` workflows do not compile the package merely because the manual lane was installed.
3. Confirm no automatic run was created.
4. Manually dispatch `G5 Reference Lab (Manual Only)` with the exact current HEAD SHA of `g5/transition-contract-v31-draft`.
5. Do not wait in-session; the user may report when the run finishes.

The activation commit must not contain any other repository change. If branch protection prevents the isolated installation without required ordinary checks, stop rather than weakening protection or compiling ApoloEngine.

## Acceptance result

The only successful laboratory result is:

`G5 R1 Swift reference: PASS (schema 2, contract 3.1, 146 observations)`

Any other output, changed checkout, checksum mismatch, missing compiler, or nonzero exit leaves R1 open.
