# EMAX II: MIDI and SysEx reference

Source: E-mu's own "Emax2 MIDI and RS-422 specs" (1989, valid for software 1.0 to 2.14),
found on Peter's Mac as `Emu_Emax_II_[Config]_V.1.01/5. Other/Emax-2-MIDI-and-RS-422-Specs.pdf`
(a 40-page scan; OCR'd 2026-12-17). Cross-checked against the Ctrlr panel `emaxII.panel` in the
same folder and against Peter's EMAX II Plus over the Roland UM-ONE.

Status marks: **Verified** = tried on Peter's EMAX II (software "Emax II rev 2.14"). **Spec** = from
the E-mu document, not yet tried.

## Framing

`F0 18 02 <cmd> <data…> F7`. 18 = E-mu, 02 = EMAX/Emax2 (E-mu kept the EMAX 1 id). No device or
channel byte. The EMAX II does not answer the universal Identity Request; use `F0 18 02 08 F7`
(Request Ready) to see if it is there. Most "Execute"/"Change" commands answer with Ready
(`F0 18 02 38 F7`) when done.

"Uses current preset" applies to all voice commands: they act on the preset selected on the EMAX.
Keys in SysEx are 0–87 (MIDI note − 21). Level: 0 = primary, 1 = secondary, 2 = both.

## Read-only requests (safe)

| Send | Answer | What | Status |
|---|---|---|---|
| `F0 18 02 08 F7` | `F0 18 02 38 F7` | Ready / presence | Verified |
| `F0 18 02 02 F7` | `…32 pp tt ff sr sr sr pr pr pr <rev ASCII> F7` | current preset, master tune (16 = 0), supermode/overflow/arp clock bits, sound RAM left (21 bit), preset RAM left, software rev text | Verified ("Emax II rev 2.14") |
| `F0 18 02 01 pp nn F7` | `…31 pp nn vv F7` | preset parameter `nn` of preset `pp` (127 = current) | Verified |
| `F0 18 02 00 kk ll nn F7` | `…30 kk ll nn vv F7` | voice parameter `nn` of the voice on key `kk` | Verified |
| `F0 18 02 05 F7` / `06` | `…35 <88 bytes> F7` / `…36` | primary / secondary voice map: voice # per key, 7F = none | Verified |
| `F0 18 02 03 kk ll F7` | `…33 …` | sample info (rate, loops) | Spec |
| `F0 18 02 04 kk F7` | `…34 …` | crossfade info | Spec |

## Edits (change the EMAX's RAM; nothing is written to disk until the bank is saved)

| Send | What | Status |
|---|---|---|
| `F0 18 02 1A lo hi ll nn vv F7` | Change voice parameter `nn` to `vv` for the voices on keys lo–hi (0 57 = whole keyboard), level ll | Verified 2026-12-17: filter cutoff sweep on keys 29–41, every write answered with Ready (`F0 18 02 38 F7`), read-back matched, restored to 116. About 8 writes/s used. |
| `F0 18 02 1B pp nn vv F7` | Change preset parameter (pp 127 = current preset) | Spec |
| `F0 18 02 1E pp F7` | Change current preset | Verified 2026-12-17 (Misc Info shows the new preset) |
| `F0 18 02 10 bb F7` | Load bank bb from disk (0 floppy, 1–99 hard disk) | Spec |

The EMAX does **no range checks** on 1A/1B. Send only values inside the ranges below.

Commands that change or erase data and should not be sent casually: 0B/0C/18/19 (sample
upload, switch to 500 kbaud), 0F (bank dump), 11–17 (get voice, edit assignment, erase voice,
crossfade, create/erase/copy preset), 1C (sample info), 1D (**Erase All**), 1F/20 (shorten/lengthen
sample), 21, 22.

## Voice parameters (commands 00 / 30 / 1A)

| # | Hex | Parameter | Range |
|---|---|---|---|
| 0–4 | 00–04 | VCA Attack, Hold, Decay, Sustain, Release | 0–31 |
| 5 | 05 | LFO Rate | 1–120 |
| 6 | 06 | LFO Delay | 0–99 |
| 7 | 07 | LFO Variation | 0–15 |
| 8 | 08 | Vibrato (LFO → pitch) | 0–15 |
| 9 | 09 | Tuning | 0–31 (16 = 0) |
| 10 | 0A | Velocity → filter cutoff | 0–15 |
| 11 | 0B | Velocity → filter attack | 0–15 |
| 12 | 0C | Velocity → pan | 0–15 |
| 13 | 0D | Tremolo (LFO → level) | 0–15 |
| 14 | 0E | Velocity → level | 0–15 |
| 15 | 0F | Velocity → pitch | 0–15 |
| 16 | 10 | Velocity → attack | 0–15 |
| 17–24 | 11–18 | Realtime enables: pitch, filter, level, vibrato, filter vibrato, tremolo, attack, pan | 0/1 |
| 25 | 19 | Chorus amount | 0–20 (−8…+12 shown) |
| 28 | 1C | Original key | 0–87 |
| 30 | 1E | Output assign | 7 Main, 4 A, 5 B, 6 C |
| 31 | 1F | **Filter cutoff** | 0–120 |
| 32 | 20 | **Filter Q (resonance)** | 0–99 |
| 33 | 21 | **Filter envelope amount** | 0–100 (50 = 0) |
| 39–43 | 27–2B | **Filter env** Attack, Hold, Decay, Sustain, Release | 0–31 |
| 44 | 2C | Velocity → Q | 0–15 |
| 45 | 2D | Solo | 0/1 |
| 46 | 2E | Non-transpose | 0/1 |
| 47 | 2F | Keyboard tracking (filter) | 0–15 |
| 48 | 30 | Pan | 1–15 (8 = center) |
| 49 | 31 | LFO → pan | 0–15 |
| 50 | 32 | LFO → filter | 0–15 |
| 51 | 33 | Delay | 0–63 |
| 52 | 34 | Attenuation | 0–31 |
| 53 | 35 | Chorus on/off | 0/1 |
| 54–59 | 36–3B | Voice name chars (unused by EMAX) | 0–63 |

Example read on 2026-12-17 (preset 0 "JUST CANT", key 33 = MIDI note 54, primary): cutoff 116, Q 0, env amt 50,
filter env A0 H0 D29 S0 R6, VCA A0 H0 D29 S0 R13, LFO rate 81.

## Preset parameters (commands 01 / 31 / 1B)

| # | Parameter | Range |
|---|---|---|
| 0, 2, …, 22 | Name, 12 ASCII letters (0 = preset empty) | |
| 24–29 | Destination of left wheel, right wheel, pressure, pedal, MIDI A, MIDI B | 0 off, 1 pitch, 2 filter, 3 level, 4 vibrato, 5 filter vibrato, 6 tremolo, 7 attack, 8 pan, 9 crossfade |
| 30, 31 | Footswitch 1/2 | 0 off, 1 arp, 2 sequencer, 3 sustain, 4 release, 5 cross-switch, 6 advance preset, 7 sample |
| 32 | MIDI basic channel | 0–15 |
| 33 | Omni (1) / Poly (0) | |
| 34 | MIDI enabled (0 = no notes or wheels) | |
| 35 | Preset change out | 0/1 |
| 36 | Local control | 0/1 |
| 37 | Seq start/stop enabled | 0/1 |
| 38 | MIDI port: 1 Out, 0 Thru | |
| 39 | Preset change in | 0/1 |
| 40–45 | MIDI controller used for left wheel, right wheel, pressure, pedal, MIDI A, MIDI B | 0 off, 1–32 controller, 33 pitch wheel, 34 channel pressure |
| 46–48 | Arp tempo lo/mid/hi (16 bit, 4000–24000) | |
| 49 | Arp resolution | 0–9 |
| 50 | Arp repeats | 0–7 |
| 51 | Arp on/off | |
| 52 | Arp mode: up, down, up/down, forward, backward, random | 0–5 |
| 53 | Arp latch: off, auto, extend, memory | 0–3 |
| 54 | Cruz control | 0/1 |
| 55 | Arp glissando | 0/1 |
| 56 | Arp interval | 0–15 |
| 57 | Arp extensions | 0–15 |
| 58 | Arp velocity | 0–127 |
| 59, 60 | Arp hi key, lo key | 0–87 |
| 61 | Pitch wheel range (± semitones) | 1–4 |
| 64 | Velocity curve | 0–13 |
| 65 | Link mode | 0–3 |
| 67, 68 | Arp harmony 1, 2 | 0–15 |

Read from preset 0 on 2026-12-17: param 40–45 = 33, 2, 34, 5, 2, 8 (left wheel = pitch wheel,
pressure = channel pressure). Whether 1–32 means "CC n" or "CC n−1" is not settled: if it is
n−1, right wheel = CC1, pedal = CC4, MIDI A = CC1, MIDI B = CC7, which fits standard usage. Check by
moving the EMAX's mod wheel and watching which CC it sends.

## Sequencer

There is no SysEx for sequence content or sequencer settings. Over MIDI the EMAX II's sequencer
only takes: Song Select `F3 ss` (0–49; only when the sequencer module is active and stopped),
Start `FA`, Stop `FC`, and Timing Clock `F8` (when its clock source is MIDI). It ignores Song
Position and Continue. It sends Song Select, clock, start and stop itself.

## Other notes from the spec

- Responds to all-notes-off (CC 123–127) only in Poly mode.
- Program change is ignored if that preset is empty.
- HD bank load: PC <HD Bank key preset> then PC <bank 0–99>, or SysEx 10.
- Supermode = 16-channel multitimbral via the 16 sequencer presets.
- Controllers 0–31 are sent and received; sustain = CC64.

Preset param 17 answers without a value byte (`F0 18 02 31 pp 11 F7`); unused params may do the same.

Full dump of all presets and voices to JSON: `Scripts/emax2_dump.py` (about 4 s for one preset).

Probe script: `Scripts/emax2_sysex_probe.py` (read-only requests only).

## Exploration 2026-12-17 (beyond the spec)

- **Sample info (03)** answers: `F0 18 02 33 kk ll rate <sustain loop start/end, release loop start/end, 3×7 bits each> flags F7`. Verified.
- **Crossfade info (04)** gave no answer for key 33, 0, or with an extra level byte.
- **MMA sample dump** `F0 7E 00 03 kk ll F7` starts a real 16-bit dump: header `F0 7E 00 01 kk ll 10 <period 3 bytes> <length 3 bytes> <loop start> <loop end> <loop type> F7`, then 125-byte data packets that must be ACKed (`F0 7E 00 7F pp F7`). It cancelled itself after about 6 packets in one try, so the ACK timing needs work. Key 33's sample is 181 288 samples, about 3 minutes over MIDI. Cancel with `F0 7E 00 7D 00 F7`; the EMAX was Ready again afterwards.
- **Parameter numbers past the tables** (voice 54–127, preset 69–127) answer, but the values look like neighbouring memory, not real parameters. Values ≥ 0x80 come back with the value byte missing (e.g. preset param 17). Do not write to these.
- **The OS (emax2_os.bin, rev 2.14, NS32008 code; `objdump -m ns32k:32532`)** has the SysEx dispatch as a `casew` at file offset 0x22080 with 37 entries, commands 00–24. Unused commands 09, 0D and 0E share one handler, which matches the spec. Handlers 21 (time-out) and 22 (misc info: tune − 16, supermode bits) match the spec too. Two commands are not in the spec:
  - **23**: sets bits 0–1 of a hardware control register, calls a routine, then clears them. Probably a port or speed switch. Not tried.
  - **24 kk ll**: looks up the sample and sends an MMA dump header (`F0 7E ch 01 …`) without data. Tried; no answer, so the caller probably limits commands to 00–22.

## Sample transfer over MIDI (verified 2026-12-17)

`Scripts/emax2_sample.py info|get|put KEY [file.wav] [--sec]`:
- **get**: EMAX → 16-bit WAV. Key 46 (12 974 samples, 27 778 Hz) took 15 s, no re-sent packets.
- **put**: WAV → EMAX via MMA dump header + packets. The EMAX answers the header with WAIT, then ACK,
  and puts the sample on that key in the current preset (needs a non-empty preset and free RAM).
- Round trip verified: key 46 downloaded, uploaded to empty key 0, downloaded again: all 12 974
  samples identical.
- Speed: about 50 ms per packet of 40 samples → about 40 s per second of 31 kHz audio.

**Why earlier tries cancelled:** something else was sending to the UM-ONE at the same time (ES-9
Console's Out 8 LFO drives an MKS-7 parameter as Roland SysEx `F0 41 32 02 05 vv F7`, ~18/s, even
with the transport stopped). Normal requests survive that, but the EMAX cancels a dump as soon as a
foreign message arrives between handshakes. With the LFO depth at 0 every transfer worked. The script
checks for foreign traffic first (by switching the EMAX's MIDI port to Thru for 1.5 s, preset param
38, then back) and refuses to start if it sees any.
