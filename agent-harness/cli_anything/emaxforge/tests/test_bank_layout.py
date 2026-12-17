"""
Bank import/export on EMXP-layout images.

The BNT entry layout below was read from hard disks written by an EMAX II itself:
+16 bank index, +18 start cluster (clusters numbered from 1, cluster 1 = OS),
+20 cluster count, +22 sectors used in the last cluster, +24 bytes used in the
last sector, +26 flags 0x81. The EMAX II reports "SCSI: EOF Error!" when the
length fields are wrong.
"""

import os
import struct
import tempfile
import unittest

from cli_anything.emaxforge.core import bank, emax2_format as fmt


class TestBankLayout(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.disk = os.path.join(self.tmp.name, "disk.img")
        self.g = fmt.format_image(self.disk, size_mb=96)

    def tearDown(self):
        self.tmp.cleanup()

    def _bank_file(self, name, length, seed):
        path = os.path.join(self.tmp.name, name + ".EB2")
        data = bytes((i * seed + 7) % 251 + 1 for i in range(length))
        with open(path, "wb") as f:
            f.write(data)
        return path, data

    def test_import_writes_length_fields_and_data(self):
        cs = self.g["cluster_bytes"]
        cases = [("Odd", 3 * cs + 5 * 512 + 354, 3), ("Exact", cs, 5), ("Tiny", 600, 11)]
        for slot, (name, length, seed) in enumerate(cases, start=1):
            path, data = self._bank_file(name, length, seed)
            res = bank.import_bank(self.disk, path)
            self.assertEqual(res["slot"], slot)
            with open(self.disk, "rb") as f:
                img = f.read()
            e = self.g["bnt_start"] * 512 + slot * 32
            idx, start, count, last_sec, last_bytes, flags = struct.unpack_from("<HHHHHH", img, e + 16)
            self.assertEqual(img[e:e + 14], name.encode().ljust(14, b" "))
            self.assertEqual(idx, (slot - 1) * 0x100)
            self.assertEqual(flags, 0x81)
            self.assertEqual((count - 1) * cs + (last_sec - 1) * 512 + last_bytes, length)
            self.assertTrue(1 <= last_sec <= cs // 512 and 1 <= last_bytes <= 512)
            off = self.g["data_start"] * 512 + (start - 1) * cs
            self.assertEqual(img[off:off + length], data)

            out = os.path.join(self.tmp.name, name + "_out.EB2")
            bank.export_bank(self.disk, slot, out)
            with open(out, "rb") as f:
                self.assertEqual(f.read(), data)

    def test_copy_bank_between_disk_sizes(self):
        path, data = self._bank_file("Piano", 200_000, 13)
        bank.import_bank(self.disk, path)
        big = os.path.join(self.tmp.name, "big.img")
        g2 = fmt.format_image(big, size_mb=962)
        res = bank.copy_bank(self.disk, 1, big)
        self.assertEqual(res["bank_name"], "Piano")
        out = os.path.join(self.tmp.name, "copy.EB2")
        bank.export_bank(big, res["dst_slot"], out)
        with open(out, "rb") as f:
            self.assertEqual(f.read(), data)
        self.assertNotEqual(g2["cluster_bytes"], self.g["cluster_bytes"])  # different cluster sizes


if __name__ == "__main__":
    unittest.main()
