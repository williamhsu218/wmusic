#!/usr/bin/env python3
"""Package the accepted Apple-signed app as a signed, unnotarized drag-install DMG.

Requires ds_store (for Finder layout) in the invoking Python environment.
The source app, installed app, user data and rollback are never modified.
"""
import argparse
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile

from ds_store import DSStore
import signing_policy


INSTALL_TEXT = """WMusic {version} ({build})

系统要求 / Requirements
Apple Silicon (arm64)，macOS 27 或更高版本。
Apple Silicon (arm64), macOS 27 or later.

安装 / Install
正常退出旧版 WMusic，将 WMusic.app 拖入 Applications 文件夹。
更新前请备份旧应用与曲库。安装包不包含音乐、曲库数据库或账号凭据。
Quit WMusic, then drag WMusic.app into Applications. Back up the previous
app and library before updating. No music, library database or credentials
are included. Bundled audio libraries do not require Homebrew at runtime.
请从 Applications 打开 WMusic；在本磁盘映像中直接运行时无法在线更新。
Open WMusic from Applications. It cannot update itself from this disk image.

首次打开 / First launch
本包使用 Apple Development 个人团队签名，尚未经过 Apple 公证。
macOS 可能阻止首次打开。确认下载来源后，请自行前往
系统设置 → 隐私与安全性，查看提示并决定是否允许打开。
This app is Apple Development signed and is not notarized by Apple.
macOS may block the first launch. After verifying the download source,
review the app in System Settings > Privacy & Security before allowing it.

https://github.com/williamhsu218/wmusic/releases
"""


def run(*args):
    subprocess.run([str(arg) for arg in args], check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, default=Path("dist/WMusic.app"))
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()
    app = args.app.resolve()
    info = signing_policy.signature(app)
    signing_policy.check_configured(info)
    config = signing_policy.load_config()
    if config["mode"] != "development":
        raise SystemExit("This local DMG workflow expects Apple Development signing; use the notarized distribution workflow for Developer ID")
    if config["identity_sha1"] not in signing_policy.valid_identities():
        raise SystemExit("Configured signing certificate is unavailable or expired")
    plist = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    version = plist["CFBundleShortVersionString"]
    build = plist["CFBundleVersion"]
    output = (args.output or Path(f"dist/WMusic-{version}-macos-arm64.dmg")).resolve()
    if output.exists():
        raise SystemExit(f"Output already exists: {output}")
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="wmusic-dmg.") as temporary:
        stage = Path(temporary) / "stage"
        stage.mkdir()
        run("/usr/bin/ditto", app, stage / "WMusic.app")
        os.symlink("/Applications", stage / "Applications")
        (stage / "INSTALL.txt").write_text(INSTALL_TEXT.format(version=version, build=build))
        with DSStore.open(str(stage / ".DS_Store"), "w+") as store:
            store["."]["vstl"] = ("type", b"icnv")
            store["."]["bwsp"] = {
                "WindowBounds": "{{200, 160}, {640, 430}}",
                "ShowStatusBar": False, "ShowToolbar": False,
                "ShowPathbar": False, "ShowSidebar": False,
                "ContainerShowSidebar": False, "SidebarWidth": 0,
            }
            store["."]["icvp"] = {
                "viewOptionsVersion": 1, "backgroundType": 1,
                "backgroundColorRed": 0.98, "backgroundColorGreen": 0.98,
                "backgroundColorBlue": 0.98, "gridOffsetX": 0.0,
                "gridOffsetY": 0.0, "gridSpacing": 100.0,
                "arrangeBy": "none", "iconSize": 96.0, "textSize": 13.0,
                "labelOnBottom": True, "showItemInfo": False,
                "showIconPreview": True,
            }
            for name, position in [("WMusic.app", (180, 150)),
                                   ("Applications", (460, 150)),
                                   ("INSTALL.txt", (320, 250))]:
                store[name]["Iloc"] = position
        run("/usr/bin/hdiutil", "create", "-volname", f"WMusic {version}",
            "-srcfolder", stage, "-format", "UDZO", "-imagekey", "zlib-level=9",
            "-fs", "HFS+", output)
    run("/usr/bin/codesign", "--sign", config["identity_sha1"], "--timestamp", output)
    run("/usr/bin/codesign", "--verify", "--strict", output)
    run("/usr/bin/hdiutil", "verify", output)
    print(f"Created {output}\nApple Development signed; not notarized.")


if __name__ == "__main__":
    main()
