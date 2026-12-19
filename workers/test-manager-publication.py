# The task that passes the launcher's check must be the one that both critics accepted
import hashlib
import os
import runpy
import subprocess
import sys
import tempfile
import threading
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import Annotated
from unittest.mock import patch

publisher, approval, reader = sys.argv[1:]
sys.argv = [publisher, approval, "unused", "256", "main"]
program = runpy.run_path(publisher)
publish = program["publish"]
refused = (ValueError, OSError, program["approval"]["Refused"])
header = "branch: b1\nname: item\nrole: implementer\n"
original = header + "test:sum\ntest:\tsecond\n\noriginal"
digest = hashlib.sha256(original.encode()).hexdigest()


class PublicationTest(unittest.TestCase):
    def setUp(self):
        # Every refusal has a fresh target so an unrelated overwrite refusal cannot make a test pass
        _temporary_ = tempfile.TemporaryDirectory()
        self.addCleanup(_temporary_.cleanup)
        self.root = Path(_temporary_.name)
        self.fd = os.open(self.root, os.O_DIRECTORY)
        self.addCleanup(os.close, self.fd)
        self.folder = self.root / "b1"
        self.target = self.folder / "item.md"
        self.receipt = self.folder / f".item.review.{digest}"

    def launch(
        self,
        content: Annotated[str | None, "Exact task to expect, or None for a refused start"],
    ):
        _copy_ = self.root / "copy"
        _copy_.unlink(missing_ok=True)
        _run_ = subprocess.run([sys.executable, "-I", reader, self.root, "b1/item.md", "256", _copy_, "--reviewed", *header.splitlines()], capture_output=True)
        if (content is None):
            self.assertEqual(_run_.returncode, 3)
            self.assertFalse(_copy_.exists())
            return
        self.assertEqual(_run_.returncode, 0, _run_.stderr)
        self.assertEqual(_copy_.read_bytes(), content.encode())

    def testContract(self):
        for _branch_ in ("manager", "archive", "plain", "old", "instructions", "main", "..", "-x", "a" * 49):
            _task_ = original.replace("b1", _branch_)
            with self.assertRaises(refused):
                publish(self.fd, _task_, _task_)
        for _bad_ in ("test: -bad selector\nBody", "test:sum", "test:\nBody", "x" * 256, "Body\x00", "test: a b\nBody"):
            with self.assertRaises(refused):
                publish(self.fd, header + _bad_, header + _bad_)
        for _changed_ in (original.replace("sum", "other"), original.replace("second", "sum"), original.replace("item", "x"), original.replace("implementer", "reviewer")):
            with self.assertRaises(refused):
                publish(self.fd, original, _changed_)
        self.assertFalse(self.target.exists())
        self.assertEqual(publish(self.fd, original, original)["hash"], digest)
        self.launch(original)

    def testIdentity(self):
        # The dataset helper reserves knowledge. Git decides which refs the two checkouts can use
        for _branch_, _name_ in (("knowledge", "item"), ("a..b", "item"), ("b.lock", "item"), ("end.", "item"), ("b1", "bad..ref"), ("b1", "bad.lock"), ("b1", "end."), ("HEAD", "item"), ("b1", "HEAD"), ("FETCH_HEAD", "item"), ("valid-branch", "item.v2")):
            _task_ = original.replace("b1", _branch_).replace("item", _name_)
            _refs_ = (_branch_, f"worker/{_branch_}/{_name_}")
            _valid_ = all((subprocess.run(["git", "check-ref-format", "--branch", _ref_], capture_output=True).returncode == 0) for _ref_ in _refs_)
            if (_valid_ and (_branch_ != "knowledge")):
                publish(self.fd, _task_, _task_)
                self.assertEqual((self.root / _branch_ / f"{_name_}.md").read_text(), _task_)
                continue
            for _draft_, _content_ in ((_task_, _task_), (_task_, original), (original, _task_)):
                with self.subTest(branch=_branch_, name=_name_), self.assertRaisesRegex(ValueError, "reserved branch|Git"):
                    publish(self.fd, _draft_, _content_)
            self.assertEqual(list(self.root.iterdir()), [])

    def testLegacyAndMissing(self):
        self.folder.mkdir()
        self.target.write_text(original)
        self.launch(None)
        publish(self.fd, original, original)
        self.launch(original)
        self.receipt.unlink()
        self.launch(None)
        self.receipt.write_text(original)
        self.launch(None)
        self.receipt.unlink()
        self.receipt.symlink_to(self.target)
        self.launch(None)
        self.receipt.unlink()
        publish(self.fd, original, original)
        self.target.write_text(original + " altered")
        self.launch(None)

    def testLinksAndChangedFolder(self):
        self.folder.symlink_to(self.root)
        with self.assertRaises(OSError):
            publish(self.fd, original, original)
        self.folder.unlink()
        self.folder.mkdir()
        self.target.symlink_to(self.root / "outside")
        with self.assertRaises(OSError):
            publish(self.fd, original, original)
        self.assertFalse((self.root / "outside").exists())
        self.target.unlink()
        _lock_ = program["fcntl"].flock

        def swap(*args):
            _lock_(*args)
            self.folder.rename(self.root / "old")
            self.folder.mkdir()

        with patch("fcntl.flock", swap), self.assertRaisesRegex(ValueError, "folder changed"):
            publish(self.fd, original, original)
        self.assertFalse(self.target.exists())
        self.assertFalse((self.root / "old/item.md").exists())

    def testChangedAtCommit(self):
        publish(self.fd, original, original)
        _link_ = os.link

        def swap(*args, **kwargs):
            _link_(*args, **kwargs)
            self.target.unlink()
            self.target.write_text(original + " exchanged")

        with patch("os.link", swap), self.assertRaisesRegex(ValueError, "task changed"):
            publish(self.fd, original, original + " new", digest)
        self.assertEqual(self.target.read_text(), original + " exchanged")
        self.launch(None)

    def testInterruptedReplacement(self):
        publish(self.fd, original, original)
        with patch("os.replace", side_effect=OSError("forced final rename failure")), self.assertRaisesRegex(OSError, "forced"):
            publish(self.fd, original, original + " new", digest)
        self.launch(original)
        self.assertEqual(set(self.folder.iterdir()), {self.target, self.receipt})
        publish(self.fd, original, original + " retry", digest)
        self.launch(original + " retry")

    def testInterruptedRetry(self):
        # Exit without running any cleanup after creating the new receipt but before the task rename
        publish(self.fd, original, original)
        _next_ = original + " new"
        _child_ = os.fork()
        if not _child_:
            with patch("os.replace", side_effect=lambda *args, **kwargs: os._exit(73)):
                publish(self.fd, original, _next_, digest)
            os._exit(1)
        self.assertEqual(os.waitstatus_to_exitcode(os.waitpid(_child_, 0)[1]), 73)
        self.launch(original)
        publish(self.fd, original, _next_, digest)
        self.launch(_next_)
        self.assertEqual(len(list(self.folder.iterdir())), 2)

    def testRestoredCopy(self):
        publish(self.fd, original, original)
        self.target.unlink()
        self.target.write_text(original)
        _inode_ = self.target.stat().st_ino
        self.launch(None)
        publish(self.fd, original, original)
        self.assertEqual(self.target.stat().st_ino, _inode_)
        self.launch(original)
        # Never follow a conflicting symlink or use its referent as a review receipt
        self.receipt.unlink()
        _outside_ = self.root / "other"
        _outside_.write_text("unrelated")
        self.receipt.symlink_to(_outside_)
        with self.assertRaisesRegex(ValueError, "receipt"):
            publish(self.fd, original, original)
        self.assertEqual(_outside_.read_text(), "unrelated")
        self.launch(None)

    def testCompetingManagers(self):
        # Different opens of the directory take independent flock locks, even in the same process
        publish(self.fd, original, original)
        _ready_ = threading.Barrier(2)

        def compete(value: Annotated[str, "Replacement from the same original"]):
            _ready_.wait(timeout=10)
            try:
                publish(self.fd, original, value, digest)
                return value
            except ValueError as _error_:
                self.assertIn("current task", str(_error_))
                return None

        with ThreadPoolExecutor(2) as _pool_:
            _winners_ = list(filter(None, _pool_.map(compete, [original + " A", original + " B"])))
        self.assertEqual(len(_winners_), 1)
        self.launch(_winners_[0])
        self.assertFalse(self.receipt.exists())


if (__name__ == "__main__"):
    unittest.main(argv=[__file__], verbosity=2)
