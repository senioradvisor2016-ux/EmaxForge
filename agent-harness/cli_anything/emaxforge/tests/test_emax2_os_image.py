"""Tests for the EMAX II OS parser, run against the bundled rev 2.14 .EMX file."""

import os

import pytest

from cli_anything.emaxforge.core import emax2_os_image as osimg

REPO = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", "..", ".."))
EMX = os.path.join(REPO, "EmaxForge", "Resources", "emax2_os.bin")


def _load():
    with open(EMX, "rb") as fh:
        data = fh.read()
    if data.startswith(b"version https://git-lfs"):
        pytest.skip("emax2_os.bin is an LFS pointer; run git lfs pull")
    return osimg.parse(data)


def test_layout_and_overlays():
    img = _load()
    assert img.version == "Emax II rev 2.14"
    assert len(img.resident_modules) == 44
    assert img.resident_modules[1].pb == osimg.RESIDENT_CODE_RAM
    assert len(img.overlays) == 12
    assert all(ov.modules and ov.title != "?" for ov in img.overlays)
    assert "Sequencer" in img.overlays[6].title
    assert "Sound transfer" in img.overlays[8].title


def test_sysex_tables():
    img = _load()
    assert img.sysex_ready_message() == bytes([0xF0, 0x18, 0x02, 0x38, 0xF7])
    lengths = img.sysex_lengths()
    assert lengths[0x08] == 1      # Request Ready: just F7
    assert lengths[0x1A] == 6      # change voice parameter: lo hi ll nn vv F7
    assert lengths[0x23] == 17     # MMA sample dump header
    assert lengths[0x24] == 3      # MMA sample dump request


def test_rejects_other_data():
    with pytest.raises(ValueError):
        osimg.parse(bytes(0x40000))
