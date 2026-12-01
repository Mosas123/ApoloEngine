# Runner-only after B10.5x overlays. No track URLs/identifiers logged.
import json
from pathlib import Path
for e in json.loads(r'''[{"file":"Sources/ApoloEngine/ApoloEngine.swift","old":"                    self.advance(to: track)\n                }\n            },\n            diagnostics: diagnosticEvents","next":"                    self.b105Trace(\"trackChangeAccepted callbackEpoch=\\(epoch)\")\n                    self.advance(to: track)\n                    self.b105Trace(\"trackChangeApplied callbackEpoch=\\(epoch)\")\n                }\n            },\n            diagnostics: diagnosticEvents"},{"file":"Sources/ApoloEngine/LibavcodecAudioHost.swift","old":"            onTrackChange(track, currentPlaybackEpoch)\n            return true","next":"            b105Trace(\"successorNotify\")\n            onTrackChange(track, currentPlaybackEpoch)\n            return true"}]'''):
    p=Path(e["file"])
    s=p.read_text()
    assert s.count(e["old"]) == 1, e["old"]
    p.write_text(s.replace(e["old"], e["next"]))
