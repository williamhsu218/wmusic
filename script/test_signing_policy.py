import importlib.util
from contextlib import closing
from pathlib import Path
import plistlib
import sqlite3
import subprocess
import tempfile
import unittest
from unittest.mock import patch

SPEC = importlib.util.spec_from_file_location("signing_policy", Path(__file__).with_name("signing_policy.py"))
policy = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(policy)


class SigningPolicyTests(unittest.TestCase):
    def stable(self, team="TESTTEAM01", mode="development"):
        return {"mode": mode, "team_id": team, "requirement": policy.configured_requirement({"mode": mode, "team_id": team})}

    def test_formal_update_cannot_fall_back_to_adhoc(self):
        adhoc = {"mode": "adhoc", "team_id": None, "requirement": 'cdhash H"1234"'}
        for old in (None, adhoc, self.stable()):
            with self.subTest(old=old), self.assertRaises(policy.SigningError):
                policy.check_update("old", "new", old, adhoc)

    def test_fixture_does_not_allow_stable_identity_downgrade(self):
        adhoc = {"mode": "adhoc", "team_id": None, "requirement": 'cdhash H"1234"'}
        with self.assertRaises(policy.SigningError):
            policy.check_update("old", "new", self.stable(), adhoc, fixture=True)
        self.assertEqual(policy.check_update("old", "new", adhoc, adhoc, fixture=True), "fixture-adhoc")

    def test_identity_or_distribution_channel_change_is_rejected(self):
        for new in (self.stable(team="OTHERTEAM1"), self.stable(mode="developer-id")):
            with self.subTest(new=new), patch.object(policy, "run") as command:
                with self.assertRaises(policy.SigningError):
                    policy.check_update("old", "new", self.stable(), new)
                command.assert_not_called()

    def test_same_team_still_requires_bidirectional_signature_validation(self):
        old, new = self.stable(), self.stable()
        new["requirement"] += ' and certificate leaf[subject.OU] = "TESTTEAM01"'
        with patch.object(policy, "run") as command:
            self.assertEqual(policy.check_update("old", "new", old, new), "continuous-stable-identity")
            self.assertEqual(command.call_count, 2)
            self.assertIn("-R=" + old["requirement"], command.call_args_list[0].args)
            self.assertIn("-R=" + new["requirement"], command.call_args_list[1].args)
        with patch.object(policy, "run", side_effect=policy.SigningError("requirement failed")):
            with self.assertRaises(policy.SigningError):
                policy.check_update("old", "new", old, new)

    def test_first_certificate_migration_is_explicitly_distinguished(self):
        self.assertEqual(policy.check_update("old", "new", {"mode": "adhoc"}, self.stable()), "initial-stable-identity-migration")

    def test_missing_configuration_is_an_error(self):
        with tempfile.TemporaryDirectory() as directory:
            with self.assertRaises(policy.SigningError):
                policy.load_config(Path(directory) / "missing.json")

    def test_candidate_must_match_pinned_team_and_kind(self):
        config = {"mode": "development", "team_id": "TESTTEAM01"}
        policy.check_configured(self.stable(), config)
        with self.assertRaises(policy.SigningError):
            policy.check_configured(self.stable(team="OTHERTEAM1"), config)

    def test_certificate_specific_requirement_cannot_replace_team_identity(self):
        info = self.stable()
        info["requirement"] += ' and certificate leaf[subject.CN] = "Specific certificate"'
        with self.assertRaises(policy.SigningError):
            policy.check_configured(info, {"mode": "development", "team_id": "TESTTEAM01"})

    @unittest.skipUnless(Path("/usr/bin/codesign").exists(), "macOS signing tools required")
    def test_real_changed_binaries_have_different_adhoc_identities(self):
        with tempfile.TemporaryDirectory(prefix="wmusic-signing-test.") as directory:
            binaries = []
            for version in (1, 2):
                source = Path(directory) / f"v{version}.c"
                binary = Path(directory) / f"v{version}"
                source.write_text(f"int main(void) {{ return {version}; }}\n")
                subprocess.run(["xcrun", "clang", str(source), "-o", str(binary)], check=True, capture_output=True)
                subprocess.run(["codesign", "--force", "--sign", "-", "--identifier", policy.BUNDLE_ID, str(binary)], check=True, capture_output=True)
                binaries.append(binary)
            old, new = (policy.signature(x) for x in binaries)
            self.assertNotEqual(old["requirement"], new["requirement"])
            self.assertEqual(new["mode"], "adhoc")
            with self.assertRaises(policy.SigningError):
                policy.check_update(*binaries, old, new)

    @unittest.skipUnless(Path("/usr/bin/codesign").exists(), "macOS signing tools required")
    def test_real_installer_preserves_fixture_database_and_one_rollback(self):
        with tempfile.TemporaryDirectory(prefix="wmusic-install-fixture.") as directory:
            root = Path(directory)
            (root / ".wmusic-install-fixture").write_text("WMusic install fixture\n")
            installed = root / "Applications/WMusic.app"
            candidate = root / "dist/WMusic.app"
            entitlement = root / "sandbox.plist"
            entitlement.write_bytes(plistlib.dumps({"com.apple.security.app-sandbox": True}))
            for version, app in enumerate((installed, candidate), start=1):
                binary = app / "Contents/MacOS/WMusic"
                binary.parent.mkdir(parents=True)
                source = root / f"v{version}.c"
                source.write_text(f"int main(void) {{ return {version}; }}\n")
                subprocess.run(["xcrun", "clang", str(source), "-o", str(binary)], check=True, capture_output=True)
                (app / "Contents/Info.plist").write_bytes(plistlib.dumps({
                    "CFBundleIdentifier": policy.BUNDLE_ID, "CFBundleExecutable": "WMusic",
                    "CFBundlePackageType": "APPL", "CFBundleVersion": str(version),
                    "CFBundleShortVersionString": f"1.0.{version}",
                }))
                subprocess.run(["codesign", "--force", "--sign", "-", "--entitlements", str(entitlement), str(app)], check=True, capture_output=True)
            old = (installed / "Contents/MacOS/WMusic").read_bytes()
            new = (candidate / "Contents/MacOS/WMusic").read_bytes()
            database = root / f"Library/Containers/{policy.BUNDLE_ID}/Data/Library/Application Support/WMusic/library.sqlite"
            database.parent.mkdir(parents=True)
            connection = sqlite3.connect(database)
            connection.execute("create table fixture (name text)")
            connection.execute("insert into fixture values ('preserve me')")
            connection.commit()
            connection.close()
            script = Path(__file__).with_name("install_local_app.sh")
            command = ["bash", str(script), "--fixture-root", str(root)]
            result = subprocess.run(command, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            rollback = root / ".build-logs/install-backups/current-rollback"
            self.assertEqual((installed / "Contents/MacOS/WMusic").read_bytes(), new)
            self.assertEqual((rollback / "WMusic.app/Contents/MacOS/WMusic").read_bytes(), old)
            for path in (database, rollback / "library.sqlite"):
                with closing(sqlite3.connect(path)) as connection:
                    self.assertEqual(connection.execute("select * from fixture").fetchall(), [("preserve me",)])
            before = (rollback / "installation.json").read_bytes()
            repeated = subprocess.run(command, capture_output=True, text=True)
            self.assertEqual(repeated.returncode, 0, repeated.stderr)
            self.assertIn("Already current", repeated.stdout)
            self.assertEqual(before, (rollback / "installation.json").read_bytes())


if __name__ == "__main__":
    unittest.main()
