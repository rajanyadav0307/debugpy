#!/bin/bash
# lldb attach-to-PID with lldb's full transcript, to see where it stops.
# docker run --rm --platform linux/arm64 --cap-add=SYS_PTRACE -v <wheels>:/wheels:ro \
#   -v <this file>:/run.sh:ro [-e PATCH_LOG=1] python:3.X bash /run.sh [stock]
# "stock": debugpy 1.8.22 from PyPI. PATCH_LOG=1: the proposed log.py fix (see attach-adapter-test.sh).
# Uses "debugpy --connect" (as VS Code's adapter does) to a plain socket, so only injection is tested.
set -u
export DEBIAN_FRONTEND=noninteractive PIP_DISABLE_PIP_VERSION_CHECK=1 PIP_ROOT_USER_ACTION=ignore
export PYDEVD_DISABLE_FILE_VALIDATION=1
apt-get update -qq >/dev/null && apt-get install -y -qq lldb >/dev/null 2>&1
PYV=$(python -c 'import sys; print("cp%d%d" % sys.version_info[:2])')
if [ "${1:-}" = stock ]; then pip install -q debugpy==1.8.22; else pip install -q /wheels/*-$PYV-$PYV-*.whl; fi
D=$(python -c 'import debugpy, os; print(os.path.dirname(debugpy.__file__))')
if [ -n "${PATCH_LOG:-}" ]; then
    sed -i 's/platform.platform(),/platform.system() + " " + platform.release(),/' "$D/common/log.py"
    echo "== proposed log.py fix applied"
fi
echo "== $(uname -m), Python $(python --version | cut -d' ' -f2), debugpy $(python -c 'import debugpy; print(debugpy.__version__)'), $(lldb --version | head -1)"
echo "== attach helpers in the wheel: $(cd "$D/_vendored/pydevd/pydevd_attach_to_process" && ls attach_linux_*.so | tr '\n' ' ')"
cat > /tmp/target.py <<'EOF'
import time
while True: time.sleep(0.05)
EOF
python /tmp/target.py > /tmp/target.out 2>&1 &
PID=$!
python -c "import socket, time; t0 = time.time(); s = socket.socket(); s.bind(('127.0.0.1', 5679)); s.listen(); c = s.accept(); print('== debug server connected back after %.1f s' % (time.time() - t0), flush=True); time.sleep(5)" &
sleep 1
T0=$(date +%s.%N)
python -m debugpy --connect 127.0.0.1:5679 --linux-attach-prefer-lldb --pid $PID > /tmp/attach.out 2>&1
echo "== debugpy --pid took $(python -c "print(round($(date +%s.%N) - $T0, 1))") s"
sleep 2
echo "== lldb transcript (debugpy --pid output):"
grep -E "^\(lldb\)|^Using |error|interrupted|returned to the state|^success" /tmp/attach.out | cut -c1-180
echo "== target still running: $(kill -0 $PID 2>/dev/null && echo yes || echo no)"
grep -m2 -E "Error|Traceback" /tmp/target.out | sed 's/^/   target: /'
kill $PID 2>/dev/null
