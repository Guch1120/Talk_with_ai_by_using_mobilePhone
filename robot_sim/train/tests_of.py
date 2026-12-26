"""Every request that is used for testing. Training examples never use one of them."""
import os, re
import planner as pl
def requests():
    out = {t[1] for t in pl.tasks().values()}
    out |= set(re.findall(r'request: "([^"]+)"', open(os.path.join(pl.HERE, "followup.swift"), encoding="utf-8").read()))
    return out
