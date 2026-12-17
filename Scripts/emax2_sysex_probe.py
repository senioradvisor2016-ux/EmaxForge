#!/usr/bin/env python3
"""Read-only probe of an E-mu EMAX II over MIDI (see docs/EMAX2_MIDI_SYSEX.md).

Sends only "Request to send" SysEx (00, 01, 02, 05, 06, 08); nothing on the EMAX changes.
Usage: python3 emax2_sysex_probe.py [port-substring]   (default UM-ONE)
"""
import sys, time
import mido

PORT = sys.argv[1] if len(sys.argv) > 1 else "UM-ONE"
VOICE = {0: "VCA attack", 1: "VCA hold", 2: "VCA decay", 3: "VCA sustain", 4: "VCA release",
         5: "LFO rate", 6: "LFO delay", 7: "LFO variation", 8: "Vibrato", 9: "Tuning",
         31: "Filter cutoff", 32: "Filter Q", 33: "Filter env amount", 39: "VCF attack",
         40: "VCF hold", 41: "VCF decay", 42: "VCF sustain", 43: "VCF release",
         47: "Kbd tracking", 48: "Pan", 50: "LFO to filter", 52: "Attenuation"}

inp = mido.open_input(next(n for n in mido.get_input_names() if PORT in n))
out = mido.open_output(next(n for n in mido.get_output_names() if PORT in n))

def ask(*data, wait=0.5):
    while inp.poll():
        pass
    out.send(mido.Message("sysex", data=[0x18, 0x02, *data]))
    end = time.time() + wait
    while time.time() < end:
        m = inp.poll()
        if m and m.type == "sysex" and m.data[:2] == (0x18, 0x02):
            return list(m.data)
        time.sleep(0.003)
    return None

if ask(0x08) is None:
    sys.exit("No answer to Request Ready: check cables and that the EMAX is on.")
misc = ask(0x02)
print("Software:", bytes(misc[12:]).decode(errors="replace"), " current preset:", misc[3])
name = "".join(chr(ask(0x01, 127, p)[5]) for p in range(0, 24, 2))
print("Preset name:", name)
vmap = ask(0x05, wait=1.5)[3:]
keys = [k for k, v in enumerate(vmap) if v != 0x7F]
if keys:
    k = keys[0]
    print(f"Voice on key {k} (MIDI note {k + 21}), primary:")
    for p, label in VOICE.items():
        r = ask(0x00, k, 0, p)
        print(f"  {p:2d} {label:18s} {r[6] if r else '-'}")
