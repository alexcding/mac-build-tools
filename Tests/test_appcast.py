"""Exercise Sparkle signing with a temporary test key, never the release key."""
import base64
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
import xml.etree.ElementTree as ET


ROOT = Path(__file__).resolve().parents[1]
SIGNER = ROOT / ".build/artifacts/sparkle/Sparkle/bin/sign_update"
SPARKLE = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"


@unittest.skipUnless(SIGNER.is_file(), "resolve Swift packages first")
class AppcastTests(unittest.TestCase):
    def test_signed_feed_matches_versioned_asset(self):
        with tempfile.TemporaryDirectory() as directory:
            out = Path(directory)
            key = out / "test.key"
            key.write_bytes(base64.b64encode(os.urandom(32)))
            archive = out / "MacBuildTools-1.2.3.zip"
            archive.write_bytes(b"test archive")
            subprocess.run([ROOT / "Scripts/appcast.sh", out, "1.2.3", "42", "14.0"],
                           env=dict(os.environ, SPARKLE_KEY_FILE=str(key)), check=True)
            feed = out / "appcast.xml"
            item = ET.parse(feed).find("channel/item")
            self.assertEqual(item.findtext(SPARKLE + "version"), "42")
            asset = item.find("enclosure")
            self.assertEqual(asset.get("url"), "https://github.com/alexcding/mac-build-tools/releases/download/v1.2.3/" + archive.name)
            self.assertEqual(int(asset.get("length")), archive.stat().st_size)
            verify = [SIGNER, "--ed-key-file", key, "--verify"]
            subprocess.run(verify + [feed], check=True)
            subprocess.run(verify + [archive, asset.get(SPARKLE + "edSignature")], check=True)
