# G5 R1 Swift reference parity review

Status: static review complete; executable Swift parity not yet authorized.

## Formula-by-formula result

| Area | Python oracle | Isolated Swift reference | Static result |
| --- | --- | --- | --- |
| Sample boundary | Checked signed `Int64` subtraction; rejects overflow and `Int64.min` overlap magnitude | `subtractingReportingOverflow`; rejects overflow and `.min` | Match |
| Gap/overlap | `max(delta, 0)` and guarded `max(-delta, 0)` | Same branch and magnitude rule | Match |
| Correlation normalization | finite `u`; `[0,1]`; finite correlation; positive epsilon; `abs` + clamp | Same guards and formula | Match |
| Fade basis | cosine/sine quarter-wave | Same `Double.pi` basis | Match |
| Discontinuity inputs | two samples per side; finite samples; finite nonnegative policy | Same guards | Match |
| Robust scale | local, non-seam first differences; median; MAD; `1.4826`; floor | Same ordering and constants | Match |
| Decision | strict `>` against value or slope threshold | Same strict comparison | Match |
| Lifecycle | nine allowed transitions; all other transitions rejected | Exhaustive switch with the same nine transitions | Match |
| Prepared ownership | ledger `1` only for preparing/ready/promoted | Same state mapping | Match |

## Static discrepancy closed

The first Swift draft rejected negative detector-policy values while the Python oracle did not state that rejection explicitly. Python and the JSON vectors now include the same rule and negative fixtures.

## Current evidence

- Independent Python/JSON oracle: `146/146` observations pass.
- Swift reference is outside `Sources`, outside `Tests/ApoloEngineTests`, and outside the SwiftPM target.
- No `ApoloEngine` import, Apple media framework, renderer, network, decoder, or production ownership exists in the Swift reference.
- No Swift parse, compilation, test run, CI workflow, PR, or IPA has been performed.

## Remaining R1 execution gate

Before R1 can close, an explicitly authorized harness must decode the same JSON and compare every Swift result and rejection against the language-neutral vectors. That future run validates syntax and runtime parity only; it still does not authorize renderer integration.

Detector thresholds remain experimental calibration inputs. Passing these vectors validates deterministic mathematics, not audible threshold quality.
