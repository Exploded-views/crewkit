"""The bitc pin is the expected release, and the docs name the same tag.

A pin that lags would let install.sh put a host back on an older release, so a bump changes
EXPECTED here on purpose, beside pins/bitc.env: each hash comes from downloading the published
tarball, hashing it, and checking that the release's checksums.txt lists the same hash.
"""
import pathlib
import re
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
EXPECTED = {
    "BITC_URL": "https://github.com/Exploded-views/bitc/releases/download",
    "BITC_TAG": "v0.1.8",
    "BITC_SHA256_linux_amd64": "2eb8a3ee476ceab2696086d784035f398086010001535bda289078789d4f1497",  # scrub:pinned-hash
    "BITC_SHA256_linux_arm64": "ea8e8fdb3e903d6cafbf9676e701eb3f5c7f609cfd40fdd385b87dcfa94e40ab",  # scrub:pinned-hash
    "BITC_SHA256_darwin_amd64": "0690a6f6b86e9057d465d222c9336204f39e59b23eef60db05ff64ddc2751ea2",  # scrub:pinned-hash
    "BITC_SHA256_darwin_arm64": "51ad2e4da4c56dae08c14c73bfc710d670ee4dd311cb7304d96d7ea1d38956a9",  # scrub:pinned-hash
}


def pin():
    keys = {}
    for line in (ROOT / "pins" / "bitc.env").read_text().splitlines():
        if line and not line.startswith("#"):
            k, _, v = line.partition("=")
            keys[k] = v
    return keys


class BitcPin(unittest.TestCase):
    def test_pin_is_the_expected_release(self):
        self.assertEqual(pin(), EXPECTED)

    def test_readme_names_the_pinned_tag(self):
        rows = [l for l in (ROOT / "README.md").read_text().splitlines() if l.startswith("| **bitc** |")]
        self.assertEqual(len(rows), 1, rows)
        self.assertEqual(re.findall(r"v\d+\.\d+\.\d+, pinned", rows[0]), [f"{pin()['BITC_TAG']}, pinned"])

    def test_install_doc_names_the_pinned_tag(self):
        text = (ROOT / "docs" / "install.md").read_text()
        self.assertEqual(re.findall(r"bitc is pinned at (v\d+\.\d+\.\d+)", text), [pin()["BITC_TAG"]])


if __name__ == "__main__":
    unittest.main()
