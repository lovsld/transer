"""S5 item 6: ONE external-command runner for every converter.

The converters used to call subprocess.run directly: a cancel could not
reach a running command (yt-dlp's ffmpeg child outlived the task),
several calls had no timeout at all (pandoc, ffmpeg, pdftotext), and
killing the direct child left the grandchildren running. This module
gives every converter call the same guarantees:

- cancel (options["_cancel"], a threading.Event) is polled while the
  command runs; on cancel the whole PROCESS GROUP gets SIGTERM → SIGKILL
  and Cancelled is raised. start_new_session makes the command its own
  group leader, so the group kill reaches every descendant (yt-dlp
  spawning ffmpeg & co is covered — PLAN: 必须按进程组结束).
- timeout: a wall-clock cap; on expiry the group is killed and a readable
  ConverterError is raised.
- output is collected while the command runs (communicate() is called in
  bounded slices so cancel and timeout are checked between them), so a
  command producing megabytes — chrome --dump-dom, pdftotext on a large
  PDF — cannot deadlock the runner. The partial output carried by each
  TimeoutExpired is deliberately DISCARDED: measured on CPython 3.13
  (text and binary alike), the final communicate() re-delivers everything
  it has buffered, so accumulating the partials would double-count.
- temporary directories stay the callers' business (each converter owns
  one and cleans it up in a finally); what this module guarantees is that
  when it returns — normally, cancelled or timed out — no process it
  started is left behind.
"""
import os
import signal
import subprocess
import time

from .registry import Cancelled, ConverterError

_POLL_SECONDS = 0.05


def run(cmd, *, cancel=None, timeout=None):
    """Run `cmd` to completion; returns a subprocess.CompletedProcess.

    Raises Cancelled when the task was cancelled mid-run and ConverterError
    on timeout. A non-zero exit is NOT an error here — the caller inspects
    returncode/stderr exactly as before.
    """
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            text=True, start_new_session=True)
    deadline = None if timeout is None else time.monotonic() + timeout
    try:
        while True:
            if cancel is not None and cancel.is_set():
                _kill_group(proc)
                raise Cancelled()
            try:
                out, err = proc.communicate(timeout=_POLL_SECONDS)
                return subprocess.CompletedProcess(
                    cmd, proc.returncode, out or "", err or "")
            except subprocess.TimeoutExpired:
                # Partial output rides on the exception and is dropped —
                # the final communicate() returns the full output (measured).
                if deadline is not None and time.monotonic() > deadline:
                    _kill_group(proc)
                    raise ConverterError(
                        f"command timed out after {timeout}s: "
                        f"{os.path.basename(str(cmd[0]))}")
    finally:
        if proc.poll() is None:
            _kill_group(proc)
            try:
                proc.wait(timeout=5)
            except Exception:
                pass


def _kill_group(proc):
    """Terminate the whole process group, then kill whatever is left."""
    def _sig(sig):
        try:
            os.killpg(os.getpgid(proc.pid), sig)
        except (ProcessLookupError, PermissionError, OSError):
            try:
                proc.send_signal(sig)
            except Exception:
                pass

    _sig(signal.SIGTERM)
    try:
        proc.wait(timeout=2)
        return
    except Exception:
        pass
    _sig(signal.SIGKILL)
    try:
        proc.wait(timeout=5)
    except Exception:
        pass