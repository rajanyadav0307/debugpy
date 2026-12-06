# Copyright (c) Microsoft Corporation. All rights reserved.
# Licensed under the MIT License. See LICENSE in the project root
# for license information.

"""Selection and build of the Linux native helper (attach_linux_<arch>.so)."""

import os
from pathlib import Path
import runpy
import shutil
import subprocess
import sys
from unittest import mock

import pytest
import pydevd_tracing

ROOT = Path(__file__).resolve().parents[3]
COMPILE_LINUX = (
    ROOT
    / "src/debugpy/_vendored/pydevd/pydevd_attach_to_process/linux_and_mac/compile_linux.sh"
)


@pytest.fixture(autouse=True)
def isolated_build_environment():
    # build_pydevd_binaries() sets PYDEVD_USE_CYTHON, which debuggees started by
    # later tests would inherit.
    with mock.patch.dict(os.environ):
        yield


@pytest.fixture
def linux_tracing(monkeypatch):
    monkeypatch.setattr(pydevd_tracing, "IS_WINDOWS", False)
    monkeypatch.setattr(pydevd_tracing, "IS_LINUX", True)
    monkeypatch.setattr(pydevd_tracing, "IS_MAC", False)

    def set_machine(machine, bits=True):
        monkeypatch.setattr(pydevd_tracing.platform, "machine", lambda: machine)
        monkeypatch.setattr(pydevd_tracing, "IS_64BIT_PROCESS", bits)

    return set_machine


@pytest.mark.parametrize(
    "machine, suffix",
    [("x86_64", "amd64"), ("aarch64", "aarch64"), ("arm64", "aarch64")],
)
def test_tracing_selects_linux_architecture(linux_tracing, machine, suffix):
    linux_tracing(machine)
    with mock.patch.object(pydevd_tracing.os.path, "exists", return_value=True):
        filename = pydevd_tracing.get_python_helper_lib_filename()
    assert filename is not None
    assert os.path.basename(filename) == f"attach_linux_{suffix}.so"


def test_tracing_missing_aarch64_helper_does_not_load_amd64(linux_tracing):
    linux_tracing("aarch64")
    with mock.patch.object(
        pydevd_tracing.os.path,
        "exists",
        side_effect=lambda path: not path.endswith("attach_linux_aarch64.so"),
    ):
        assert pydevd_tracing.get_python_helper_lib_filename() is None


def test_tracing_aarch64_32bit_process_is_unsupported(linux_tracing):
    linux_tracing("aarch64", bits=False)
    with mock.patch.object(pydevd_tracing.os.path, "exists", return_value=True):
        assert pydevd_tracing.get_python_helper_lib_filename() is None


@pytest.mark.parametrize(
    "machine, suffix", [("x86_64", "amd64"), ("aarch64", "aarch64")]
)
def test_build_helper_checks_the_linux_helper_for_the_machine(
    monkeypatch, machine, suffix
):
    module = runpy.run_path(str(ROOT / "build_attach_binaries.py"))
    monkeypatch.setattr(module["platform"], "system", lambda: "Linux")
    monkeypatch.setattr(module["platform"], "machine", lambda: machine)
    checked = []
    with mock.patch.object(
        module["os"].path,
        "exists",
        side_effect=lambda path: checked.append(os.path.basename(path)) or False,
    ):
        with mock.patch.object(module["os"], "system") as system:
            module["build_pydevd_binaries"](False)
    assert f"attach_linux_{suffix}.so" in checked
    assert system.call_args.args[0].endswith(
        os.path.join("linux_and_mac", "compile_linux.sh")
    )


@pytest.mark.skipif(
    sys.platform == "win32" or shutil.which("bash") is None, reason="needs bash"
)
@pytest.mark.parametrize(
    "machine, suffix",
    [
        ("x86_64", "amd64"),
        ("i686", "x86"),
        ("aarch64", "aarch64"),
        ("riscv64", "riscv64"),
    ],
)
def test_compile_linux_names_the_helper_after_the_machine(tmp_path, machine, suffix):
    # Fake uname and g++ record the output name instead of compiling.
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    (bin_dir / "uname").write_text(f"#!/bin/sh\necho {machine}\n")
    (bin_dir / "g++").write_text('#!/bin/sh\necho "$@" > "$GXX_ARGS"\n')
    for tool in bin_dir.iterdir():
        tool.chmod(0o755)
    args_file = tmp_path / "args"
    env = dict(
        os.environ,
        PATH=f"{bin_dir}{os.pathsep}{os.environ['PATH']}",
        GXX_ARGS=str(args_file),
    )
    subprocess.run(["bash", str(COMPILE_LINUX)], env=env, check=True)
    output = args_file.read_text().split()[-1]
    assert os.path.basename(output) == f"attach_linux_{suffix}.so"
