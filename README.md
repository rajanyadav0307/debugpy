# lldb attach check on x86_64 (test branch, not for merging)

Checks debugpy's Linux attach-to-PID with lldb (`linuxAttachPreferLldb`, added in #2052) on x86_64,
using the published debugpy 1.8.22 wheel.

The suspected bug: when debugpy is imported, `debugpy/common/log.py` calls `platform.platform()`,
which runs `uname -p` as a child process. lldb stops its injection expression on that vfork
("Execution was interrupted, reason: vfork") and rolls the thread back, so the debug server never
starts and the target process usually crashes. gdb is not affected.

- `attach-adapter-test.sh`: VS Code-style attach through debugpy's adapter, then breakpoints on two threads.
  `PATCH_LOG=1` applies the proposed one-line fix (log `platform.system()` and `platform.release()` instead).
- `lldb-detail.sh`: lldb's own transcript of the injection.
- Results: the workflow's run summary.
