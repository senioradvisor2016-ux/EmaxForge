#!/usr/bin/env python3
"""Read every preset and voice parameter from an EMAX II over MIDI into JSON (docs/EMAX2_MIDI_SYSEX.md).
Only read requests, plus 1E to step through presets; the original preset is selected again at the end.
Usage: python3 emax2_dump.py  -> writes emax_dump.json in the current folder."""
import mido,time,json
i=mido.open_input('UM-ONE'); o=mido.open_output('UM-ONE')
def ask(*d,wait=0.4):
    while i.poll(): pass
    o.send(mido.Message('sysex',data=[0x18,2,*d])); end=time.time()+wait
    while time.time()<end:
        m=i.poll()
        if m and m.type=='sysex' and m.data[2]!=0x38: return list(m.data)
        time.sleep(0.002)
misc=ask(2); cur=misc[3]
out={'software':bytes(misc[12:]).decode(errors='replace'),'presets':{}}
t=time.time()
for p in range(100):
    r=ask(1,p,0)
    if not r or r[5]==0: continue
    params={}
    for n in range(69):
        r=ask(1,p,n); params[n]=r[5] if r and len(r)>5 else None
    name=''.join(chr(params[n] or 32) for n in range(0,24,2))
    out['presets'][p]={'name':name,'params':params}
print('presets',{p:v['name'] for p,v in out['presets'].items()}, round(time.time()-t,1),'s')
# voices: switch current preset with 1E, then restore
for p,v in out['presets'].items():
    o.send(mido.Message('sysex',data=[0x18,2,0x1E,p])); time.sleep(0.3)
    m2=ask(2)
    if m2[3]!=p: v['voices_error']='preset switch failed'; continue
    vs={}
    for lvl,cmd in ((0,5),(1,6)):
        vm=ask(cmd,wait=1.5)[3:]
        rng={}
        for k,vn in enumerate(vm):
            if vn!=0x7F: rng.setdefault(vn,[k,k])[1]=k
        for vn,(lo,hi) in rng.items():
            vs[f"{'pri' if lvl==0 else 'sec'}{vn}"]={'keys':[lo,hi],'params':{n:(lambda r:r[6] if r and len(r)>6 else None)(ask(0,lo,lvl,n)) for n in range(60)}}
    v['voices']=vs
o.send(mido.Message('sysex',data=[0x18,2,0x1E,cur])); time.sleep(0.3)
print('back on preset',ask(2)[3],'total',round(time.time()-t,1),'s')
json.dump(out,open('emax_dump.json','w'),indent=1)
