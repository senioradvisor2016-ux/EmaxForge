# EMAX II operating system rev 2.14: analysis

Source: `Emax II rev 2.14.IMG`, an 800 KB (819 200 byte) boot floppy image that Peter uploaded
2026-12-18. Its first 0x2E000 bytes are identical to `EmaxForge/Resources/emax2_os.bin` (the EMXP
`.EMX` file), so everything below about the OS holds for both.

Parser: `agent-harness/cli_anything/emaxforge/core/emax2_os_image.py`
(`PYTHONPATH=agent-harness python3 -m cli_anything.emaxforge.core.emax2_os_image <file>`).

Marks: **Code** = read from the disassembly. **Manual** = E-mu technical manual (project files).
**Guess** = an inference not yet confirmed.

## CPU and tools

- **Manual:** the CPU is a National **NS32CG16** (NS32000 family, 32-bit inside, 16-bit bus, 24-bit
  address, 20 MHz crystal). Boot EPROM: two 2764s, 16 KB, "ending just below the start of DRAM".
  An 8254 timer drives the TG (envelope update) interrupt and the sequencer/arpeggiator clock.
  The two custom LSI chips own the sound RAM; the CPU never touches sound RAM directly.
- Earlier notes in `docs/EMAX2_MIDI_SYSEX.md` call it NS32008. The instruction set is the same, but
  the board is a 32CG16.
- Disassembler: GNU binutils still has an NS32000 disassembler, but distributions leave it out.
  Build it from the Ubuntu source tarball (github/sourceware are blocked in the cloud container):
  `curl -O http://archive.ubuntu.com/ubuntu/pool/main/b/binutils/binutils_2.42.orig.tar.xz`, then
  `../configure --target=ns32k-pc532-mach --enable-obsolete --disable-gdb --disable-gdbserver --disable-sim --disable-gas --disable-ld --disable-gold --disable-gprof --disable-gprofng --disable-nls --disable-werror`
  and `make MAKEINFO=true all-binutils`. Use
  `objdump -b binary -m ns32k -D --adjust-vma=<RAM address> <part.bin>`.
  objdump shows `cxp n` as a PC-relative address; it is really entry n of the link table.
  It prints `@0x…` absolute operands in decimal digits.

## How the code is built (Code)

The code uses NS32000 **modules**: every module has a 16-byte descriptor (static base SB, link base
LB, program base PB, 0). Calls between modules go through `CXP` and the module's link table, whose
entries are either a procedure descriptor (module descriptor address in the low 16 bits, offset in
the high 16 bits) or the absolute address of a variable.

## Layout of the file and of RAM (Code)

| File offset | Size | RAM address | What |
|---|---|---|---|
| 0x00000 | 0x200 | – | Boot header: two records at 0x000 and 0x080 (0xF000, 0x12300, 0x9A00, 0x20000 …). Not fully decoded. |
| 0x00200 | 0x2C0 | 0xF000 | Resident module table: 44 descriptors. Module 0 has PB 0x8000 (outside the file, probably boot PROM or RAM start). |
| 0x00600 | 0x9A00 | 0x12300–0x1BCFF | Resident code (always in RAM): disk, SCSI and floppy, bank loading, display, keyboard, MIDI input and the SysEx parser. All modules share SB 0x1BEC8; variables live at 0x1B7xx–0x1BExx. |
| 0x0A000 | 12 × 0x3000 | 0xF300–0x122FF | 12 **overlays**. All are loaded into the same 12 KB window when a menu needs them. Each starts with the text `Emax II rev 2.14`, then its own module table (RAM 0xF310), then link tables and code. |
| 0x2E000 | – | – | Floppy only: bank area (see the last section). |

Proof of the mapping: link-table procedure descriptors point at 0xF030–0xF2A0, which is exactly
the resident table loaded at 0xF000. For every overlay, PB of its first module = 0xF300 + size of
header, table and first link table.

## The 12 overlays (Code, names from their menu texts)

| # | File | Modules | What it holds |
|---|---|---|---|
| 0 | 0x0A000 | 11 | Master/Special part 1: master tune, memory left, velocity curve, Special menu, **hidden diagnostics** |
| 1 | 0x0D000 | 5 | Sample: ADC calibration, VU/gain, rate, length, threshold, arm/force sampling |
| 2 | 0x10000 | 9 | Digital Processing part 1: splice, combine, change sample rate/pitch, transform multiply |
| 3 | 0x13000 | 11 | Preset Management: load/create/erase/copy/rename presets, save compressed, save all 16-bit |
| 4 | 0x16000 | 7 | Preset Definition part 1: copy/erase voices, edit assignment, stereo voice, crossfade |
| 5 | 0x19000 | 4 | Dynamic Processing: VCA and filter AHDSR, LFO, velocity, pan, chorus, keyboard mode, control enable |
| 6 | 0x1C000 | 10 | Sequencer: tempo, clock source, load/erase/copy/rename sequences, track status, bounce, super mode |
| 7 | 0x1F000 | 7 | Preset Definition part 2: stack presets, arpeggiator, MIDI setup, pitch bend, realtime controls |
| 8 | 0x22000 | 6 | Sound transfer over MIDI and RS-422, EMAX I bank conversion, and the SysEx command dispatcher (`casew` at 0x22080, see the SysEx doc) |
| 9 | 0x25000 | 9 | Digital Processing part 2: truncate, loops, loop mode, taper, crossfade loop, reverse, gain |
| 10 | 0x28000 | 4 | Spectrum Synth and its backups |
| 11 | 0x2B000 | 11 | Master/Special part 2: erase all, format disk, erase HD bank, copy software to/from SCSI, install disk |

Because only one overlay fits at a time, a menu change can mean a disk read. This is why the EMAX
needs its boot disk or hard disk present while you edit (Guess, but it fits the design).

## SysEx entry point in the resident code (Code)

The resident parser runs before any overlay. At RAM 0x1324E–0x13380 (file 0x154E–0x1680):

1. After `F0` it accepts only manufacturer **`18`** (E-mu) or **`7E`** (universal non-real-time).
2. For `7E`: the channel byte is skipped; sub-ID **01** (MMA Sample Dump header) becomes internal
   command 0x23 and sub-ID **03** (Sample Dump request) becomes 0x24. Other `7E` messages are ignored.
3. For `18`: the next byte must be **`02`**, then the command byte must be **≤ 0x22**; anything higher
   is dropped. This explains why `F0 18 02 24 …` got no answer on 2026-12-17: 23 and 24 are not
   E-mu commands but the internal numbers of the two MMA dump messages.
4. A length table at RAM 0x13455 (file 0x1755) gives how many bytes follow the command, `F7`
   included. If the byte at that position is not `F7` the message is dropped.
5. Command **08** (Request Ready) is answered right there; all others go on to overlay 8.
   The Ready answer is built at RAM 0x13362: `F0 18 02 38 F7`.

Length table (bytes after `<cmd>`, `F7` included):

| cmd | 00 | 01 | 02 | 03 | 04 | 05 | 06 | 07 | 08 | 09 | 0A | 0B | 0C | 0D | 0E | 0F | 10 | 11 | 12 |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| len | 4 | 3 | 1 | 3 | 2 | 1 | 1 | 3 | 1 | 1 | 3 | 8 | 3 | 1 | 1 | 1 | 2 | 8 | 8 |

| cmd | 13 | 14 | 15 | 16 | 17 | 18 | 19 | 1A | 1B | 1C | 1D | 1E | 1F | 20 | 21 | 22 | (23) | (24) |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| len | 4 | 5 | 2 | 2 | 3 | 8 | 3 | 6 | 4 | 17 | 1 | 2 | 6 | 6 | 2 | 3 | 17 | 3 |

Use it as a checker in EMAX II Remote: a message with the wrong length is dropped without an error.
For example `04` (crossfade info) takes exactly one data byte, which matches the earlier finding
that it never answered with an extra level byte.

## Hidden diagnostics menu (Code, not tried)

Overlay 0 holds a code-protected menu "Emax2Diagnostics – Enter Code:". The entered number (0–9999)
is compared with **3629**. The menu offers: Bank RAM test, G-RAM test, RS-422 test, write/verify
floppy, verify floppy, panel test, "Adjust Features" and HD diagnostics (select drive, read only,
read/reassign, write/read/reassign, error correction, result, media defects). How the code prompt
is reached from the panel is not traced yet. Some of these tests write to disk: try them only with a
spare disk image.

## Other texts worth knowing

- Resident error texts match the SCSI/disk layer: "Not EMAX2 drive", "Macintosh Disk!", "SyQuest",
  "CD-ROM", "Bad Cluster Remapped", "Drive Directory Full", "Bank Locked!", "Category Exists".
  EmaxForge can map these to causes when a disk image does not boot.
- "Different Software Rev!" is shown when a bank or overlay carries another version text, so the
  16-byte `Emax II rev 2.14` header at the top of each overlay is checked.
- Credits and leftovers: "Designed by S&M." (overlay 11), "Gconvert error: Tell Dave R." (resident).

## The rest of the floppy (Code + Guess)

- 0x2E000: starts `AD 81 28 82 29 82 …` and holds "Untitled": a bank header (the same AD byte as a bank
  on hard disk). Guess: an empty bank that is part of every boot floppy.
- 0x35000: a 1 KB block with the drive names ("Floppy Drive", "Untitled Drive" × 7).
- 0xB8000–0xC7FFF: bank data, including copies of two overlays (older builds of Digital Processing
  and Master, different SB values), sequencer data and 16-bit sample data. Guess: a RAM image saved
  with the bank.

EMXP builds its `.EMX` from the floppy like this: 0x00000–0x2DFFF as is, the 0x35000 block at
0x2E000, zeros, then 0xB8000–0xC7FFF at 0x31000 (total 0x41000 bytes).

## Round 2: what happens to a SysEx command inside the EMAX (Code)

### Overlay load on every command after panel use
After the resident parser has a complete message (any command except 08), it calls the overlay
loader (RAM 0x176B9, table at 0x1764C, entry 18 = overlay 8) and then the dispatcher `casew` at RAM
0xF380 in overlay 8. The loader (0x17735) does nothing if overlay 8 is already in the window.
Otherwise it fetches 12 KB:
- boot from hard disk: opens the OS on the SCSI boot drive and reads 0x3000 bytes at
  `0x7000 + n*0x3000` (RAM 0x18BF8);
- boot from floppy: reads 24 sectors from the floppy at `56 + n*24`, so the boot floppy must stay in;
- a third mode copies from RAM at 0x4A000 + n*0x3000 (overlays cached in RAM; when that is used is
  not traced).
Then it checks the 16-byte `Emax II rev 2.14` header ("Different Software Rev!" if not).
So the first SysEx command after someone used a panel menu costs one disk read. Further commands
are cheap while overlay 8 stays. Pressing a menu button on the EMAX loads that menu's overlay again.

### MIDI input buffer: 128 bytes, overflow = All Notes Off
- The receive interrupt (RAM 0x12D7B) reads the 6850 status at 0xA8028. A byte with a framing,
  overrun or parity error is thrown away without a trace.
- Good bytes go into a 128-byte ring (RAM 0x133B5, write index 0x133B3, read index 0x133B4).
  The main loop empties it; SysEx is parsed there, not in the interrupt.
- When the ring fills up (write index catches the read index) it calls RAM 0x16374, which sends
  **All Notes Off on all 16 channels**. The ring then looks empty, so the 128 queued bytes are lost.
- 128 bytes is about 41 ms of a full MIDI stream. Anything that keeps the main loop busy longer
  (overlay disk read, a 1A edit over many keys, bank loading) while notes, clock and SysEx keep
  arriving drops notes and can cut sound. This is a likely cause of the "no sound" episodes seen
  while turning filter/ADSR knobs during playback.

**Measured on Peter's EMAX II (rev 2.14, ZuluSCSI boot disk, UM-ONE), 2026-12-18:**
- Read request (`01 7F 00`) with overlay 8 loaded: 6–8 ms to the answer. First request after
  pressing DYNAMIC PROC on the panel: 85–94 ms (the overlay read from disk).
- Held note + read request + 200 × `FE` + Ready request, right after DYNAMIC PROC: the read was
  answered, the Ready request was lost and the held note stopped early (All Notes Off). The same
  test with overlay 8 already loaded: both answered, the note held.
- EMAX II Remote 1.6.10 therefore sends Misc Info (`02`) before the first edit after 1 s without
  SysEx and waits for its answer, and refuses any E-mu SysEx outside the OS's tables.

### Handlers (overlay 8, RAM addresses)
| cmd | Handler | What the code does |
|---|---|---|
| 00 | 0xF3CE | answers `30 kk ll nn vv`; looks up the field through the voice table at 0xFA73[nn]; 9 (tuning) and 33 (filter env amount) are special-cased |
| 01 | 0xF441 | answers `31 pp nn vv`; pp 127 = current preset; preset table at 0xFAAF[nn] |
| 02 | 0xF46E | answers `32 …`; free sample RAM capped at 2^21−1 |
| 05/06 | 0xF577/0xF581 | answers `35/36` + 88 voice numbers |
| 08 | 0xF9E1 | Ready `F0 18 02 38 F7` (all write commands end here too) |
| 09, 0D, 0E | 0xF9D7 | nothing |
| 1A | 0xF6CD | for every key lo..hi (unsigned, inclusive): level ≠1 → primary voice, level ≠0 → secondary voice; writes the field; then Ready |
| 1B | 0xF740 | pp 127 = current; an empty preset is skipped but still answers Ready |
| 1E | 0xF7C3 | change preset, Ready |
| 21 | 0xF80B | handshake time-out = n × 166 700 + 7 loop counts |
| 22 | 0xF81F | writes master tune (byte − 16) and the supermode/overflow/arp-clock bits: the write form of 02 |

**No range checks anywhere:** the key (index into an 88-byte map), the parameter number (index into
a 60-entry voice table or an 80-entry preset table) and the preset number (index into the preset
pointer table) are used as they come. Out-of-range numbers read or write neighbouring memory.
Values are masked to the field width, so a too-large value wraps instead of spilling over.

### Field widths (bits) from the tables
Voice (0xFA73): 0–4: 5 · 5, 6: 7 · 7, 8: 4 · 9: special (stored −16, 5 bit signed) · 10–16: 4 ·
17–24: 1 · 25: 7 · **26, 27: no field (descriptor 0)** · 28: 7 · 29, 30: 4 · 31, 32: 7 · 33: special
(stored −50, full byte) · 34: 7 · **35–38: no field** · 39–44: 5 · 45, 46: 1 · 47–50: 4 · 51: 6 ·
52: 5 · 53: 1 · 54–59: 6 (not in the spec).
Preset (0xFAAF): even 0–22: 7 (name characters), odd 1–23: no field · 24–32: 4 · 33–39: 1 ·
40–45: 6 · 46: 2 · 47, 48: 7 · 49: 4 · 50: 3 · 51: 1 · 52: 3 · 53: 2 · 54, 55: 1 · 56, 57: 4 ·
58–60: 7 · 61: 3 · 64: 4 · 65: 2 · 67, 68: 4 · 73: 4 · 77: 3 · 78: 5 · 62, 63, 66, 69–72, 74–76, 79: no field.

Every parameter EMAX II Remote 1.6.9 sends fits these widths and its key range is 0–87, so none of
the missing checks is hit today.

## Open questions

- The boot header fields at 0x000/0x080 beyond the addresses and sizes above.
- Where in the 24-bit address space the LSI chips, the display and the UARTs sit. Absolute addresses
  that recur in the resident code are 0xDF0002, 0xCF0000, 0xEF0000, 0xAE8000, 0x8E8xxx and 0x1F800x,
  but these need checking against the chip-select PAL in the schematics.
- How the code reaches the diagnostics prompt.
