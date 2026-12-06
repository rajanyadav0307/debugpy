#!/bin/bash
# Attach-to-PID the way VS Code does it: a DAP client asks debugpy's adapter to attach to a PID.
# The adapter runs "debugpy --connect <adapter> --pid <pid>", so the injected code connects back.
# docker run --rm --platform linux/arm64 --cap-add=SYS_PTRACE -v <wheels>:/wheels:ro \
#   -v <this file>:/run.sh:ro [-e INJECTOR=lldb] [-e PREFER_LLDB=1] python:3.X bash /run.sh [stock]
# INJECTOR: the one tool installed (gdb or lldb), so there is nothing else to fall back to.
# PREFER_LLDB=1 sends "linuxAttachPreferLldb": true, as VS Code's launch.json option does.
# "stock" installs debugpy 1.8.22 from PyPI instead of the wheel in /wheels.
# DEBUGPY_ARGS: extra debugpy switches sent as "debugpyArgs", e.g. --disable-sys-remote-exec on 3.14+.
# PATCH_LOG=1 tries the proposed upstream fix: debugpy/common/log.py stops calling platform.platform(),
#   which runs "uname -p" as a child process when debugpy is imported (lldb aborts injection on it).
set -u
export DEBIAN_FRONTEND=noninteractive PIP_DISABLE_PIP_VERSION_CHECK=1 PIP_ROOT_USER_ACTION=ignore
export PYDEVD_DISABLE_FILE_VALIDATION=1
INJECTOR=${INJECTOR:-gdb}
apt-get update -qq >/dev/null && apt-get install -y -qq "$INJECTOR" >/dev/null 2>&1
PYV=$(python -c 'import sys; print("cp%d%d" % sys.version_info[:2])')
if [ "${1:-}" = stock ]; then
    pip install -q debugpy==1.8.22
else
    pip install -q /wheels/*-$PYV-$PYV-*.whl
fi
if [ -n "${PATCH_LOG:-}" ]; then
    L=$(python -c 'import debugpy, os; print(os.path.join(os.path.dirname(debugpy.__file__), "common", "log.py"))')
    sed -i 's/platform.platform(),/platform.system() + " " + platform.release(),/' "$L"
    echo "== proposed log.py fix applied: $(grep -c 'platform.system() + ' "$L") line"
fi
echo "== $(uname -m), Python $(python --version | cut -d' ' -f2), debugpy $(python -c 'import debugpy; print(debugpy.__version__)'), injector: $INJECTOR $($INJECTOR --version 2>/dev/null | head -1 | grep -o '[0-9][0-9.]*' | head -1), gdb installed: $(command -v gdb >/dev/null && echo yes || echo no), prefer lldb: ${PREFER_LLDB:-0}, debugpyArgs: ${DEBUGPY_ARGS:-none}"

cat > /tmp/target.py <<'EOF'
import threading, time
def work():
    while True:
        time.sleep(0.05)
threading.Thread(target=work, name="worker-thread", daemon=True).start()
while True:
    time.sleep(0.05)
EOF
python /tmp/target.py > /tmp/target.out 2>&1 &
PID=$!
sleep 1

python -m debugpy.adapter --host 127.0.0.1 --port 5678 > /tmp/adapter.out 2>&1 &
ADAPTER=$!

PID=$PID timeout 120 python - <<'EOF'
import json, os, queue, socket, threading, time
pid = int(os.environ["PID"])
s = None
for _ in range(100):
    try:
        s = socket.create_connection(("127.0.0.1", 5678)); break
    except OSError:
        time.sleep(0.1)
assert s, "adapter never started listening"
f = s.makefile("rwb")
msgs = queue.Queue()
def reader():
    while True:
        n = 0
        while True:
            line = f.readline()
            if not line: return
            line = line.strip()
            if not line: break
            if line.lower().startswith(b"content-length:"): n = int(line.split(b":")[1])
        msgs.put(json.loads(f.read(n)))
threading.Thread(target=reader, daemon=True).start()
seq = 0
def send(cmd, **args):
    global seq; seq += 1
    body = json.dumps({"seq": seq, "type": "request", "command": cmd, "arguments": args}).encode()
    f.write(b"Content-Length: %d\r\n\r\n" % len(body) + body); f.flush()
    return seq
output = []
def wait(pred, timeout):
    end = time.time() + timeout
    while time.time() < end:
        try:
            m = msgs.get(timeout=0.2)
        except queue.Empty:
            continue
        if m.get("type") == "event" and m["event"] == "output":
            output.append(m["body"].get("output", ""))
        if m.get("type") == "event" and m["event"] == "terminated":
            return m
        if pred(m): return m
    return None
def response_to(req):
    return lambda m: m.get("type") == "response" and m.get("request_seq") == req

r = send("initialize", adapterID="probe", clientID="probe")
assert wait(response_to(r), 10)["success"]
args = dict(processId=pid, justMyCode=False)
if os.environ.get("PREFER_LLDB") == "1":
    args["linuxAttachPreferLldb"] = True
if os.environ.get("DEBUGPY_ARGS"):
    args["debugpyArgs"] = os.environ["DEBUGPY_ARGS"].split()
a = send("attach", **args)
m = wait(lambda m: (m.get("type") == "event" and m["event"] == "initialized") or response_to(a)(m), 90)
ok = m is not None and m.get("event") == "initialized"
if ok:
    send("configurationDone")
    names = []
    for _ in range(50):
        t = send("threads")
        r = wait(response_to(t), 10)
        names = [x["name"] for x in (r or {}).get("body", {}).get("threads", [])]
        if "worker-thread" in names: break
        time.sleep(0.2)
    print("threads seen by the debugger:", names)
    ok = "worker-thread" in names
    if ok:
        # Breakpoints in both loops: line 4 runs on worker-thread, line 7 on the main thread
        # (the thread the injector hijacked to run debugpy's startup code). Each loop body is on
        # its own line: Python 3.12+ reports no new line event when a one-line loop repeats.
        ids = {x["id"]: x["name"] for x in r["body"]["threads"]}
        b = send("setBreakpoints", source={"path": "/tmp/target.py"}, breakpoints=[{"line": 4}, {"line": 7}])
        wait(response_to(b), 10)
        hit = set()
        end = time.time() + 20
        while time.time() < end and len(hit) < 2:
            ev = wait(lambda m: m.get("type") == "event" and m["event"] == "stopped", max(0.1, end - time.time()))
            if not ev or ev.get("event") != "stopped":
                break
            tid = ev["body"].get("threadId")
            if tid not in ids:
                r = wait(response_to(send("threads")), 10)
                ids.update({x["id"]: x["name"] for x in (r or {}).get("body", {}).get("threads", [])})
            hit.add(ids.get(tid, str(tid)))
            send("continue", threadId=tid)
        wait(response_to(send("setBreakpoints", source={"path": "/tmp/target.py"}, breakpoints=[])), 10)
        send("continue", threadId=0)
        for name in ("worker-thread", "MainThread"):
            print("BREAKPOINT %-13s: %s" % (name, "hit" if name in hit else "NOT hit"))
else:
    print("attach did not complete:", json.dumps(m)[:400] if m else "timed out")
text = "".join(output)
for line in text.splitlines():
    if any(k in line for k in ("load_lib_and_attach", "error", "Error", "interrupted", "Could not", "Using ")):
        print("  |", line[:200])
print("RESULT: attach OK" if ok else "RESULT: attach FAILED")
try:
    send("disconnect", terminateDebuggee=False)
except OSError:
    pass
EOF
sleep 1
echo "target still running after detach: $(kill -0 $PID 2>/dev/null && echo yes || echo no)"
grep -m3 -E "Error|Traceback" /tmp/target.out | sed 's/^/  target: /'
kill $PID $ADAPTER 2>/dev/null
