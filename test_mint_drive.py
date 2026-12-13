"""Testes locais do código distribuído pelo instalador."""
import importlib.util
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch, Mock


class MintDriveTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        directory = tempfile.TemporaryDirectory()
        cls.addClassCleanup(directory.cleanup)
        source = Path(directory.name) / "source"
        installer = Path(__file__).with_name("instalar_google_drive_mint.sh")
        subprocess.run(["bash", installer, "--extract", source], check=True)
        for file in source.glob("*.py"):
            compile(file.read_bytes(), str(file), "exec")
        spec = importlib.util.spec_from_file_location("mint_drive", source / "mint_drive.py")
        cls.core = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(cls.core)

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.account = dict(slug="demo", mount=str(self.root / "mount"), cache=str(self.root / "cache"))
        config = patch.multiple(self.core, BASE=self.root / "config",
                                load_settings=Mock(return_value=self.account),
                                list_accounts=Mock(return_value=[self.account]))
        config.start()
        self.addCleanup(config.stop)

    def test_preserve_nonempty_directory(self):
        mount = Path(self.account["mount"])
        mount.mkdir()
        (mount / "example").touch()
        mount.chmod(0o750)
        with patch.object(self.core, "_rclone_processes", return_value=[]):
            with self.assertRaises(self.core.DriveError):
                self.core.prepare_mount(self.account)
        self.assertEqual(mount.stat().st_mode & 0o777, 0o750)

    def test_block_cache_alias_and_root_copy(self):
        cache = Path(self.account["cache"])
        cache.mkdir()
        alias = self.root / "alias"
        alias.symlink_to(cache)
        for source, dest in [("folder", alias), ("./.", self.root)]:
            with self.assertRaises(self.core.DriveError):
                self.core.offline_copy("demo", source, dest)
        self.assertFalse(list(cache.iterdir()))

    def test_recheck_before_unmount(self):
        with patch.object(self.core, "mount_info", return_value=True), \
             patch.object(self.core, "managed_mount", side_effect=[True, False]), \
             patch.object(self.core, "_clean_queue"), patch.object(self.core, "WRITE_BACK", -1), \
             patch.object(self.core, "run", return_value=Mock(returncode=1, stdout="")) as run:
            with self.assertRaisesRegex(self.core.DriveError, "montagem mudou"):
                self.core.safe_stop("demo")
            self.assertEqual(run.call_count, 1)
            self.assertEqual(run.call_args.args[0][0], "fuser")

    def test_start_only_stopped_accounts(self):
        self.core.list_accounts.return_value = [self.account, dict(slug="other")]
        with patch.object(self.core, "managed_mount", side_effect=[True, False]), \
             patch.object(self.core, "start_account") as start, patch.object(self.core, "_auto_probe") as probe:
            self.core.prepare_accounts()
            start.assert_called_once_with("other")
            self.assertEqual(probe.call_count, 2)
