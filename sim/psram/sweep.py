# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Eivind Bøhler
import subprocess,sys
corners={'slow':(2.69,1.04),'fast':(1.16,0.27)}
for half,name in ((4069,'122.88 MHz (3x SC-55)'),(5086,'98.304 MHz (2x LA)'),(6104,'81.92 MHz (2x SC-55)')):
    T=2*half/1000.0
    print(f"== {name}, period {T:.3f} ns; P = pass in BOTH corners, s/f = only slow/fast, . = fail")
    steps=[round(i*0.25,3) for i in range(int(T/0.25)+1)]
    print("   cap ns: "+" ".join(f"{c:4.1f}"[-4:] for c in steps[::2]))
    for L in (1,2,3):
        row=""
        for c in steps:
            ok={}
            for k,(do,di) in corners.items():
                r=subprocess.run([f"./obj_sw_{half}_{L}/Vtb","+quick",f"+cap={c}",f"+dout={do}",f"+din={di}","+taclk=5.5","+tkoh=1.5"],capture_output=True,text=True)
                ok[k]="ALL PASS" in r.stdout
            row+= "P" if all(ok.values()) else ("s" if ok['slow'] else ("f" if ok['fast'] else "."))
        print(f"   RD_LAT={L}: {row}")
