import mido, sys
m = mido.MidiFile(sys.argv[1], clip=True); off = float(sys.argv[3]) if len(sys.argv) > 3 else 500.0
t = 0.0; out = open(sys.argv[2], 'w')
for msg in m:
    t += msg.time
    if msg.is_meta: continue
    b = msg.bin()
    out.write(f"{off + t*1000:.3f} " + ' '.join(f'{x:02x}' for x in b) + '\n')
print(m.length)
