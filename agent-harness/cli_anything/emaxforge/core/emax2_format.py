"""
EMAX II hard disk image formatter — builds an image from scratch, byte-identical
to what EMXP v3.11.05 ("Create new (blank) EMAX-II Hard Disk Image") produces.

Verified byte-for-byte against EMXP for the five preset sizes (96/239/481/633/962 MB)
and 40+ custom sizes from 1 MB to 1024 MB.

Layout (all values little-endian, 512-byte sectors):

  sector 0          header ("EMX2"), checksum word at 0x1FE
  sector 1          u32 (BNT start + 1), then 0x80 fill
  sectors 2..       FAT (F sectors, u16 per cluster; 0x8000 reserved, 0x7FFF end of chain)
  next B sectors    "Designed by S&M." block (0xFF fill)
  next T sectors    bank name table (BNT); entry 0 = "EMAX2 Software" (OS), rest 0x42 fill
  data area         C clusters of (64 << shift) sectors; cluster 1 holds the OS
"""

import math
import struct

SECTOR = 512

# Last LBA ("N") of the devices EMXP's preset sizes are modelled on.
PRESET_LAST_LBA = {
    96: 196607,     # ZIP 100
    239: 489531,    # ZIP 250
    481: 984814,    # HD 512 MB
    633: 1296511,   # CD 650 MB
    962: 1969630,   # HD 1 GB
}

MIN_MB = 1
MAX_MB = 1024

# EMXP reserves this many sectors for the OS when it formats a disk.
OS_RESERVED_SECTORS = 504

MAX_CLUSTERS_BEFORE_DOUBLING = 1792


def last_lba_for_size(size_mb: int) -> int:
    """EMXP's last-LBA value for a size in MB (preset or 'Specify another size')."""
    if size_mb in PRESET_LAST_LBA:
        return PRESET_LAST_LBA[size_mb]
    if not MIN_MB <= size_mb <= MAX_MB:
        raise ValueError(f"Size must be {MIN_MB}-{MAX_MB} MB, got {size_mb}")
    return min(size_mb * 2048, 0x1FFFFF)


def geometry(last_lba: int) -> dict:
    """Compute the disk layout EMXP uses for a device whose last LBA is `last_lba`."""
    usable = last_lba & ~0xFF
    shift = 1
    while usable // (64 << shift) > MAX_CLUSTERS_BEFORE_DOUBLING:
        shift += 1
    spc = 64 << shift                       # sectors per cluster
    est_clusters = usable / spc
    fat_sectors = math.ceil(est_clusters / 256)
    sm_nominal = (usable - 20480) // 327680 + 1 if usable > 20480 else 1
    sm_sectors = min(sm_nominal, 6)
    bnt_sectors = (max(math.ceil(est_clusters / 16), 2) + 15 * sm_sectors
                   + 3 * (sm_nominal - sm_sectors))
    bnt_start = 2 + fat_sectors + sm_sectors
    data_start = bnt_start + bnt_sectors
    clusters = (usable - data_start) // spc
    image_sectors = data_start + clusters * spc
    image_sectors = (image_sectors + 3) // 4 * 4
    return {
        "last_lba": last_lba,
        "usable_sectors": usable,
        "cluster_shift": shift,
        "sectors_per_cluster": spc,
        "cluster_bytes": spc * SECTOR,
        "fat_start": 2,
        "fat_sectors": fat_sectors,
        "sm_start": 2 + fat_sectors,
        "sm_sectors": sm_sectors,
        "bnt_start": bnt_start,
        "bnt_sectors": bnt_sectors,
        "data_start": data_start,
        "clusters": clusters,
        "image_bytes": image_sectors * SECTOR,
    }


def header_checksum(sector0: bytes) -> int:
    """Sum of the first 255 little-endian words of sector 0 (stored at 0x1FE)."""
    return sum(struct.unpack_from("<255H", sector0, 0)) & 0xFFFF


def build_metadata(g: dict, os_sectors: int = OS_RESERVED_SECTORS) -> bytes:
    """Build sectors 0 .. data_start-1 of a freshly formatted image."""
    spc = g["sectors_per_cluster"]
    m = bytearray(g["data_start"] * SECTOR)

    # Sector 0: header
    m[0:4] = b"EMX2"
    struct.pack_into(
        "<IIIIIIIIIBB", m, 4,
        g["usable_sectors"], g["sm_start"], g["sm_sectors"], g["bnt_start"],
        g["bnt_sectors"], g["fat_start"], g["fat_sectors"], g["data_start"],
        g["clusters"], g["cluster_shift"], 1,
    )
    struct.pack_into("<I", m, 0x2A, g["last_lba"])
    m[0x32:0x34] = b"\x02\x0d"
    struct.pack_into("<H", m, 0x1FE, header_checksum(m[:SECTOR]))

    # Sector 1
    struct.pack_into("<I", m, SECTOR, g["bnt_start"] + 1)
    m[SECTOR + 4:2 * SECTOR] = b"\x80" * (SECTOR - 4)

    # FAT: entry 0 reserved, OS chain from cluster 1, entries past the last cluster reserved
    fat = g["fat_start"] * SECTOR
    os_clusters = max(1, math.ceil(os_sectors / spc))
    struct.pack_into("<H", m, fat, 0x8000)
    for i in range(1, os_clusters + 1):
        struct.pack_into("<H", m, fat + 2 * i, i + 1 if i < os_clusters else 0x7FFF)
    for i in range(g["clusters"] + 1, g["fat_sectors"] * 256):
        struct.pack_into("<H", m, fat + 2 * i, 0x8000)

    # "Designed by S&M." block
    sm = g["sm_start"] * SECTOR
    m[sm:sm + g["sm_sectors"] * SECTOR] = b"\xff" * (g["sm_sectors"] * SECTOR)
    m[sm:sm + 16] = b"Designed by S&M."
    struct.pack_into("<HH", m, sm + 16, 0x4000, g["bnt_start"])

    # Bank name table: OS entry, then 0x42 fill
    bnt = g["bnt_start"] * SECTOR
    m[bnt + SECTOR:g["data_start"] * SECTOR] = b"\x42" * ((g["bnt_sectors"] - 1) * SECTOR)
    m[bnt:bnt + 32] = os_catalog_entry(g, os_sectors)
    return bytes(m)


def os_catalog_entry(g: dict, os_sectors: int = OS_RESERVED_SECTORS) -> bytes:
    """BNT entry 0 describing the OS area (cluster 1 onward)."""
    spc = g["sectors_per_cluster"]
    clusters = max(1, math.ceil(os_sectors / spc))
    last = os_sectors - (clusters - 1) * spc
    e = bytearray(32)
    e[0:14] = b"EMAX2 Software"
    struct.pack_into("<HHHHHH", e, 16, 0x7800, 1, clusters, last, 0x0200, 0x0080)
    return bytes(e)


def format_image(path: str, size_mb: int = None, last_lba: int = None) -> dict:
    """Write a blank, EMXP-identical EMAX II hard disk image to `path`."""
    if last_lba is None:
        if size_mb is None:
            raise ValueError("Give size_mb or last_lba")
        last_lba = last_lba_for_size(size_mb)
    g = geometry(last_lba)
    meta = build_metadata(g)
    with open(path, "wb") as f:
        f.write(meta)
        f.truncate(g["image_bytes"])
    return g


# ---------------------------------------------------------------------------
# Operating system
# ---------------------------------------------------------------------------

# EMXP's EMAX-II OS file (.EMX) is 520 sectors. When EMXP copies it onto a hard
# disk it writes file sectors 0-367, then 393-512, then 368 (489 sectors in all)
# from the start of cluster 1. Verified byte-for-byte with OS rev 2.14.
EMX_OS_FILE_BYTES = 520 * SECTOR
_EMX_VERSION_SECTOR = 393
_EMX_OS_SEGMENTS = ((0, 368), (393, 513), (368, 369))


def emx_os_version(data: bytes):
    """Return the OS version string ("2.14") if `data` is an EMAX-II .EMX OS file."""
    if len(data) != EMX_OS_FILE_BYTES:
        return None
    tag = data[_EMX_VERSION_SECTOR * SECTOR:_EMX_VERSION_SECTOR * SECTOR + 16]
    if not tag.startswith(b"Emax II rev "):
        return None
    return tag[12:16].decode("ascii", "replace").strip()


def os_data_from_emx(data: bytes) -> bytes:
    """Convert an EMXP .EMX OS file into the bytes EMXP writes at cluster 1."""
    if emx_os_version(data) is None:
        raise ValueError("Not an EMAX-II OS file (.EMX, 266240 bytes, 'Emax II rev' at sector 393)")
    return b"".join(data[a * SECTOR:b * SECTOR] for a, b in _EMX_OS_SEGMENTS)


def os_data_from_image(image: bytes) -> bytes:
    """Read the OS area (cluster 1 onward, as described by BNT entry 0) from a disk image."""
    if image[:4] != b"EMX2":
        raise ValueError("Not an EMAX II hard disk image")
    bnt_start, = struct.unpack_from("<I", image, 0x10)
    data_start, = struct.unpack_from("<I", image, 0x20)
    shift = image[0x28]
    spc = 64 << shift
    entry = image[bnt_start * SECTOR:bnt_start * SECTOR + 32]
    if entry[0:14] != b"EMAX2 Software" or entry[26] != 0x81:
        raise ValueError("The image has no operating system")
    first, count, last = struct.unpack_from("<HHH", entry, 18)
    sectors = (count - 1) * spc + last
    start = (data_start + (first - 1) * spc) * SECTOR
    return image[start:start + sectors * SECTOR]


def load_os_data(path: str) -> bytes:
    """OS bytes for cluster 1 from an .EMX OS file or from an existing EMAX II disk image."""
    with open(path, "rb") as f:
        head = f.read(4)
        f.seek(0)
        if head == b"EMX2":
            return os_data_from_image(f.read())
        return os_data_from_emx(f.read())


def create_image(path: str, size_mb: int = None, last_lba: int = None,
                 os_data: bytes = None) -> dict:
    """Format a new image like EMXP, optionally with an OS (as EMXP's 'select OS' step)."""
    if last_lba is None:
        if size_mb is None:
            raise ValueError("Give size_mb or last_lba")
        last_lba = last_lba_for_size(size_mb)
    g = geometry(last_lba)
    meta = bytearray(build_metadata(g))
    if os_data:
        if len(os_data) > OS_RESERVED_SECTORS * SECTOR:
            raise ValueError("OS data is larger than the reserved OS area")
        bnt = g["bnt_start"] * SECTOR
        meta[bnt + 26] = 0x81                          # OS present
        meta[bnt + 32:g["data_start"] * SECTOR] = bytes(g["data_start"] * SECTOR - bnt - 32)
    with open(path, "wb") as f:
        f.write(meta)
        if os_data:
            f.write(os_data)
        f.truncate(g["image_bytes"])
    g["os_installed"] = bool(os_data)
    return g
