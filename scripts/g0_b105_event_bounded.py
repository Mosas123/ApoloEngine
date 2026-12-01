# Runner-only after both prior overlays. Fail closed on selector mismatch.
import json
from pathlib import Path
edits = json.loads(r'''[{"file":"Sources/ApoloEngine/LibavcodecAudioHost.swift","old":"        let b105Initial = !started && b105PublishInitialFiniteState && !isLive","next":"        let b105FirstEnqueue = !started\n        let b105Initial = !started && b105PublishInitialFiniteState && !isLive"},{"file":"Sources/ApoloEngine/LibavcodecAudioHost.swift","old":"        renderer.enqueue(buffer)\n        if b105Initial {","next":"        if b105FirstEnqueue { b105Trace(\"firstEnqueueBegin\") }\n        renderer.enqueue(buffer)\n        if b105FirstEnqueue { b105Trace(\"firstEnqueueReturn\") }\n        if b105Initial {"},{"file":"Sources/ApoloEngine/ApoloEngine.swift","old":"                    guard accepted else { return }\n                    self.apply(state)","next":"                    guard accepted else { return }\n                    self.apply(state)\n                    self.b105Trace(\"callbackApplied callbackEpoch=\\(epoch) value=\\(state)\")"}]''')
for edit in edits:
    p = Path(edit["file"])
    s = p.read_text()
    assert s.count(edit["old"]) == 1, (p, edit["old"])
    p.write_text(s.replace(edit["old"], edit["next"]))
