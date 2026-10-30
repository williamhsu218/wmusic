#!/usr/bin/env python3
"""Pinned local signing identity and cross-version code-identity checks.

Only public certificate metadata is persisted. Private keys stay in Keychain.
An unavailable identity is an error; release builds never fall back to ad hoc.
"""
import argparse
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

BUNDLE_ID = "com.willhsu.wmusic.local"
CONFIG = Path.home() / "Library/Application Support/WMusicBuild/signing.json"
CERT_REQUIREMENTS = {
    "development": "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.1] exists and certificate leaf[field.1.2.840.113635.100.6.1.12] exists",
    "developer-id": "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists",
}


class SigningError(RuntimeError):
    pass


def run(*args):
    result = subprocess.run([str(x) for x in args], capture_output=True, text=True)
    if result.returncode:
        raise SigningError(result.stderr.strip() or f"{args[0]} failed ({result.returncode})")
    return result


def valid_identities():
    output = run("/usr/bin/security", "find-identity", "-v", "-p", "codesigning").stdout
    return {key.upper(): name for key, name in re.findall(r'\d+\) ([0-9A-Fa-f]{40}) "([^"]+)"', output)}


def load_config(path=CONFIG):
    try:
        config = json.loads(path.read_text())
    except FileNotFoundError:
        raise SigningError("No stable WMusic signing identity configured. Run script/signing_policy.py configure --identity CERTIFICATE_SHA1 after creating an Apple Development or Developer ID identity in Xcode.") from None
    if (config.get("version") != 1 or config.get("bundle_id") != BUNDLE_ID
            or config.get("mode") not in CERT_REQUIREMENTS
            or not re.fullmatch(r"[A-Z0-9]{10}", config.get("team_id", ""))
            or not re.fullmatch(r"[A-F0-9]{40}", config.get("identity_sha1", ""))):
        raise SigningError("Invalid WMusic signing configuration; refusing an implicit identity change")
    return config


def signature(path):
    path = Path(path).resolve()
    run("/usr/bin/codesign", "--verify", "--deep", "--strict", path)
    result = run("/usr/bin/codesign", "-dvv", "-r-", path)
    details = result.stderr + "\n" + result.stdout
    lines = details.splitlines()
    if f"Identifier={BUNDLE_ID}" not in lines:
        raise SigningError(f"Unexpected signing identifier: {path}")
    match = re.search(r"^(?:# )?designated => (.+)$", details, re.MULTILINE)
    if not match:
        raise SigningError("No designated code requirement")
    requirement = match.group(1)
    if "Signature=adhoc" in lines:
        return {"mode": "adhoc", "team_id": None, "requirement": requirement}
    team = re.search(r"^TeamIdentifier=([A-Z0-9]{10})$", details, re.MULTILINE)
    if not team or re.search(r"\bcdhash\b", requirement):
        raise SigningError("Signing identity is not stable across builds")
    for mode, rule in CERT_REQUIREMENTS.items():
        rule += f' and identifier "{BUNDLE_ID}" and certificate leaf[subject.OU] = "{team.group(1)}"'
        result = subprocess.run(["/usr/bin/codesign", "--verify", "--strict", "-R=" + rule, str(path)], capture_output=True)
        if result.returncode == 0:
            return {"mode": mode, "team_id": team.group(1), "requirement": requirement}
    raise SigningError("Expected an Apple-issued Mac development or Developer ID signature; a self-signed certificate does not provide a stable Keychain partition")


def configured_requirement(config=None):
    config = load_config() if config is None else config
    return (CERT_REQUIREMENTS[config["mode"]]
            + f' and identifier "{BUNDLE_ID}" and certificate leaf[subject.OU] = "{config["team_id"]}"')


def canonical_requirement(requirement):
    return run("/usr/bin/csreq", "-r", "=" + requirement, "-t").stdout.strip()


def check_configured(info, config=None, *, check_requirement=True):
    config = load_config() if config is None else config
    if info["mode"] != config["mode"] or info["team_id"] != config["team_id"]:
        raise SigningError("Candidate signing team/type differs from the pinned WMusic identity")
    if check_requirement and canonical_requirement(info["requirement"]) != canonical_requirement(configured_requirement(config)):
        raise SigningError("Candidate must use the pinned team/bundle requirement, without binding authorization to a particular certificate name or hash")


def check_update(previous, candidate, previous_info, candidate_info, *, fixture=False):
    """Validate before any installed app, database or rollback is moved."""
    old, new = previous_info, candidate_info
    if new["mode"] == "adhoc":
        if fixture and (old is None or old["mode"] == "adhoc"):
            return "fixture-adhoc"
        raise SigningError("Refusing an ad-hoc formal update: it would invalidate saved Keychain authorization. Configure stable signing first.")
    if old is None or old["mode"] == "adhoc":
        return "initial-stable-identity-migration"
    if (old["mode"], old["team_id"]) != (new["mode"], new["team_id"]):
        raise SigningError("Refusing a signing-team/type change; the existing formal app and rollback are preserved")
    # Compare actual requirements in both directions, not just app name/path.
    run("/usr/bin/codesign", "--verify", "--strict", "-R=" + old["requirement"], Path(candidate).resolve())
    run("/usr/bin/codesign", "--verify", "--strict", "-R=" + new["requirement"], Path(previous).resolve())
    return "continuous-stable-identity"


def configure(identity):
    identity = identity.upper()
    if identity not in valid_identities():
        raise SigningError("The selected certificate and private key are not a valid local signing identity")
    with tempfile.TemporaryDirectory(prefix="wmusic-signing-probe.") as tmp:
        probe = Path(tmp) / "WMusicSigningProbe"
        # Do not copy protected system file flags/xattrs into the scratch file.
        shutil.copyfile("/usr/bin/true", probe)
        probe.chmod(0o700)
        # Xcode/Apple's recommended small signing test. No real app is changed.
        run("/usr/bin/codesign", "--force", "--sign", identity,
            "--identifier", BUNDLE_ID, "--options", "runtime", "--timestamp=none", probe)
        info = signature(probe)
    if info["mode"] == "adhoc":
        raise SigningError("An ad-hoc identity cannot be configured for formal updates")
    config = {"version": 1, "bundle_id": BUNDLE_ID, "identity_sha1": identity,
              "mode": info["mode"], "team_id": info["team_id"]}
    if CONFIG.exists():
        check_configured(info, check_requirement=False)
    CONFIG.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    with tempfile.NamedTemporaryFile(mode="w", dir=CONFIG.parent, delete=False) as stream:
        json.dump(config, stream, indent=2)
        stream.write("\n")
        temporary = Path(stream.name)
    os.replace(temporary, CONFIG)
    print(f"Configured {info['mode']} signing. Public identity metadata: {CONFIG}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("status")
    commands.add_parser("requirement")
    setup = commands.add_parser("configure")
    setup.add_argument("--identity", required=True, help="SHA-1 shown by security find-identity -v -p codesigning")
    resolve = commands.add_parser("resolve")
    resolve.add_argument("--ad-hoc", action="store_true", help="Only for an isolated development candidate")
    inspect = commands.add_parser("inspect")
    inspect.add_argument("app", type=Path)
    validate = commands.add_parser("validate")
    validate.add_argument("app", type=Path)
    validate.add_argument("--expect-adhoc", action="store_true")
    args = parser.parse_args()
    if args.command == "status":
        print(json.dumps({"valid_identities": valid_identities(), "configured": CONFIG.exists()}, indent=2))
    elif args.command == "configure":
        configure(args.identity)
    elif args.command == "requirement":
        print("designated => " + configured_requirement())
    elif args.command == "resolve":
        if args.ad_hoc:
            print("-||adhoc")
        else:
            config = load_config()
            if config["identity_sha1"] not in valid_identities():
                raise SigningError("Configured signing identity is unavailable or expired. Renew/import it; ad-hoc fallback is disabled.")
            print("|".join(config[key] for key in ("identity_sha1", "team_id", "mode")))
    else:
        info = signature(args.app)
        if args.command == "validate":
            if args.expect_adhoc:
                if info["mode"] != "adhoc":
                    raise SigningError("Development candidate was expected to be ad hoc")
            else:
                check_configured(info)
        print(json.dumps(info, indent=2))


if __name__ == "__main__":
    try:
        main()
    except (SigningError, ValueError, OSError) as error:
        raise SystemExit(f"Signing check failed: {error}")
