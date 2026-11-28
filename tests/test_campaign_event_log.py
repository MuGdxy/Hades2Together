"""Offline tests of Windows sharing denial on the Campaign evidence log."""

from contextlib import contextmanager, redirect_stdout
import ctypes
from ctypes import wintypes
import errno
from io import StringIO
import json
import os
from pathlib import Path
import stat
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools" / "campaign"))
from runner import EventLogOpenError, Journal, main, submit_intent


@contextmanager
def reader_sharing_only_reads(path):
    kernel = ctypes.WinDLL("kernel32", use_last_error=True)
    create = kernel.CreateFileW
    create.argtypes = (wintypes.LPCWSTR, wintypes.DWORD, wintypes.DWORD, wintypes.LPVOID,
                       wintypes.DWORD, wintypes.DWORD, wintypes.HANDLE)
    create.restype = wintypes.HANDLE
    close = kernel.CloseHandle
    close.argtypes = (wintypes.HANDLE,)
    close.restype = wintypes.BOOL
    # GENERIC_READ, FILE_SHARE_READ, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL.
    handle = create(str(path), 0x80000000, 1, None, 3, 0x80, None)
    if handle == ctypes.c_void_p(-1).value:
        raise ctypes.WinError(ctypes.get_last_error())

    def release():
        nonlocal handle
        if handle is not None:
            if not close(handle):
                raise ctypes.WinError(ctypes.get_last_error())
            handle = None

    try:
        yield release
    finally:
        release()


class CampaignEventLogTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.owner = {"runId": "fixture"}
        self.journal = Journal(self.root, self.owner)
        self.journal.add("driver")
        self.log = self.journal.path

    def events(self):
        return [json.loads(line) for line in self.log.read_bytes().splitlines()]

    @unittest.skipUnless(os.name == "nt", "Windows sharing semantics")
    def test_short_reader_allows_one_queue_record_and_one_dispatch(self):
        intent = {"request": "rfixture", "generation": "26", "token": "cfixture"}
        stage = Mock()
        stage.call.return_value = {"message": "queued env campaign rfixture 26 cfixture"}
        with reader_sharing_only_reads(self.log) as release:
            with self.assertRaises(PermissionError):
                self.log.open("ab").close()
            with patch("runner.time.sleep", side_effect=lambda _: release()) as pause:
                self.assertTrue(submit_intent(stage, self.journal, intent))
            pause.assert_called_once()
        stage.call.assert_called_once_with("env", "campaign", "rfixture", "26", "cfixture")
        self.assertEqual([(event["seq"], event["kind"]) for event in self.events()], [(1, "driver"), (2, "queue")])

    @unittest.skipUnless(os.name == "nt", "Windows sharing semantics")
    def test_short_reader_allows_recovery_of_partial_record(self):
        original = self.log.read_bytes()
        with self.log.open("ab") as file:
            file.write(b'{"seq":2')
        with reader_sharing_only_reads(self.log) as release:
            with self.assertRaises(PermissionError):
                self.log.open("r+b").close()
            with patch("runner.time.sleep", side_effect=lambda _: release()) as pause:
                recovered = Journal(self.root, self.owner)
            pause.assert_called_once()
        self.assertEqual(recovered.seq, 1)
        self.assertEqual(self.log.read_bytes(), original)
        recovered.add("driver")
        self.assertEqual([event["seq"] for event in self.events()], [1, 2])

    @unittest.skipUnless(os.name == "nt", "Windows read-only file attributes")
    def test_persistent_read_only_file_has_bounded_operation_specific_error(self):
        original = self.log.read_bytes()
        self.log.chmod(stat.S_IREAD)
        try:
            with patch("runner.time.sleep") as pause:
                with self.assertRaisesRegex(EventLogOpenError, "append.*Permission denied.*events.jsonl"):
                    self.journal.add("driver")
                with self.assertRaisesRegex(EventLogOpenError, "recovery.*Permission denied.*events.jsonl"):
                    Journal(self.root, self.owner)
            self.assertEqual(pause.call_count, 20)
            self.assertEqual(self.log.read_bytes(), original)
        finally:
            self.log.chmod(stat.S_IREAD | stat.S_IWRITE)

    def test_write_already_performed_is_not_retried_after_flush_failure(self):
        intent = {"request": "rfixture", "generation": "26", "token": "cfixture"}
        stage = Mock()
        stage.call.return_value = {"message": "queued env campaign rfixture 26 cfixture"}
        with patch("runner.os.fsync", side_effect=PermissionError(errno.EACCES, "Permission denied")) as flush:
            with self.assertRaises(PermissionError):
                submit_intent(stage, self.journal, intent)
        flush.assert_called_once()
        stage.call.assert_called_once()
        self.assertEqual([event["seq"] for event in self.events()], [1, 2])
        self.assertIn("rfixture", Journal(self.root, self.owner).queued)

    @unittest.skipUnless(os.name == "nt", "Windows sharing semantics")
    def test_cli_reports_append_denial_without_reopening_for_diagnostics(self):
        store = self.root / "campaign-store"
        argv = ["runner.py", "run", "proof", "--store", str(store)]

        def denied_drive(_, journal, version):
            with reader_sharing_only_reads(journal.path):
                journal.add("driver", codeVersion=version)

        with patch.object(sys, "argv", argv), patch("runner.drive", side_effect=denied_drive), \
                patch("runner.Stage") as stage, patch("runner.time.sleep") as pause, redirect_stdout(StringIO()) as out:
            self.assertEqual(main(), 2)
        self.assertEqual(pause.call_count, 10)
        self.assertRegex(out.getvalue(), "Campaign could not run: .*append.*Permission denied.*events.jsonl")
        journal = store / ".campaign" / "proof" / "events.jsonl"
        self.assertEqual([json.loads(line)["kind"] for line in journal.read_bytes().splitlines()], ["driver"])
        stage.return_value.__enter__.return_value.call.assert_not_called()


if __name__ == "__main__":
    unittest.main()
