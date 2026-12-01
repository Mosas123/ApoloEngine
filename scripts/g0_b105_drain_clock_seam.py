# Runner-only. Apply after #244 overlays. Strict selectors; no production sources committed.
import json
from pathlib import Path
for e in json.loads(r'''[{"file":"Sources/ApoloEngine/ApoloEngine.swift","old":"publishInitialFiniteState = isRemote(track.url)","next":"publishInitialFiniteState = isRemote(track.url) || B105DrainClockSeam.shared.publishLocal"},{"file":"Sources/ApoloEngine/LibavcodecAudioHost.swift","old":"            let clock = self.synchronizer.currentTime().seconds\n            let remaining = self.timelineEnd - clock\n            guard self.wantsToPlay else {","next":"            let actualClock = self.synchronizer.currentTime().seconds\n            let injected = B105DrainClockSeam.shared.sample(actualClock)\n            let clock = injected.value\n            self.b105Trace(\"drainSeam mode=\\(injected.mode) count=\\(injected.count) actual=\\(actualClock) clock=\\(clock) end=\\(self.timelineEnd)\")\n            let remaining = self.timelineEnd - clock\n            guard self.wantsToPlay else {"}]'''):
    p=Path(e["file"]); s=p.read_text()
    assert s.count(e["old"])==1, (p,e["old"])
    p.write_text(s.replace(e["old"],e["next"]))
p=Path("Sources/ApoloEngine/LibavcodecAudioHost.swift")
p.write_text(p.read_text()+r'''
// Runner-only clock read seam; never alters the actual synchronizer time.
final class B105DrainClockSeam: @unchecked Sendable {
    static let shared = B105DrainClockSeam()
    private let lock = NSLock()
    private var mode = "Control"
    private var reads = 0
    func configure(_ value: String) {
        lock.lock(); defer { lock.unlock() }
        mode = value; reads = 0
    }
    var publishLocal: Bool {
        lock.lock(); defer { lock.unlock() }
        return mode != "Control"
    }
    func sample(_ actual: Double) -> (value: Double, mode: String, count: Int) {
        lock.lock(); defer { lock.unlock() }
        reads += 1
        var value = actual
        switch mode {
        case "StallRecover": if reads <= 2 { value = 0 }
        case "StallStop": value = 0
        case "NaN": value = .nan
        case "PosInf": value = .infinity
        case "NegInf": value = -.infinity
        default: break
        }
        return (value, mode, reads)
    }
}
''')
