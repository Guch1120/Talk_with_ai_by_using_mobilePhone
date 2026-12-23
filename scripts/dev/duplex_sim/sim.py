import numpy as np, subprocess, sys, onnxruntime as ort
from scipy.io import wavfile
from scipy.signal import fftconvolve
S=sys.argv[1]; SR=16000; H=256
def load(n):
    r,x=wavfile.read(f"{S}/audio/{n}"); assert r==SR; return x.astype(np.float32)/32768
def rms(x): return np.sqrt((x**2).mean()+1e-20)
def active_rms(x):
    f=x[:len(x)//320*320].reshape(-1,320); e=np.sqrt((f**2).mean(1)); return e[e>e.max()*.1].mean()
def setdb(x,db): return x/active_rms(x)*10**(db/20)
so=ort.SessionOptions(); so.intra_op_num_threads=1
sess=ort.InferenceSession(f"{S}/audio/silero.onnx",so)
class Silero:
    def __init__(s): s.st=np.zeros((2,1,128),np.float32); s.ctx=np.zeros(64,np.float32); s.b=np.zeros(0,np.float32)
    def __call__(s,x,g):
        s.b=np.concatenate([s.b,np.tanh(x*g)]); o=[]
        while len(s.b)>=512:
            c=s.b[:512]; s.b=s.b[512:]
            p,s.st=sess.run(None,{"input":np.concatenate([s.ctx,c])[None].astype(np.float32),"state":s.st,"sr":np.array(SR,np.int64)})
            s.ctx=c[-64:]; o.append(float(p[0,0]))
        return o
rng=np.random.default_rng(1)
def rir(rt=.35,n=6400,delay=640):
    h=rng.standard_normal(n)*np.exp(-6.9*np.arange(n)/SR/rt); h[0]=3; h/=np.sqrt((h**2).sum()); return np.concatenate([np.zeros(delay),h])
def make(dur=80,resid=-35,user=None,taps=False,jump=0,noise=-75,rt=.35,reflv=-20,wob=1):
    ref=np.concatenate([load("silero_en.wav"),load("jfk.wav"),load("ko.wav")]); ref=setdb(ref,reflv)
    ref=np.tile(ref,int(np.ceil(dur*SR/len(ref))))[:dur*SR]
    drive=np.tanh(ref*4)/4*.6+ref*.4                       # loudspeaker nonlinearity
    e=fftconvolve(drive,rir(rt))[:len(ref)]; e*=10**(resid/20)
    t=np.arange(len(e))/SR
    e*=10**(wob*(3*np.sin(2*np.pi*t/3.1)+2*np.sin(2*np.pi*t/.7))/20)  # AEC convergence wobble
    if jump: e[len(e)//2:]*=10**(jump/20)
    mic=e+rng.standard_normal(len(e))*10**(noise/20)
    ev=[]
    if user is not None:
        u=load("ja.wav"); u=setdb(u,user); i=0
        for s in np.arange(6,dur-4,6.5):
            off=int([0.35,2.0,3.5,5.0][i%4]*SR); seg=u[off:off+int(1.6*SR)].copy(); i+=1
            k=np.argmax(np.abs(seg)>np.abs(seg).max()*.15); a=int(s*SR); mic[a:a+len(seg)-k]+=seg[k:]; ev.append(s)
    if taps:
        for s in np.arange(3,dur-1,.23):
            a=int((s+rng.uniform(-.05,.05))*SR); n=400; c=rng.standard_normal(n)*np.exp(-np.arange(n)/60); mic[a:a+n]+=c*10**(rng.uniform(-42,-32)/20)
    return ref.astype(np.float32),mic.astype(np.float32),ev
def new(ref,mic,ref_user=-48.,hold=130,thr=.48,gain=None,aec=True):
    p=subprocess.Popen([f"{S}/sim/detsim"]+([] if aec else ["--no-aec"]),stdin=subprocess.PIPE,stdout=subprocess.PIPE)
    sil=Silero(); probs=[0.]*8; trig=[]; mute=-1; g=gain or min(16,.05/10**(ref_user/20)); n=len(mic)//H; leak=0; pmax=0
    for i in range(n):
        t=i*H/SR
        p.stdin.write(b"\0"+mic[i*H:i*H+H].tobytes()+ref[i*H:i*H+H].tobytes()); p.stdin.flush()
        o=np.frombuffer(p.stdout.read((2*H+5)*4),np.float32); probs=(probs+sil(o[:H],g))[-14:]  # 64ms hop + 256ms window + hold
        leak=o[2*H+3]
        if t<mute: continue
        if o[2*H]>=hold and max(probs[:-2])>=thr and t>.7:
            trig.append((t,o[2*H+2])); mute=t+2.2; p.stdin.write(b"\2")
            if not any(a-.1<=t<=a+2 for a in EV): p.stdin.write(b"\1")
    p.stdin.close(); p.wait(); return trig,leak
def legacy(ref,mic,ref_user=-48.4,thr=.48):
    sil=Silero(); probs=[]; nf=-70.; ef=-58.; env=-120.; hold=0; trig=[]; mute=-1; p=0; B=160; pend=[]
    for i in range(len(mic)//B):
        t=i*B/SR; m=mic[i*B:i*B+B]; r=ref[i*B:i*B+B]; db=20*np.log10(rms(m)); rd=20*np.log10(rms(r))
        env=(rd if rd>=env else env*.88+rd*.12) if rd>-60 else env*.85-18
        pend.append(m)
        if len(pend)*B>=4096:
            c=np.concatenate(pend); x=c[:4096]; pend=[c[4096:]] if len(c)>4096 else []; pend=[q for k in pend for q in [k]]
            gn=min(3.5,max(1,.12/rms(x))); q=sil(x,gn); p=max(q) if q else p
        ce=max(nf,min(-24,db))
        if t<.4: ef=max(ef,ce); continue
        if db<ef+8.5: ef=max(nf,ef*.9+ce*.1)
        boost=max(0,min(14,(env+42)*.5)); th=max(-58,ref_user-7,ef+8.5+boost,ef+max(8.5+boost,(ref_user-ef)*.45))
        if t<mute: continue
        if db>=th and p>=thr:
            hold+=10
            if hold>=160: trig.append((t,0)); mute=t+2.2; hold=0
        else: hold=max(0,hold-15)
    return trig,ef
def score(tr,ev):
    hit=0; lat=[]; used=set()
    for a in ev:
        k=[t for t,_ in tr if a-.1<=t<=a+1.8]
        if k: hit+=1; lat.append(k[0]-a); used.add(k[0])
    return hit,len(tr)-len(used),(np.median(lat)*1000 if lat else float('nan'))
SC={"echo only":{}, "user -48":dict(user=-48), "user -54":dict(user=-54), "louder TTS, user -48":dict(user=-48,reflv=-14), "poor AEC -28,user -48":dict(user=-48,resid=-28),
"volume +10dB mid,echo":dict(jump=10), "volume +10dB,user -44":dict(jump=10,user=-44),"taps while AI talks":dict(taps=True),"noisy room -58,user -46":dict(noise=-58,user=-46),"noisy room, echo":dict(noise=-58),"reverberant .8s echo":dict(rt=.8),"reverberant,user -48":dict(rt=.8,user=-48),
"NO hw AEC, echo":dict(resid=-14,wob=0),"NO hw AEC, user -48":dict(resid=-14,wob=0,user=-48)}
if __name__=="__main__":
    print(f"{'scenario':28s} {'old hit/false/ms':>22s} {'new hit/false/ms':>22s}")
    for k,v in SC.items():
        r,m,EV=make(**v); a=legacy(r,m); b=new(r,m); A=score(a[0],EV); B=score(b[0],EV); n=len(EV)
        print(f"{k:28s} {A[0]:3d}/{n:<3d}{A[1]:4d} {A[2]:7.0f}   {B[0]:3d}/{n:<3d}{B[1]:4d} {B[2]:7.0f}  leak {b[1]:.1f}",flush=True)
