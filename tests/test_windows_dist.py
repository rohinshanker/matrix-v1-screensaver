"""Exercise the Windows distribution checks against both compiled executables."""

from pathlib import Path
import struct
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "windows"))
import build as dist


class DistributionTest(unittest.TestCase):

    def test_reject_invalid_binaries(self):
        for label, (_, machine) in dist.TARGETS.items():
            data = (dist.OUT / label / dist.SAVER).read_bytes()
            dist.check_executable(data, machine)
            header = struct.unpack_from("<I", data, 60)[0]
            for bad in [b"", data[:64], data[:header + 4], data.replace(
                    b"Mirror characters", b"Mirror character!", 1)]:
                with self.assertRaises(ValueError):
                    dist.check_executable(bad, machine)
            for offset, value in [(4, 0x14c), (22, 0x2002), (24, 0x10b), (92, 3)]:
                with self.subTest(label=label, offset=offset):
                    bad = bytearray(data)
                    struct.pack_into("<H", bad, header + offset, value)
                    with self.assertRaises(ValueError):
                        dist.check_executable(bad, machine)


if __name__ == "__main__":
    unittest.main()
