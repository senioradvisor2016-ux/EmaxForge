"""
Byte-exact tests for the EMAX II formatter against reference images made by
EMXP v3.11.05 ("Create new (blank) EMAX-II Hard Disk Image", run under Wine).

Each vector: (size in MB, EMXP preset?, EMXP image size in bytes,
              first 16 hex chars of SHA-256 of EMXP's metadata area, i.e. sectors 0..data_start-1).
Everything after the metadata area is zero in a blank EMXP image.
"""

import hashlib
import os
import tempfile
import unittest
from pathlib import Path

from cli_anything.emaxforge.core import emax2_format as fmt

EMXP_VECTORS = [
    (1, False, 995328, "d54144db51783db6"),
    (2, False, 2043904, "3d57f4697924371a"),
    (3, False, 3092480, "6d95f21b90f5a950"),
    (4, False, 4141056, "9a77b711dab86d2f"),
    (5, False, 5189632, "0436232c49b3b7b7"),
    (10, False, 10436608, "c94dc3c8eb435660"),
    (32, False, 33515520, "ac7e3b7f88d8d096"),
    (50, False, 52400128, "2fa4a74500d9c5ea"),
    (64, False, 67088384, "36df61a3f55697b5"),
    (96, False, 100659200, "4cba3970bb9b3c7a"),
    (112, False, 117381120, "b1fdfe16371999a7"),
    (113, False, 118398976, "1311835e14c7f634"),
    (114, False, 119447552, "d3117a927da0e8c1"),
    (115, False, 120496128, "1488d0033d38bcc7"),
    (116, False, 121544704, "df3f1e2878bfdfe7"),
    (120, False, 125741056, "6daf9eb7f3692f31"),
    (128, False, 134131712, "0fd58ee38de1f4ce"),
    (129, False, 135180288, "e9a1434298c7df33"),
    (150, False, 157206528, "d4fe89ab9f1c8973"),
    (160, False, 167694336, "e7c3b8c0d9dedcb9"),
    (161, False, 168744960, "2f20e8ca3f392455"),
    (165, False, 172939264, "a385b5d9d82b59ff"),
    (166, False, 173987840, "f8c1a2c4e5fb356e"),
    (167, False, 175036416, "278a73eb998d8dfc"),
    (168, False, 176084992, "a5c8b6667ee58dbf"),
    (169, False, 177135616, "bc12ad03c6f35162"),
    (170, False, 178192384, "dc99abcd9e06a88d"),
    (180, False, 188680192, "8c11fd38a01e16c9"),
    (200, False, 209657856, "885ff2bb862034e6"),
    (210, False, 220145664, "cf73d0f9214ebc1a"),
    (220, False, 230633472, "f181d44ce970ad5d"),
    (225, False, 235716608, "9a5ae1cb508d2c4e"),
    (230, False, 240959488, "0ec23f262ac0e258"),
    (235, False, 246204416, "78366ef740cd53ca"),
    (239, False, 250398720, "48a4bb4f1a1c0fb6"),
    (250, False, 261935104, "0df946493cebd9a3"),
    (300, False, 314370048, "60f42878057153d1"),
    (320, False, 335343616, "b117a4218a63afcb"),
    (322, False, 337442816, "1425723a9f04aa69"),
    (324, False, 339539968, "b003f10ec6291d30"),
    (326, False, 341637120, "ae6fa8a94b174339"),
    (328, False, 343734272, "aa7a758908c2e4a4"),
    (330, False, 345839616, "e4202408108937cd"),
    (400, False, 419250176, "f236f1582d8f17e5"),
    (482, False, 504948736, "2c34d806a78e173c"),
    (489, False, 512288768, "c049fd2213f6a7fb"),
    (490, False, 513345536, "21588dee577a9f9a"),
    (491, False, 514394112, "b24ebc20c999f549"),
    (500, False, 523833344, "7bb45bb04f8dc1c6"),
    (640, False, 670642176, "5fe4040e5d55f6b7"),
    (649, False, 680081408, "8332da5d35e04f4a"),
    (650, False, 681138176, "e58b211313519bee"),
    (651, False, 682186752, "0683da4bc4818473"),
    (800, False, 838434816, "a428d6a0d8859bbc"),
    (809, False, 847872000, "0d7548a38cac6056"),
    (810, False, 848928768, "162f52b5cadd5001"),
    (811, False, 849977344, "8e22a2907d71314a"),
    (971, False, 1017204736, "be4edcb65af52bc0"),
    (985, False, 1031884800, "1a0a902db23a04c2"),
    (1000, False, 1047613440, "0d5062edf6f133ac"),
    (1024, False, 1072781312, "abfea1eb4c56ae97"),
    (96, True, 100528128, "26ce1680cb7d2ca5"),
    (239, True, 250398720, "819216f846e18580"),
    (481, True, 503900160, "32e1de087b39d551"),
    (633, True, 663302144, "ca6f7b9e44247bc2"),
    (962, True, 1007765504, "88291c410a6a04f3"),
]

# SHA-256 (16 hex) of EMXP's image with OS 2.14 (emax2_os.bin), sectors 0..data_start+503.
EMXP_OS_VECTORS = {96: "41e9bb5cd4bd9772", 239: "8ab53053bcd13e89"}

OS_FILE = Path(__file__).parents[4] / "EmaxForge" / "Resources" / "emax2_os.bin"


def _short_hash(b: bytes) -> str:
    return hashlib.sha256(b).hexdigest()[:16]


class TestEmxpIdenticalFormat(unittest.TestCase):

    def test_metadata_matches_emxp(self):
        for mb, preset, size, digest in EMXP_VECTORS:
            with self.subTest(mb=mb, preset=preset):
                lba = fmt.PRESET_LAST_LBA[mb] if preset else min(mb * 2048, 0x1FFFFF)
                g = fmt.geometry(lba)
                self.assertEqual(g["image_bytes"], size)
                self.assertEqual(_short_hash(fmt.build_metadata(g)), digest)

    def test_presets_use_emxp_device_sizes(self):
        self.assertEqual(fmt.last_lba_for_size(96), 196607)
        self.assertEqual(fmt.last_lba_for_size(100), 100 * 2048)
        self.assertEqual(fmt.last_lba_for_size(1024), 0x1FFFFF)
        with self.assertRaises(ValueError):
            fmt.last_lba_for_size(1025)

    def test_written_image_is_metadata_then_zeros(self):
        with tempfile.TemporaryDirectory() as d:
            p = os.path.join(d, "x.ez2")
            g = fmt.create_image(p, size_mb=5)
            data = Path(p).read_bytes()
            self.assertEqual(len(data), g["image_bytes"])
            meta = fmt.build_metadata(g)
            self.assertEqual(data[:len(meta)], meta)
            self.assertFalse(any(data[len(meta):]))


@unittest.skipUnless(OS_FILE.exists() and OS_FILE.stat().st_size == fmt.EMX_OS_FILE_BYTES,
                     "emax2_os.bin not available (Git LFS not pulled?)")
class TestOsInstall(unittest.TestCase):

    def test_os_file_is_recognized(self):
        self.assertEqual(fmt.emx_os_version(OS_FILE.read_bytes()), "2.14")

    def test_os_install_matches_emxp(self):
        os_data = fmt.load_os_data(str(OS_FILE))
        for mb, digest in EMXP_OS_VECTORS.items():
            with self.subTest(mb=mb), tempfile.TemporaryDirectory() as d:
                p = os.path.join(d, "os.ez2")
                g = fmt.create_image(p, size_mb=mb, os_data=os_data)
                with open(p, "rb") as f:
                    head = f.read((g["data_start"] + 504) * 512)
                self.assertEqual(_short_hash(head), digest)

    def test_os_can_be_copied_from_an_image(self):
        os_data = fmt.load_os_data(str(OS_FILE))
        with tempfile.TemporaryDirectory() as d:
            src = os.path.join(d, "src.ez2")
            dst = os.path.join(d, "dst.ez2")
            fmt.create_image(src, size_mb=96, os_data=os_data)
            g = fmt.create_image(dst, size_mb=96, os_data=fmt.load_os_data(src))
            with open(dst, "rb") as f:
                head = f.read((g["data_start"] + 504) * 512)
            self.assertEqual(_short_hash(head), EMXP_OS_VECTORS[96])


if __name__ == "__main__":
    unittest.main()
