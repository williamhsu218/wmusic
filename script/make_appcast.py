#!/usr/bin/env python3
"""Write and sign the Sparkle feed (appcast.xml) that offers one release DMG.

Everything the feed claims is read from the app inside the DMG. The private
key stays in the login Keychain and is only used by Sparkle's own sign_update.
Nothing is uploaded.
"""
import argparse
import base64
from contextlib import contextmanager
import datetime
from email.utils import format_datetime
import os
from pathlib import Path
import plistlib
import re
import subprocess
import tempfile
from xml.sax.saxutils import escape, quoteattr

ROOT = Path(__file__).resolve().parents[1]
REPOSITORY = "https://github.com/williamhsu218/wmusic"
KEY_ACCOUNT = "com.willhsu.wmusic.local"
# SubjectPublicKeyInfo header of an Ed25519 key (RFC 8410), so OpenSSL can read
# the bare 32 bytes stored in SUPublicEDKey.
ED25519_SPKI = bytes.fromhex("302a300506032b6570032100")


def run(*args, **kwargs):
    result = subprocess.run([str(arg) for arg in args], capture_output=True, text=True, **kwargs)
    if result.returncode:
        raise SystemExit(f"{Path(str(args[0])).name} failed: {(result.stderr or result.stdout).strip()}")
    return result.stdout


@contextmanager
def mounted(dmg):
    with tempfile.TemporaryDirectory(prefix="wmusic-appcast.") as directory:
        run("/usr/bin/hdiutil", "attach", "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", directory, dmg)
        try:
            yield Path(directory)
        finally:
            run("/usr/bin/hdiutil", "detach", directory)


def version_key(version):
    return [int(part) for part in version.split(".")]


def minimum_system(app, info):
    """The highest macOS any bundled arm64 binary needs, not only the app's."""
    needed = [info["LSMinimumSystemVersion"]]
    for path in (app / "Contents").rglob("*"):
        if path.is_file() and not path.is_symlink() and "Mach-O" in run("/usr/bin/file", "-b", path):
            needed += re.findall(r"^\s+minos ([\d.]+)$", run("/usr/bin/otool", "-arch", "arm64", "-l", path), re.MULTILINE)
    return max(needed, key=version_key)


def release_notes(path):
    """What changed, without the title and the manual installation section."""
    text = path.read_text().split("\n## 安装", 1)[0]
    text = re.sub(r"\A# .*\n+", "", text).strip()
    if not text or "]]>" in text:
        raise SystemExit(f"No usable release notes in {path}")
    return text


def feed(info, minimum, dmg, signature, notes, download_url):
    version, build = info["CFBundleShortVersionString"], info["CFBundleVersion"]
    published = format_datetime(datetime.datetime.now(datetime.timezone.utc))
    return f"""<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
    <channel>
        <title>WMusic</title>
        <link>{REPOSITORY}/releases</link>
        <language>zh-Hans</language>
        <sparkle:bundleIdentifier>{escape(info["CFBundleIdentifier"])}</sparkle:bundleIdentifier>
        <item>
            <title>WMusic {escape(version)}</title>
            <link>{REPOSITORY}/releases</link>
            <pubDate>{published}</pubDate>
            <sparkle:version>{escape(build)}</sparkle:version>
            <sparkle:shortVersionString>{escape(version)}</sparkle:shortVersionString>
            <sparkle:minimumSystemVersion>{minimum}</sparkle:minimumSystemVersion>
            <sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>
            <description sparkle:format="markdown"><![CDATA[{notes}]]></description>
            <enclosure url={quoteattr(download_url)} length="{dmg.stat().st_size}" type="application/octet-stream" sparkle:edSignature="{signature}"/>
        </item>
    </channel>
</rss>
"""


def verify_with_app_key(public_key, dmg, signature):
    """Check the download against the key inside the app, not the Keychain's."""
    openssl = Path(run("brew", "--prefix", "openssl@3").strip()) / "bin/openssl"
    with tempfile.TemporaryDirectory(prefix="wmusic-appcast-key.") as directory:
        key, signed = Path(directory) / "key.der", Path(directory) / "signature"
        key.write_bytes(ED25519_SPKI + base64.b64decode(public_key))
        signed.write_bytes(base64.b64decode(signature))
        run(openssl, "pkeyutl", "-verify", "-pubin", "-keyform", "DER", "-inkey", key, "-rawin",
            "-in", dmg, "-sigfile", signed)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("dmg", type=Path)
    parser.add_argument("--notes", type=Path, help="Default: docs/releases/v<version>.md")
    parser.add_argument("--output", type=Path, default=ROOT / "dist/appcast.xml")
    parser.add_argument("--download-url", help="Default: the DMG's address in this version's GitHub release")
    parser.add_argument("--ed-key-file", type=Path, help="Isolated tests only; releases use the Keychain")
    args = parser.parse_args()
    derived_data = Path(os.environ.get("WMUSIC_DERIVED_DATA", ROOT / "player/DerivedData"))
    sign_update = derived_data / "SourcePackages/artifacts/sparkle/Sparkle/bin/sign_update"
    if not sign_update.is_file():
        raise SystemExit(f"Missing {sign_update}; build the app first")
    if args.output.exists():
        raise SystemExit(f"Output already exists: {args.output}")
    dmg = args.dmg.resolve(strict=True)
    with mounted(dmg) as volume:
        app = volume / "WMusic.app"
        info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
        minimum = minimum_system(app, info)
    version = info["CFBundleShortVersionString"]
    notes = release_notes(args.notes or ROOT / f"docs/releases/v{version}.md")
    url = args.download_url or f"{REPOSITORY}/releases/download/v{version}/{dmg.name}"
    key = ["--ed-key-file", args.ed_key_file] if args.ed_key_file else ["--account", KEY_ACCOUNT]

    signature = run(sign_update, *key, "-p", dmg).strip()
    verify_with_app_key(info["SUPublicEDKey"], dmg, signature)
    with tempfile.TemporaryDirectory(prefix="wmusic-appcast-feed.") as directory:
        draft = Path(directory) / "appcast.xml"
        draft.write_text(feed(info, minimum, dmg, signature, notes, url))
        run(sign_update, *key, draft)
        run(sign_update, *key, "--verify", draft)
        args.output.write_bytes(draft.read_bytes())
    print(f"Created {args.output}: WMusic {version} ({info['CFBundleVersion']}), macOS {minimum}+")


if __name__ == "__main__":
    main()
