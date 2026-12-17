#!/usr/bin/env python3
"""Move samples between an E-mu EMAX II and the Mac over MIDI (MMA Sample Dump Standard).

  python3 emax2_sample.py info KEY [--sec]           header of the sample on KEY (0-87 = MIDI note-21)
  python3 emax2_sample.py get  KEY out.wav [--sec]   EMAX -> WAV (16-bit mono)
  python3 emax2_sample.py put  KEY in.wav  [--sec]   WAV -> EMAX (adds a sample on KEY in the current preset; RAM only)

Options: --port NAME (default UM-ONE), --timeout S (EMAX handshake timeout, sent with SysEx 21).

Nothing else may send to the EMAX's MIDI In during a transfer: any other message makes the EMAX
cancel (see docs/EMAX2_MIDI_SYSEX.md). The script checks for that first and stops if it sees it.
About 50 ms per 40 samples over MIDI, so one second of 31 kHz audio takes about 40 s.
"""
import argparse, struct, sys, time, wave
import mido


class Emax:
    def __init__(self, port, ch=0):
        self.inp = mido.open_input(next(n for n in mido.get_input_names() if port in n))
        self.out = mido.open_output(next(n for n in mido.get_output_names() if port in n))
        self.ch = ch

    def drain(self):
        while self.inp.poll() is not None:
            pass

    def send(self, *data):
        self.out.send(mido.Message("sysex", data=list(data)))

    def recv(self, timeout):
        end = time.time() + timeout
        while time.time() < end:
            m = self.inp.poll()
            if m is not None and m.type == "sysex":
                return list(m.data)
            if m is None:
                time.sleep(0.0005)
        return None

    def ready(self):
        self.drain()
        self.send(0x18, 0x02, 0x08)
        return self.recv(0.5) == [0x18, 0x02, 0x38]

    def foreign_traffic(self, seconds=1.5):
        """Put the EMAX's MIDI port in Thru for a moment and count what else arrives at its MIDI In."""
        self.send(0x18, 0x02, 0x01, 0x7F, 0x26)
        r = self.recv(0.5)
        was = r[5] if r and len(r) > 5 else 1
        self.send(0x18, 0x02, 0x1B, 0x7F, 0x26, 0)
        time.sleep(0.2); self.drain()
        seen = []
        end = time.time() + seconds
        while time.time() < end:
            m = self.inp.poll()
            if m is None:
                time.sleep(0.001)
            elif not (m.type == "sysex" and m.data[:2] == (0x18, 0x02)):
                seen.append(m)
        self.send(0x18, 0x02, 0x1B, 0x7F, 0x26, was)
        time.sleep(0.2); self.drain()
        return seen

    def set_timeout(self, s):
        self.send(0x18, 0x02, 0x21, s)
        self.recv(0.5)

    def ack(self, n):  self.send(0x7E, self.ch, 0x7F, n)
    def nak(self, n):  self.send(0x7E, self.ch, 0x7E, n)
    def cancel(self, n=0): self.send(0x7E, self.ch, 0x7D, n)


def u21(b):
    return b[0] | b[1] << 7 | b[2] << 14


def b21(v):
    return [v & 0x7F, (v >> 7) & 0x7F, (v >> 14) & 0x7F]


def header(e, key, lvl):
    e.drain()
    e.send(0x7E, e.ch, 0x03, key, lvl)
    h = e.recv(7)
    if not h or h[2] != 0x01:
        raise SystemExit(f"No dump header for key {key} (empty voice?): {h}")
    return dict(bits=h[5], period=u21(h[6:9]), length=u21(h[9:12]),
                loop_start=u21(h[12:15]), loop_end=u21(h[15:18]), loop_type=h[18])


def cmd_info(e, a):
    h = header(e, a.key, a.lvl)
    e.cancel()
    print(f"key {a.key} {'sec' if a.lvl else 'pri'}: {h['length']} samples, {round(1e9 / h['period'])} Hz, "
          f"{h['bits']} bits, loop {h['loop_start']}-{h['loop_end']}, {h['length'] / 40 * 0.05:.0f} s to transfer")


def cmd_get(e, a):
    h = header(e, a.key, a.lvl)
    rate = round(1e9 / h["period"])
    words, expect, retries = [], 0, 0
    total = -(-h["length"] // 40)
    e.ack(0)
    t0 = time.time()
    while len(words) < h["length"]:
        d = e.recv(3)
        if d is None:
            raise SystemExit(f"EMAX stopped answering after {len(words)} samples")
        if d[2] == 0x7D:
            raise SystemExit(f"EMAX cancelled at packet {d[3]} after {len(words)} samples "
                             "(something else is sending to its MIDI In?)")
        if d[2] == 0x7C:
            continue
        if d[2] != 0x02:
            continue
        pkt, data, chk = d[3], d[4:124], d[124] if len(d) > 124 else None
        x = 0
        for b in d[:124]:
            x ^= b
        if len(d) != 125 or x != chk or pkt != expect % 128:
            retries += 1
            e.nak(pkt)
            continue
        for j in range(0, 120, 3):
            w = data[j] << 9 | data[j + 1] << 2 | data[j + 2] >> 5
            words.append(w - 0x8000)
        e.ack(pkt)
        expect += 1
        if expect % 50 == 0 or expect == total:
            el = time.time() - t0
            print(f"\r{expect}/{total} packets, {el:.0f} s, {el / expect * (total - expect):.0f} s left",
                  end="", flush=True)
    words = words[: h["length"]]
    with wave.open(a.file, "wb") as w:
        w.setnchannels(1); w.setsampwidth(2); w.setframerate(rate)
        w.writeframes(struct.pack(f"<{len(words)}h", *words))
    print(f"\nSaved {a.file}: {len(words)} samples at {rate} Hz, loop {h['loop_start']}-{h['loop_end']}, "
          f"{retries} re-sent packets")


def cmd_put(e, a):
    with wave.open(a.file, "rb") as w:
        if w.getsampwidth() != 2:
            raise SystemExit("Need a 16-bit WAV")
        ch, rate, n = w.getnchannels(), w.getframerate(), w.getnframes()
        raw = struct.unpack(f"<{n * ch}h", w.readframes(n))
    mono = [sum(raw[i:i + ch]) // ch for i in range(0, len(raw), ch)]
    if mono[:2] != [0, 0]:                      # EMAX wants 2 leading and 40 trailing zeros
        mono = [0, 0] + mono
    if any(mono[-40:]):
        mono = mono + [0] * 40
    n = len(mono)
    period = round(1e9 / rate)
    e.drain()
    e.send(0x7E, e.ch, 0x01, a.key, a.lvl, 16, *b21(period), *b21(n), *b21(0), *b21(n - 1), 0x7F)
    while True:                                 # EMAX sends WAIT while deciding (can take 10 s+)
        d = e.recv(20)
        if d is None:
            raise SystemExit("No answer to the dump header")
        if d[2] == 0x7C:
            continue
        if d[2] == 0x7D:
            raise SystemExit("EMAX refused: not enough memory, or the current preset is empty")
        if d[2] == 0x7F:
            break
    total = -(-n // 40)
    t0 = time.time()
    for p in range(total):
        chunk = mono[p * 40:(p + 1) * 40] + [0] * 40
        body = []
        for s in chunk[:40]:
            u = (s + 0x8000) & 0xFFFF
            body += [u >> 9, (u >> 2) & 0x7F, (u & 3) << 5]
        msg = [0x7E, e.ch, 0x02, p % 128] + body
        x = 0
        for b in msg:
            x ^= b
        for attempt in range(6):
            e.send(*msg, x & 0x7F)
            d = e.recv(5)
            while d is not None and d[2] == 0x7C:
                d = e.recv(15)
            if d is None:
                raise SystemExit(f"No answer to packet {p}")
            if d[2] == 0x7F:
                break
            if d[2] == 0x7D:
                raise SystemExit(f"EMAX cancelled at packet {p}")
        else:
            raise SystemExit(f"Packet {p} refused 6 times")
        if (p + 1) % 50 == 0 or p + 1 == total:
            el = time.time() - t0
            print(f"\r{p + 1}/{total} packets, {el:.0f} s", end="", flush=True)
    print(f"\nSent {a.file} to key {a.key}: {n} samples at {rate} Hz (the EMAX rounds to its nearest rate)")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("cmd", choices=["info", "get", "put"])
    ap.add_argument("key", type=int)
    ap.add_argument("file", nargs="?")
    ap.add_argument("--sec", dest="lvl", action="store_const", const=1, default=0)
    ap.add_argument("--port", default="UM-ONE")
    ap.add_argument("--timeout", type=int, default=2)
    ap.add_argument("--force", action="store_true", help="transfer even if other MIDI traffic is seen")
    a = ap.parse_args()
    e = Emax(a.port)
    if not e.ready():
        sys.exit("The EMAX does not answer (Request Ready). Check cables and power.")
    if a.cmd != "info":
        other = e.foreign_traffic()
        if other and not a.force:
            print(f"Something else is sending to the EMAX's MIDI In ({len(other)} messages in 1.5 s, e.g. "
                  f"{other[0].hex() if other[0].type == 'sysex' else other[0]}). Stop it and try again, "
                  "or add --force.")
            sys.exit(2)
        e.set_timeout(a.timeout)
    {"info": cmd_info, "get": cmd_get, "put": cmd_put}[a.cmd](e, a)


if __name__ == "__main__":
    main()
