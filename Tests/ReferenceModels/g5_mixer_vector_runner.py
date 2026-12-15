"""Validate R5 gain/mix/channel-mapper golden vectors."""
import json, sys
from pathlib import Path
sys.path.insert(0, str(Path(__file__).parent))
import g5_mixer_reference as r

def main():
    v=json.loads((Path(__file__).parent.parent/'ReferenceVectors'/'gapless_mixer_r5_v1.json').read_text())
    for c in v['gain_curve']:
        a,b=r.normalized_gains(c['u'],c['rho'])
        assert abs(a-c['a'])<1e-5 and abs(b-c['b'])<1e-5, c
    for c in v['mixes']:
        out,g=r.mix(c['a'],c['b'],c['u'],c['rho'],polarity_b=c['sign'])
        assert len(out)==len(c['out'])
        for x,y in zip(out,c['out']): assert abs(x-y)<1e-6,(x,y)
        assert abs(g[0]-c['g'][0])<1e-5 and abs(g[1]-c['g'][1])<1e-5
    for c in v['channel_maps']:
        out=r.channel_map(c['in'],c['from'],c['to'])
        assert len(out)==len(c['out']) and all(abs(x-y)<1e-9 for x,y in zip(out,c['out'])),(out,c['out'])
    print(f"G5 R5 golden mixer vectors: PASS ({len(v['gain_curve']) + len(v['mixes']) + len(v['channel_maps'])} cases)")
if __name__=='__main__': main()
