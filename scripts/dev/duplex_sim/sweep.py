import sys
import sim
from sim import *
from concurrent.futures import ProcessPoolExecutor
def job(a):
    k,v,seed,hold=a; sim.rng=np.random.default_rng(seed); r,m,EV=sim.make(**v); sim.EV=EV
    N=score(sim.new(r,m,hold=hold)[0],EV); O=score(sim.legacy(r,m)[0],EV) if hold==130 else (0,0,0)
    return k,hold,len(EV),N,O
if __name__=="__main__":
    SC2=dict(SC); SC2["volume +20dB mid,echo"]=dict(jump=20); SC2["taps+user -48"]=dict(taps=True,user=-48)
    J=[(k,v,s,h) for k,v in SC2.items() for s in (11,12,13,14) for h in (90,130,180)]
    with ProcessPoolExecutor(8) as ex: R=list(ex.map(job,J))
    print(f"{'4 seeds, 80 s each':28s} old           |new high(90)     medium(130)    low(180)   hit%/false/ms")
    for k in SC2:
        line=f"{k:28s}"
        def f(L): 
            n=sum(x[0] for x in L); h=sum(x[1][0] for x in L); l=[x[1][2] for x in L if x[1][0]]
            return f" {100*h/n if n else 0:4.0f}/{sum(x[1][1] for x in L):3d}/{np.median(l) if l else 0:5.0f}"
        line+=f([(r[2],r[4]) for r in R if r[0]==k and r[1]==130])+" |"
        for h in (90,130,180): line+=f([(r[2],r[3]) for r in R if r[0]==k and r[1]==h])
        print(line)
