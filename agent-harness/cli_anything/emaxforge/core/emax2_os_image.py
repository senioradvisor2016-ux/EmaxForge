"""Parse the EMAX II operating system (rev 2.14) as stored on a boot floppy or in an EMXP .EMX file.

The layout below was worked out from "Emax II rev 2.14.IMG" (an 800 KB floppy image) and checked
against EmaxForge/Resources/emax2_os.bin (the EMXP .EMX file), whose first 0x2E000 bytes are
identical to the floppy. See docs/EMAX2_OS_ANALYSIS.md for the reasoning and the open questions.

The CPU is a National Semiconductor NS32000-family processor. Code is organised in NS32000
"modules": each module has a 16-byte descriptor (static base SB, link base LB, program base PB,
reserved) in a module table that must sit in the first 64 KB of the address space, and every
external call goes through CXP and the module's link table.

File layout (offsets in the image file):

    0x00000  boot header (two records, 0x000 and 0x080; values below)
    0x00200  resident module table, 44 descriptors -> RAM 0xF000
    0x00600  resident code, 0x9A00 bytes             -> RAM 0x12300
    0x0A000  overlay 0 \
    0x0D000  overlay 1  |  12 overlays, 0x3000 bytes each, all loaded into the
    ...                 |  same RAM window 0xF300-0x122FF when the user enters a menu
    0x2B000  overlay 11/
    0x2E000  rest of the disk: bank data (floppy only)

Each overlay starts with the 16-byte text "Emax II rev 2.14", then its own module table
(RAM 0xF310), then link tables and code.
"""

from __future__ import annotations

import re
import struct
from dataclasses import dataclass, field
from typing import List, Optional

HEADER_TEXT = b"Emax II rev "

RESIDENT_TABLE_FILE = 0x200
RESIDENT_TABLE_RAM = 0xF000
RESIDENT_CODE_FILE = 0x600
RESIDENT_CODE_RAM = 0x12300
RESIDENT_CODE_SIZE = 0x9A00          # header word at 0x20

OVERLAY_FIRST_FILE = 0xA000
OVERLAY_SIZE = 0x3000
OVERLAY_COUNT = 12
OVERLAY_RAM = 0xF300                 # overlay window 0xF300-0x122FF

# SysEx receive parser in the resident code (found by disassembly, rev 2.14 only).
SYSEX_READY_SENDER_RAM = 0x13362     # sends F0 18 02 38 F7
SYSEX_LENGTH_TABLE_RAM = 0x13455     # bytes that follow <cmd>, F7 included, for cmd 0x00-0x24
SYSEX_COMMAND_COUNT = 0x25


@dataclass
class Module:
    index: int
    descriptor_ram: int   # where the descriptor lives in RAM (what CXP descriptors point at)
    sb: int
    lb: int
    pb: int


@dataclass
class Overlay:
    number: int
    file_offset: int
    version: str
    modules: List[Module]
    title: str                       # what the overlay does, from OVERLAY_ROLES
    strings: List[str] = field(default_factory=list)

    def ram_to_file(self, addr: int) -> int:
        return self.file_offset + (addr - OVERLAY_RAM)


@dataclass
class OSImage:
    data: bytes
    header: List[int]
    version: str
    resident_modules: List[Module]
    overlays: List[Overlay]

    @staticmethod
    def resident_ram_to_file(addr: int) -> int:
        if RESIDENT_CODE_RAM <= addr < RESIDENT_CODE_RAM + RESIDENT_CODE_SIZE:
            return addr - RESIDENT_CODE_RAM + RESIDENT_CODE_FILE
        if RESIDENT_TABLE_RAM <= addr < RESIDENT_TABLE_RAM + 0x400:
            return addr - RESIDENT_TABLE_RAM + RESIDENT_TABLE_FILE
        raise ValueError(f"0x{addr:X} is not in the resident part")

    def resident_code(self) -> bytes:
        return self.data[RESIDENT_CODE_FILE:RESIDENT_CODE_FILE + RESIDENT_CODE_SIZE]

    def overlay_code(self, ov: Overlay) -> bytes:
        return self.data[ov.file_offset:ov.file_offset + OVERLAY_SIZE]

    def sysex_lengths(self) -> List[int]:
        off = self.resident_ram_to_file(SYSEX_LENGTH_TABLE_RAM)
        return list(self.data[off:off + SYSEX_COMMAND_COUNT])

    def sysex_ready_message(self) -> Optional[bytes]:
        """Decode the five MOVB immediates in the Ready sender; None if the code differs."""
        off = self.resident_ram_to_file(SYSEX_READY_SENDER_RAM)
        code = self.data[off:off + 0x18]
        # movb $F0,r0 ; cxp ; movb $18,r0 ; cxp ; movqb 2,r0 ; cxp ; movb $38,r0 ; cxp ; movb $F7,r0
        if code[0:2] != b"\x14\xa0" or code[5:7] != b"\x14\xa0" or code[14:16] != b"\x14\xa0":
            return None
        return bytes([code[2], code[7], 0x02, code[16], code[21]])


# A text that only one overlay holds, and what that overlay does (checked on rev 2.14).
OVERLAY_ROLES = [
    ("HD Diagnostics", "Master/Special: tune, memory, velocity curve, diagnostics and tests"),
    ("Copy Software toSCSI", "Master/Special: erase, format, copy software, SCSI setup"),
    ("Arm Sampling", "Sample: sampling, ADC, sample rate and length"),
    ("Splice From P", "Digital Proc. part 1: splice, combine, change rate/pitch, transform"),
    ("Crossfade Loop:", "Digital Proc. part 2: truncate, loop, taper, crossfade loop, reverse"),
    ("Synthesizing...", "Spectrum Synth and Backup/Restore"),
    ("Sequencer Manage", "Sequencer: tempo, clock, load/copy/erase sequences, tracks"),
    ("Arpeg Setup Menu", "Preset Definition part 2: stack, arpeggiator, MIDI setup, realtime controls"),
    ("CopyVoiceTo", "Preset Definition part 1: copy/erase voices, edit assignment, stereo, crossfade"),
    ("SaveCompressed", "Preset Management: load/create/copy/rename presets, save bank"),
    ("12 VCA AHDSR", "Dynamic Proc.: VCA, filter, LFO, velocity, pan, chorus, keyboard mode"),
    ("Sound Transfer", "Sound transfer over MIDI (Sample Dump) and RS-422"),
]


def _role(strings: List[str]) -> str:
    for marker, role in OVERLAY_ROLES:
        if role and any(marker in s for s in strings):
            return role
    return "?"


def _modules(data: bytes, file_off: int, ram_off: int, limit: int) -> List[Module]:
    mods = []
    o = file_off
    while o + 16 <= limit:
        sb, lb, pb, zero = struct.unpack_from("<4I", data, o)
        if zero != 0 or sb == 0 or sb >= 0x40000 or pb >= 0x40000:
            break
        mods.append(Module(len(mods), ram_off + (o - file_off), sb, lb, pb))
        o += 16
    return mods


def _strings(blob: bytes, min_len: int = 5) -> List[str]:
    out = []
    for m in re.finditer(rb"[ -~]{%d,}" % min_len, blob):
        s = m.group().decode("ascii")
        if sum(c.isalpha() for c in s) >= 4:
            out.append(s)
    return out


def parse(data: bytes) -> OSImage:
    if len(data) < OVERLAY_FIRST_FILE + OVERLAY_COUNT * OVERLAY_SIZE:
        raise ValueError("file too small for an EMAX II OS")
    header = list(struct.unpack_from("<12I", data, 0))
    if header[0] != RESIDENT_TABLE_RAM or header[7] != RESIDENT_CODE_RAM:
        raise ValueError("not an EMAX II OS image (header does not match rev 2.14 layout)")

    code = data[RESIDENT_CODE_FILE:RESIDENT_CODE_FILE + RESIDENT_CODE_SIZE]
    m = re.search(rb"Emax II rev [0-9.]+", code)
    version = m.group().decode() if m else "?"

    resident = _modules(data, RESIDENT_TABLE_FILE, RESIDENT_TABLE_RAM, RESIDENT_CODE_FILE)

    overlays = []
    for n in range(OVERLAY_COUNT):
        f = OVERLAY_FIRST_FILE + n * OVERLAY_SIZE
        if not data[f:f + 16].startswith(HEADER_TEXT):
            raise ValueError(f"overlay {n} at 0x{f:X} has no version header")
        mods = _modules(data, f + 16, OVERLAY_RAM + 16, f + OVERLAY_SIZE)
        strs = _strings(data[f + 16:f + OVERLAY_SIZE])
        title = _role(strs)
        overlays.append(Overlay(n, f, data[f:f + 16].decode("ascii").strip(), mods, title, strs))

    return OSImage(data, header, version, resident, overlays)


def load(path: str) -> OSImage:
    with open(path, "rb") as fh:
        return parse(fh.read())


def summary(img: OSImage) -> str:
    lines = [f"{img.version}: {len(img.resident_modules)} resident modules, {len(img.overlays)} overlays"]
    lines.append(f"resident code file 0x{RESIDENT_CODE_FILE:X} -> RAM 0x{RESIDENT_CODE_RAM:X}, 0x{RESIDENT_CODE_SIZE:X} bytes")
    for ov in img.overlays:
        lines.append(f"overlay {ov.number:2d} file 0x{ov.file_offset:05X}  {len(ov.modules):2d} modules  SB 0x{ov.modules[0].sb:X}  {ov.title}")
    ready = img.sysex_ready_message()
    if ready:
        lines.append("SysEx Ready message: " + " ".join(f"{b:02X}" for b in ready))
    lines.append("SysEx bytes after <cmd>: " + " ".join(f"{i:02X}:{n}" for i, n in enumerate(img.sysex_lengths())))
    return "\n".join(lines)


if __name__ == "__main__":
    import sys
    print(summary(load(sys.argv[1])))
