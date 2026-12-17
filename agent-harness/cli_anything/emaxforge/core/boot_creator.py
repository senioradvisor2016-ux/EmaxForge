"""Boot disk creation operations for EmaxForge CLI-Anything harness"""

import shutil
import struct
from pathlib import Path


# ---------------------------------------------------------------------------
# Constants
# ---------------------------------------------------------------------------

from cli_anything.emaxforge.core import emax2_format as fmt

VALID_SIZES = [96, 239, 481, 633, 962]  # EMXP presets; any 1-1024 MB also works

# Offsets within EMAX II disk image
BOOT_SIG_OFFSET    = 0x1FE       # 510
BOOT_SIG_BYTES     = (0x78, 0x82)  # 239MB default
# Boot signatures vary by disk size (EMXP verified)
BOOT_SIGS_BY_SIZE = {
    96:  (0xA1, 0x93),
    239: (0x78, 0x82),
    481: (0x65, 0x9F),
    633: (0x79, 0x24),
    962: (0xD7, 0xAD),
}
VALID_BOOT_SIGS = set(BOOT_SIGS_BY_SIZE.values())
# Exact EMXP template sizes in bytes (they don't divide evenly by 1 MB)
VALID_BYTE_SIZES = {
    96:  100528128,
    239: 250398720,
    481: 503900160,
    633: 663302144,
    962: 1007765504,
}
FAT_OFFSET         = 0x400       # 1024
CATALOG_OFFSET     = 0x1000      # 4096
CATALOG_ENTRY_SIZE = 0x40        # 64 bytes
OS_VERSION_OFFSET  = 0x20        # within header (32 bytes in)


# ---------------------------------------------------------------------------
# Public API
# ---------------------------------------------------------------------------

def create_boot_disk(size_mb: int, output_path: str, os_version: str = "2.14",
                     scsi_id: int = 1, os_path: str = None) -> dict:
    """
    Create a bootable EMAX II hard disk image from scratch, the way EMXP does
    ("Create new (blank) EMAX-II Hard Disk Image" + select OS). No templates.

    Args:
        size_mb:     96, 239, 481, 633 or 962 (EMXP presets) or any 1-1024 MB
        output_path: Destination .hda/.ez2 file path
        os_version:  Label only; the real version is read from the OS file
        scsi_id:     ZuluSCSI SCSI ID (1 = primary boot)
        os_path:     EMAX-II OS: an EMXP .EMX OS file or an existing EMAX II disk
                     image with an OS. Defaults to the bundled emax2_os.bin.

    Returns:
        Dict with boot disk info
    """
    output = Path(output_path)
    output.parent.mkdir(parents=True, exist_ok=True)

    source = Path(os_path) if os_path else _find_os_bin()
    if source is None or not source.exists():
        raise FileNotFoundError("EMAX II OS not found (emax2_os.bin or --os file)")
    os_data = fmt.load_os_data(str(source))
    detected = fmt.emx_os_version(source.read_bytes()) if source.stat().st_size == fmt.EMX_OS_FILE_BYTES else None

    g = fmt.create_image(str(output), size_mb=size_mb, os_data=os_data)

    with open(output, "rb") as f:
        sector0 = f.read(512)
    boot_ok = struct.unpack_from("<H", sector0, 0x1FE)[0] == fmt.header_checksum(sector0)

    return {
        "path": str(output),
        "size_mb": size_mb,
        "size_bytes": g["image_bytes"],
        "clusters": g["clusters"],
        "cluster_kb": g["cluster_bytes"] // 1024,
        "scsi_id": scsi_id,
        "os_version": detected or os_version,
        "os_source": str(source),
        "boot_signature_valid": boot_ok,
        "os_written": True,
        "template": None,
        "zuluscsi_name": _zuluscsi_name(scsi_id),
    }


def create_blank_disk(size_mb: int, output_path: str) -> dict:
    """Create a blank (no OS) EMAX II hard disk image, identical to EMXP's 'leave OS blank'."""
    output = Path(output_path)
    output.parent.mkdir(parents=True, exist_ok=True)
    g = fmt.create_image(str(output), size_mb=size_mb)
    return {"path": str(output), "size_mb": size_mb, "size_bytes": g["image_bytes"],
            "clusters": g["clusters"], "cluster_kb": g["cluster_bytes"] // 1024}


def verify_boot_disk(disk_path: str) -> dict:
    """
    Perform structural verification of a boot disk image.

    Checks:
      - Boot signature (0x78 0x82 at 0x1FE)
      - FAT entry 0 (0x8000 EMXP standard)
      - FAT entry 1 (OS chain)
      - Catalog OS entry present
      - File size matches a known disk size

    Returns:
        Dict with verification result and individual check outcomes
    """
    p = Path(disk_path)
    if not p.exists():
        raise FileNotFoundError(f"Disk not found: {disk_path}")

    data = p.read_bytes()
    checks = []

    # 1. Boot signature = header checksum (sum of the first 255 LE words of sector 0).
    #    EMXP computes it per disk, so it differs between sizes.
    if len(data) >= 512:
        actual_sig = (data[BOOT_SIG_OFFSET], data[BOOT_SIG_OFFSET + 1])
        sig_ok = data[:4] == b"EMX2" and \
            struct.unpack_from("<H", data, BOOT_SIG_OFFSET)[0] == fmt.header_checksum(data[:512])
    else:
        actual_sig, sig_ok = (0, 0), False
    checks.append({
        "name": "Boot signature",
        "passed": sig_ok,
        "message": f"0x{actual_sig[0]:02X} 0x{actual_sig[1]:02X} "
                   f"({'OK' if sig_ok else 'header checksum does not match'})",
    })

    # 2. FAT entry 0
    fat_entry0 = (data[FAT_OFFSET] | (data[FAT_OFFSET + 1] << 8)) if len(data) > FAT_OFFSET + 1 else -1
    fat0_ok = fat_entry0 == 0x8000
    checks.append({
        "name": "FAT entry 0",
        "passed": fat0_ok,
        "message": f"0x{fat_entry0:04X} ({'OK' if fat0_ok else 'expected 0x8000'})",
    })

    # 3. FAT entry 1 (OS chain - non-zero means OS present)
    fat_entry1 = (data[FAT_OFFSET + 2] | (data[FAT_OFFSET + 3] << 8)) if len(data) > FAT_OFFSET + 3 else 0
    fat1_ok = fat_entry1 != 0
    checks.append({
        "name": "FAT entry 1 (OS chain)",
        "passed": fat1_ok,
        "message": f"0x{fat_entry1:04X} ({'chain present' if fat1_ok else 'empty - no OS'})",
    })

    # 4. Catalog OS entry (first entry of the bank name table, header field 0x10)
    bnt = struct.unpack_from("<I", data, 0x10)[0] * 512 if len(data) >= 0x14 else CATALOG_OFFSET
    cat_name = data[bnt:bnt + 14].rstrip(b'\x00 ')
    catalog_ok = cat_name == b"EMAX2 Software"
    os_flag = data[bnt + 26] if len(data) > bnt + 26 else 0
    checks.append({
        "name": "Catalog OS entry",
        "passed": catalog_ok,
        "message": (cat_name.decode("latin-1", errors="replace") +
                    (" (OS installed)" if os_flag == 0x81 else " (OS area empty)")) if catalog_ok else "(empty)",
    })

    # 5. File size must match the geometry EMXP derives from the header's last LBA
    size_bytes = len(data)
    expected = None
    if len(data) >= 0x2E:
        try:
            expected = fmt.geometry(struct.unpack_from("<I", data, 0x2A)[0])["image_bytes"]
        except Exception:
            expected = None
    size_ok = size_bytes == expected or size_bytes in VALID_BYTE_SIZES.values()
    size_mb = next((k for k, v in VALID_BYTE_SIZES.items() if v == size_bytes), size_bytes // (1024 * 1024))
    checks.append({
        "name": "File size",
        "passed": size_ok,
        "message": f"{size_mb} MB ({'recognized' if size_ok else 'unrecognized size'})",
    })

    valid = all(c["passed"] for c in checks)
    return {
        "disk_path": str(p),
        "valid": valid,
        "size_mb": size_mb,
        "checks": checks,
    }


def list_images(directory: str) -> dict:
    """
    List all EMAX II disk images in a directory (HD and FD prefixes).

    Returns:
        Dict with image list
    """
    d = Path(directory)
    if not d.is_dir():
        raise FileNotFoundError(f"Directory not found: {directory}")

    images = []
    extensions = {".hda", ".ez2", ".img", ".iso", ".hfe", ".dsk"}
    for f in sorted(d.iterdir()):
        if not f.is_file():
            continue
        if f.suffix.lower() not in extensions:
            continue

        name_upper = f.stem.upper()
        is_hd = name_upper.startswith("HD")
        is_fd = name_upper.startswith("FD")
        size_bytes = f.stat().st_size
        size_mb = size_bytes // (1024 * 1024)

        images.append({
            "filename": f.name,
            "path": str(f),
            "type": "floppy" if (is_fd or f.suffix.lower() in {".hfe", ".dsk"}) else "hd",
            "size_mb": size_mb,
            "size_bytes": size_bytes,
            "scsi_id": _parse_scsi_id(f.stem),
            "is_boot": is_hd and name_upper.startswith("HD1"),  # HD10/HD1x = SCSI 1
        })

    return {
        "directory": str(d),
        "count": len(images),
        "images": images,
    }


# ---------------------------------------------------------------------------
# Internal helpers
# ---------------------------------------------------------------------------

def _find_os_bin() -> Path | None:
    """Locate the EMAX II OS binary (emax2_os.bin in Resources)."""
    candidates = [
        Path(__file__).parents[4] / "EmaxForge" / "Resources" / "emax2_os.bin",
        Path(__file__).parents[5] / "EmaxForge" / "Resources" / "emax2_os.bin",
        Path(__file__).parents[4] / "Resources" / "emax2_os.bin",
    ]
    for c in candidates:
        if c.exists():
            return c
    return None


def _zuluscsi_name(scsi_id: int) -> str:
    return f"HD{scsi_id}0.hda"


def _parse_scsi_id(stem: str) -> int | None:
    upper = stem.upper()
    for prefix in ("HD", "FD"):
        if upper.startswith(prefix) and len(upper) >= 3:
            try:
                return int(upper[len(prefix)])
            except ValueError:
                pass
    return None
