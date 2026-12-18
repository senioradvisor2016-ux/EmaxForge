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

## Open questions

- The boot header fields at 0x000/0x080 beyond the addresses and sizes above.
- Where in the 24-bit address space the LSI chips, the display and the UARTs sit. Absolute addresses
  that recur in the resident code are 0xDF0002, 0xCF0000, 0xEF0000, 0xAE8000, 0x8E8xxx and 0x1F800x,
  but these need checking against the chip-select PAL in the schematics.
- How the code reaches the diagnostics prompt.
