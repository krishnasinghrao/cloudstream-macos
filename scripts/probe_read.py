import sys,struct,re,array,math
log,rec=sys.argv[1:3]; T=[];X=[];rate=48000
d=open(rec,'rb').read();i=0;S=[]   # S: (t_ns of first sample, samples)
while i+12<=len(d):
    t,n=struct.unpack_from('<QI',d,i);i+=12
    a=array.array('f');a.frombytes(d[i:i+4*n]);i+=4*n
    S.append((t,a))
print('REC buffers',len(S),'peak',max((max(map(abs,a)) if a else 0) for _,a in S) if S else None)
def env(t0,t1):  # 1 ms rms envelope of the beep (above) and of the low hum
    r=[]
    for t,a in S:
        if t<t0-2e7 or t>t1: continue
        for k in range(0,len(a)-47,48):
            r.append((t+k*1e9/rate,math.sqrt(sum(v*v for v in a[k:k+48])/48)))
    return r
runs={}
for l in open(log,errors='replace'):
    m=re.search(r'PROBE\|([^|]+)\|(\w+)\|(.*)',l)
    if m: runs.setdefault(m[1],{})[m[2]]=m[3].strip()
for name,r in runs.items():
    if 'frames' not in r: print(name,'INCOMPLETE',r.get('t0'));continue
    t0=int(r['t0']);F=[tuple(map(int,x.split(','))) for x in r['frames'].split()];lag=[tuple(map(int,x.split(','))) for x in r.get('lag','').split()]
    fr=[];last=None
    for t,n in F:
        if n!=last: fr.append((t,n));last=n
    if not fr: print(name,'NO FRAMES',r['info']);continue
    end=fr[-1][0];E=env(t0,end);on=[];hum=None;gaps=[];ls=None;prev=0
    for t,v in E:
        if v>0.02:
            if hum is None: hum=t
            if ls and t-ls>8e6: gaps.append((round((ls-t0)/1e6),round((t-ls)/1e6)))
            ls=t
        if v>0.25 and prev<=0.25 and (not on or t-on[-1]>2e8): on.append(t)
        prev=v
    def content(t):
        lo=[x for x in fr if x[0]<=t]
        if not lo: return None
        a=lo[-1]; return a[1]/24+min((t-a[0])/1e9,1/24)
    av=[]
    for t in on:
        c=content(t)
        if c is None: av.append((round((t-t0)/1e6),None));continue
        k=round(c*2)/2; av.append((round((t-t0)/1e6),round((c-k)*1000)))
    f0=fr[0][0];sec=[]
    big=[(round((a[0]-t0)/1e6),a[1],round((b[0]-a[0])/1e6),b[1]) for a,b in zip(fr,fr[1:]) if b[0]-a[0]>7e7 or b[1]-a[1]!=1][:10]
    for s in range(6):
        w=[x for x in fr if f0+s*1e9<=x[0]<f0+(s+1)*1e9];iv=[(b[0]-a[0])/1e6 for a,b in zip(w,w[1:])];sk=sum(max(0,b[1]-a[1]-1) for a,b in zip(w,w[1:]))
        sec.append(f"{len(w)}f max{max(iv) if iv else 0:.0f}ms skip{sk}")
    print(f"\n## {name}\n  {r['info']}\n  first frame {(f0-t0)/1e6:.0f} ms (no {fr[0][1]}), first sound {((hum or 0)-t0)/1e6 if hum else -1:.0f} ms, sound gaps {gaps[:6]}")
    print('  jumps (at ms, frame, gap ms, next frame):',big,'\n  window:',r.get('sizes'))
    print('  per second:',' | '.join(sec));print('  A/V (ms after play, picture ahead of sound in ms):',av[:12])
    print('  main thread late >30ms:',[(round((t-t0)/1e6),l) for t,l in lag if l>30][:14])
