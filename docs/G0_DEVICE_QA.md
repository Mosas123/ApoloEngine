# G0 — physical iPhone baseline QA (diagnostic only)

Use the existing #29 logging bridge, with the additional resource snapshots from this PR.
This is a plan, not a measured baseline or an authorization to change Apollo's dependency.
No media or private logs in GitHub; one integrated QA beta only after explicit approval.

## Measurement contract

- resource.snapshot v=1 records monotonic uptime, cumulative whole-process user/system CPU microseconds, current resident bytes (Mach basic info), peak lifetime resident bytes (Darwin getrusage), and coarse thermal state. Unavailable counters are explicitly unavailable. No polling, render instrumentation, or new file writer.
- CPU interval estimate = 100 × delta(userCPUUs + systemCPUUs) / (1000 × delta uptimeMs), only for nonoverlapping endpoints in the same uninterrupted process; may exceed 100% on multiple cores. Includes Apollo, OS work attributed to this process, and logging. Does not isolate engine CPU. RSS is not allocations, phys_footprint or proof of a leak; peak is since process start, not per track.
- Lifecycle action labels and epoch retained; stop.return is method return, not proof of worker release; seek.return is method return with same load epoch, not first correct PCM or completion of asynchronous seek. state.playing is not first audible sample. Intent route may still be old route. Do not pair overlapping actions or infer missing endpoints; do not silently discard timeouts.
- Sampling is on lifecycle actions/state callbacks, only with diagnostic handler; no periodic background sampling, no battery estimate from thermal state. Cost of logging/measurement itself remains unmeasured. Compare equivalent baseline vs instrumented run; record app build, engine/dependency SHA, actual route, OS, iPhone model, output route, network, DSP settings, brightness/charging/thermal conditions in a private note. Fixed legal/test sources and same conditions.
- Log rotation can truncate; export after each block rather than assuming full 20-cycle trace. Sanitize legacy log lines before sharing; export technical counters/epochs only, no signed URLs/tokens/titles or account data.

## One integrated session

1. Start clean process, record idle conditions; run native local AAC/M4A and local FLAC, remote FLAC, remote Ogg/Opus, ICY radio if available; confirm real route via diagnostic evidence. Existing library/source only where authorized; never upload Dolby kit media.
2. For one native and one FFmpeg finite source, collect 20 sequential complete load/playing/stop cycles each (no overlaps for latency baseline). Same media and settle interval each cycle. Record 20 samples per supported action, p50/p95 nearest-rank, max, failures and censored cases; no p95 with one sample. Record current RSS before/after each cycle, settled next-load snapshot, cumulative peak, CPU interval; no requirement to allocate exact same bytes. Stop.return is not actual asynchronous teardown.
3. In separate playback blocks: play 60s then pause, 20 nonoverlapping seek requests/returns and 20 Next intents/playing transitions when source and queue permit; distinguish return vs first buffer vs audible time; preserve failed/missing endpoints. Listen for silence, skips, early EOF, gapless clicks; no sample-exact claim. Record end-to-end first audible separately as human observation, not instrumented timing.
4. Exercise route change (headphones if available), background/foreground, manual pause, interruption if practical, native HLS with timed metadata OFF, ICY/radio, and one natural end-to-next. Preserve manual intent; report any surprise auto-resume, no forced unsafe testing. Atmos physical route only when compatible hardware and permitted material available; no certification from listening alone.
5. Capture battery level/thermal start/end, charging, time and brightness as coarse observations only; comparable energy/allocations require suitable profiler/device metrics. Missing resource readings are blockers, not zero. Stop if overheating or playback instability. No public fixture redistribution or unneeded repeat builds.

## Acceptance and next action

Simulator compile/test only validates instrumentation. Verify on actual iPhone in a separately authorized integrated beta using current Apollo base and exact engine/dependency pins, verify diagnostic opt-in and rollback. Existing beta #857 lacks resource counters and Apollo #82 targets old main; do not merge or reuse blindly. No A1/A2, security fix, seek/DSP or HLS change. G0 remains open; physical resource and acoustic gates, old field failures, rights and release remain separate. Do not promote diagnostic candidate to production.
