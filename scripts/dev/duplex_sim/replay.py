"""Replay a device recording (GET /api/duplex/tape) through the barge-in detector.
Usage: replay.py WORKDIR tape.wav      left = mic after AEC, right = playback"""
import sys
import sim
from sim import *
sim.EV=[(0.)]
r,x=wavfile.read(sys.argv[2]); assert r==SR and x.ndim==2
x=x.astype(np.float32)/32768; mic,ref=x[:,0].copy(),x[:,1].copy()
sim.EV=list(np.arange(0,len(mic)/SR,1.))   # no ground truth: never feed back "false alarm"
print("mic dB %.1f  playback dB %.1f"%(20*np.log10(rms(mic)),20*np.log10(rms(ref))))
for h in (90,130,180):
    t,leak=sim.new(ref,mic,hold=h); print(f"new hold={h}: {[round(float(a),2) for a,_ in t]}  leak {leak:.1f} dB")
print("old:",[round(float(a),2) for a,_ in sim.legacy(ref,mic)[0]])
