import hashlib
import importlib.util
import json
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch


spec = importlib.util.spec_from_file_location("build_local", Path(__file__).resolve().parents[1] / "build-local.py")
build_local = importlib.util.module_from_spec(spec)
spec.loader.exec_module(build_local)


class BuildLocalTests(unittest.TestCase):
    def test_stable_compatible_tags_use_the_peeled_commit(self):
        refs = "\n".join([
            f"{'a' * 40}\trefs/tags/v4.3.10",
            f"{'b' * 40}\trefs/tags/v4.3.10^{{}}",
            f"{'c' * 40}\trefs/tags/v4.3.9",
            f"{'d' * 40}\trefs/tags/v4.5.0-rc.1",
            f"{'e' * 40}\trefs/tags/v5.0.0",
        ])
        self.assertEqual(build_local.latest_converter_tag(refs, 4), ((4, 3, 10), "b" * 40))

    def test_failed_resolution_restores_project_lock_and_notice(self):
        with tempfile.TemporaryDirectory() as directory:
            project = Path(directory) / "project.pbxproj"
            lock = Path(directory) / "Package.resolved"
            notice = Path(directory) / "NOTICE.txt"
            revision = "a" * 40
            project.write_text(f'repositoryURL = "{build_local.CONVERTER}"; requirement = {{kind = revision; revision = {revision}; }};')
            lock.write_text("before")
            notice.write_text(f"Version: 4.3.0\nRevision: {revision}\n")
            originals = {path: path.read_bytes() for path in (project, lock, notice)}

            def fail_resolution(*args, **kwargs):
                lock.write_text("partly rewritten")
                raise subprocess.CalledProcessError(1, args[0])

            with patch.multiple(build_local, PROJECT_FILE=project, LOCK=lock, NOTICE=notice), \
                patch.object(build_local.subprocess, "check_output", return_value=f"{'b' * 40}\trefs/tags/v4.3.2"), \
                patch.object(build_local.subprocess, "run", side_effect=fail_resolution):
                with self.assertRaises(subprocess.CalledProcessError):
                    build_local.refresh_converter(["xcodebuild"])
            self.assertEqual({path: path.read_bytes() for path in originals}, originals)

    def test_plugin_validation_falls_back_to_xcode_if_reviewed_code_changes(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            checkout = root / "SafariConverterLib"
            checkout.mkdir()
            plugin = checkout / "plugin.swift"
            plugin.write_bytes(b"reviewed")
            lock = root / "Package.resolved"
            lock.write_text(json.dumps({"pins": [{"location": build_local.CONVERTER}]}))
            review = {"plugin.swift": hashlib.sha256(b"reviewed").hexdigest()}
            with patch.multiple(build_local, LOCK=lock, REVIEWED_CONVERTER_BUILD_FILES=review):
                self.assertEqual(build_local.reviewed_plugin_flags(root), ["-skipPackagePluginValidation"])
                plugin.write_bytes(b"changed")
                self.assertEqual(build_local.reviewed_plugin_flags(root), [])
