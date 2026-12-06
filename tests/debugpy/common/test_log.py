# Copyright (c) Microsoft Corporation. All rights reserved.
# Licensed under the MIT License. See LICENSE in the project root
# for license information.

import subprocess
import sys

import pytest


# On Windows, lldb is not used, and on Python 3.10 and 3.11 platform.uname() itself
# runs "ver" as a child process.
@pytest.mark.skipif(sys.platform == "win32", reason="lldb is not used on Windows")
def test_import_starts_no_child_process():
    # When attaching to a PID with lldb on Linux, the injected code runs inside an lldb
    # expression, and lldb aborts that expression if the process starts a child process
    # (vfork). So the imports done by attach_pid_injected.py must not start one; for
    # example, platform.platform() runs "uname -p".
    code = "\n".join(
        [
            "import subprocess",
            "def fail(self, args, *rest, **kwargs):",
            "    raise AssertionError('child process started: %r' % (args,))",
            "subprocess.Popen.__init__ = fail",
            "import debugpy",
            "import debugpy.server",
            "from debugpy.common import json, log",
            "import pydevd",
        ]
    )
    result = subprocess.run(
        [sys.executable, "-c", code], capture_output=True, text=True
    )
    assert result.returncode == 0, result.stderr
