#!/usr/bin/env python3
"""End-to-end MCP stdio test.

Spawns the real codeindex binary, speaks the MCP JSON-RPC protocol over stdin/
stdout exactly as a client (Claude Code, Cursor, ...) would, and asserts that
every response is a well-formed JSON-RPC envelope with valid JSON content —
across multiple languages, including symbol names that contain quotes (the Go
`import "x/y"` case that used to emit malformed JSON).

Usage:  python3 test/e2e.py [path-to-codeindex]
Exits non-zero on any failure. Wired into the build as `zig build e2e`.
"""
import glob
import json
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
import time

# The checks print what the server said, and the server speaks UTF-8. A Windows
# console encodes with its code page, and printing a `→` raised
# UnicodeEncodeError and ended the run.
sys.stdout.reconfigure(encoding="utf-8", errors="backslashreplace")

# Absolute: the workspace-recovery tests launch the server from a directory of
# their own, and the build passes this path relative to zig/.
BIN = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin/codeindex")
failures = []


def check(cond, msg):
    print(("  ok  " if cond else " FAIL ") + msg)
    if not cond:
        failures.append(msg)


# A daemon outlives the session that started it — that is the point of it. A
# test must still not leave one running: on Windows the post-job cache clear
# could not unlink codeindex.exe while a daemon held it, and the job failed
# after every check had passed. One second of idle retires it.
DAEMON_IDLE_SECS = "1"


def changes_under_a_build_folder_and_a_large_file():
    """A checkout below a folder named `build` (for example /srv/build/...),
    with one source file over the 512 KiB posting limit. The watcher dropped
    every change in such a checkout, `index_workspace` did not read the disk
    again, and `search`, `find_word` and `find_callers` found nothing in the
    large file."""
    import threading
    print("\n-- a checkout below a build folder, and a file over the posting limit --")
    parent = tempfile.mkdtemp(prefix="codeindex_e2e_parent_")
    ws = os.path.join(parent, "build", "checkout")
    os.makedirs(f"{ws}/.git", exist_ok=True)
    os.makedirs(f"{ws}/src", exist_ok=True)
    with open(f"{ws}/src/lib.rs", "w") as f:
        f.write("pub fn send_behind(x: u64) -> u64 {\n    x + 1\n}\n")
    filler = "".join(f"// {'x' * 70} {i}\n" for i in range(8000))
    with open(f"{ws}/src/big.rs", "w") as f:
        f.write("fn caller() -> u64 {\n    send_behind(1)\n}\n" + filler)
    check(os.path.getsize(f"{ws}/src/big.rs") > 512 * 1024, "the large file is over the posting limit")

    p = subprocess.Popen([BIN, "--mcp", "--workspace", ws],
                         stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                         stderr=subprocess.DEVNULL, text=True, encoding="utf-8",
                         bufsize=1, env=server_env())
    msgs = {}

    def reader():
        for line in p.stdout:
            line = line.strip()
            if not line:
                continue
            try:
                m = json.loads(line)
            except json.JSONDecodeError as e:
                failures.append(f"non-JSON line on stdout: {line[:80]!r} ({e})")
                continue
            if "id" in m:
                msgs[m["id"]] = m

    threading.Thread(target=reader, daemon=True).start()

    def send(obj):
        p.stdin.write(json.dumps(obj) + "\n")
        p.stdin.flush()

    def wait_for(i, secs=60):
        deadline = time.time() + secs
        while time.time() < deadline and i not in msgs:
            time.sleep(0.1)
        return msgs.get(i)

    def ask(i, name, args):
        send(tool(i, name, args))
        m = wait_for(i)
        return text(m) if m else ""

    send({"jsonrpc": "2.0", "id": 1, "method": "initialize",
          "params": {"protocolVersion": "2024-11-05", "capabilities": {},
                     "clientInfo": {"name": "e2e", "version": "0"}}})
    send({"jsonrpc": "2.0", "method": "notifications/initialized"})
    wait_for(1)

    got = ask(2, "find_callers", {"name": "send_behind"})
    check("big.rs" in got, f"find_callers finds the call in the large file (got {got!r})")
    got = ask(3, "find_word", {"word": "send_behind"})
    check("big.rs" in got, f"find_word finds the word in the large file (got {got!r})")
    got = ask(4, "search", {"query": "send_behind(1)"})
    check("big.rs" in got, f"search finds the text in the large file (got {got!r})")

    # The watcher: a new function in a file of the checkout.
    with open(f"{ws}/src/lib.rs", "a") as f:
        f.write("pub fn added_by_the_watcher() {}\n")
    found = ""
    for i in range(100):
        found = ask(100 + i, "find_symbol", {"name": "added_by_the_watcher"})
        if "lib.rs" in found:
            break
        time.sleep(0.2)
    check("lib.rs" in found, f"the watcher indexes a change below a build folder (got {found!r})")

    # A folder made after the start, and a file in it.
    os.makedirs(f"{ws}/src/later", exist_ok=True)
    with open(f"{ws}/src/later/late.rs", "w") as f:
        f.write("pub fn in_a_new_folder() {}\n")
    found = ""
    for i in range(100):
        found = ask(300 + i, "find_symbol", {"name": "in_a_new_folder"})
        if "late.rs" in found:
            break
        time.sleep(0.2)
    check("late.rs" in found, f"the watcher indexes a file in a folder made after the start (got {found!r})")

    try:
        p.stdin.close()
        p.wait(timeout=10)
    except Exception:
        p.kill()
    check(p.returncode == 0, f"the session ends cleanly (exit {p.returncode})")


def server_env():
    env = dict(os.environ)
    env["CODEINDEX_DAEMON_IDLE_SECS"] = DAEMON_IDLE_SECS
    return env


# The daemon's idle monitor polls every 5 s (src/server/daemon.zig), so a short
# idle setting is noticed on the next poll, not when it elapses. Waiting four
# seconds left the daemon still holding codeindex.exe, and the Windows cleanup
# failed exactly as before.
DAEMON_POLL_SECS = 5


def await_daemon_exit():
    """Give any daemon this run started time to notice it is idle and retire."""
    time.sleep(int(DAEMON_IDLE_SECS) + DAEMON_POLL_SECS + 4)


def daemon_logs():
    """The daemon writes its own stderr to a log beside its socket. When a
    session hangs, that file is the only account of what the daemon did."""
    bases = []
    for var in ("LOCALAPPDATA", "TEMP", "XDG_RUNTIME_DIR", "TMPDIR"):
        v = os.environ.get(var)
        if v:
            bases += [os.path.join(v, "codeindex", "run"),
                      os.path.join(v, "codeindex-run"),
                      os.path.join(v, "codeindex")]
    out = {}
    for d in bases:
        try:
            for name in os.listdir(d):
                if not name.endswith(".log"):
                    continue
                with open(os.path.join(d, name), errors="replace") as f:
                    out[os.path.join(d, name)] = f.read()[-800:]
        except OSError:
            continue
    return out or "no daemon log found"


def rpc(ws, calls):
    """Send a batch of JSON-RPC lines, return {id: parsed_message}."""
    # MCP speaks UTF-8. Without the encoding, Python on Windows decodes with
    # the locale's code page, and a `→` in a call path compared unequal.
    p = subprocess.Popen([BIN, "--mcp", "--workspace", ws],
                         stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                         stderr=subprocess.PIPE, text=True, encoding="utf-8",
                         env=server_env())
    try:
        out, err = p.communicate("".join(json.dumps(c) + "\n" for c in calls), timeout=60)
    except subprocess.TimeoutExpired:
        # A timeout used to abort the whole run with a traceback and no account
        # of what the server did. Kill it, keep what it managed to say, and let
        # the remaining checks report.
        p.kill()
        out, err = p.communicate()
        failures.append(
            "the server never exited\n"
            f"      stderr    : {err!r}\n"
            f"      stdout    : {out[:500]!r}\n"
            f"      daemon log: {daemon_logs()!r}")
    msgs = {}
    for line in out.splitlines():
        line = line.strip()
        if not line:
            continue
        # Every emitted line MUST be valid JSON — this is the protocol contract.
        try:
            m = json.loads(line)
        except json.JSONDecodeError as e:
            failures.append(f"non-JSON line on stdout: {line[:80]!r} ({e})")
            continue
        if "id" in m:
            msgs[m["id"]] = m
    return msgs


def tool(i, name, args):
    return {"jsonrpc": "2.0", "id": i, "method": "tools/call",
            "params": {"name": name, "arguments": args}}


def text(msg):
    return msg["result"]["content"][0]["text"]


def dialogue(cwd, roots, calls, env_extra=None, settle=4.0):
    """Speak MCP the way a real client does: a reader thread answers the
    server's own requests while the conversation is still open.

    communicate() cannot do this — it closes stdin before reading — and
    `roots/list` is a request the SERVER sends, so the batch form above can
    never exercise it.
    """
    import threading
    import time

    env = server_env()
    for k in ("CODEINDEX_WORKSPACE", "CLAUDE_PROJECT_DIR"):
        env.pop(k, None)
    env.update(env_extra or {})
    p = subprocess.Popen([BIN, "--mcp"], cwd=cwd, env=env,
                         stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                         stderr=subprocess.DEVNULL, text=True, encoding="utf-8", bufsize=1)
    msgs, asked, lock = {}, [], threading.Lock()

    def send(obj):
        with lock:
            p.stdin.write(json.dumps(obj) + "\n")
            p.stdin.flush()

    def reader():
        for line in p.stdout:
            line = line.strip()
            if not line:
                continue
            try:
                m = json.loads(line)
            except json.JSONDecodeError as e:
                failures.append(f"non-JSON line on stdout: {line[:80]!r} ({e})")
                continue
            if m.get("method") == "roots/list":
                asked.append(True)
                send({"jsonrpc": "2.0", "id": m["id"],
                      "result": {"roots": [{"uri": u, "name": "r"} for u in roots]}})
            elif "id" in m:
                msgs[m["id"]] = m

    t = threading.Thread(target=reader, daemon=True)
    t.start()
    caps = {"roots": {"listChanged": True}} if roots is not None else {}
    send({"jsonrpc": "2.0", "id": 1, "method": "initialize",
          "params": {"protocolVersion": "2024-11-05", "capabilities": caps,
                     "clientInfo": {"name": "e2e", "version": "0"}}})
    send({"jsonrpc": "2.0", "method": "notifications/initialized"})
    # The handshake, the roots round trip and the index build all happen before a
    # real client's first tool call, which needs a model turn.
    time.sleep(settle)
    for c in calls:
        send(c)
    deadline = time.time() + 60
    wanted = {c["id"] for c in calls}
    while time.time() < deadline and not wanted.issubset(msgs.keys()):
        time.sleep(0.2)
    try:
        p.stdin.close()
        p.wait(timeout=10)
    except Exception:
        p.kill()
    return msgs, bool(asked)


def open_session_answer(ws, call, wait=20.0):
    """One call through `--workspace` (so through the daemon and the proxy),
    with stdin left open the way a client leaves it. Returns the tool text, or
    "" when no answer arrived within `wait` seconds."""
    import threading
    p = subprocess.Popen([BIN, "--mcp", "--workspace", ws], stdin=subprocess.PIPE,
                         stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, env=server_env())
    got = {}

    def reader():
        buf = b""
        while True:
            chunk = p.stdout.read1(1 << 20)
            if not chunk:
                return
            buf += chunk
            while b"\n" in buf:
                line, buf = buf.split(b"\n", 1)
                m = json.loads(line)
                if "id" in m:
                    got[m["id"]] = m

    threading.Thread(target=reader, daemon=True).start()
    for msg in ({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}}, call):
        p.stdin.write((json.dumps(msg) + "\n").encode())
        p.stdin.flush()
    deadline = time.time() + wait
    while time.time() < deadline and call["id"] not in got:
        time.sleep(0.1)
    p.kill()
    p.wait()
    return text(got[call["id"]]) if call["id"] in got else ""


def daemon_without_socket():
    """A daemon whose socket file is removed must still retire. It woke its own
    blocking accept only through that file, so a cleared runtime directory left
    it running without end. Reads /proc, so Linux only."""
    if not os.path.isdir("/proc/self"):
        return
    print("\n-- a daemon whose socket file is gone still retires --")
    proj = tempfile.mkdtemp(prefix="codeindex_e2e_orphan_")
    os.makedirs(f"{proj}/.git", exist_ok=True)
    with open(f"{proj}/a.py", "w") as f:
        f.write("def a():\n    pass\n")
    run = tempfile.mkdtemp(prefix="codeindex_e2e_run_")
    env = server_env()
    env["XDG_RUNTIME_DIR"] = run
    p = subprocess.Popen([BIN, "--mcp", "--workspace", proj], stdin=subprocess.PIPE,
                         stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, env=env)
    p.communicate((json.dumps({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}}) + "\n").encode(), timeout=60)

    def daemons():
        found = []
        for pid in os.listdir("/proc"):
            if not pid.isdigit():
                continue
            try:
                args = open(f"/proc/{pid}/cmdline", "rb").read().split(b"\0")
            except OSError:
                continue
            if b"--daemon" in args and proj.encode() in args:
                found.append(pid)
        return found

    check(len(daemons()) == 1, f"the session started a daemon ({len(daemons())})")
    for sock in glob.glob(f"{run}/**/*.sock", recursive=True):
        os.remove(sock)
    deadline = time.time() + int(DAEMON_IDLE_SECS) + DAEMON_POLL_SECS + 10
    while time.time() < deadline and daemons():
        time.sleep(0.5)
    left = daemons()
    check(not left, f"the daemon retired after its socket file was removed ({len(left)} left)")
    for pid in left:
        os.kill(int(pid), 9)


def workspace_recovery():
    """The launch directory is not always the project, and used to be the end of
    the story: the server refused, every tool answered "No results", and the
    caller went back to grep for the rest of the session.
    """
    print("\n-- workspace recovery --")
    proj = tempfile.mkdtemp(prefix="codeindex_e2e_proj_")
    os.makedirs(f"{proj}/.git", exist_ok=True)  # the project marker
    with open(f"{proj}/app.ts", "w") as f:
        f.write("export function requireRemote(){ return 1; }\n")
    # A directory with no marker anywhere up the tree: the case a client creates
    # when it launches the server from its own config or plugin directory.
    nowhere = tempfile.mkdtemp(prefix="codeindex_e2e_nowhere_")

    # 1. No roots offered: the refusal must be stated in the tool result, with
    #    the call that fixes it, instead of looking like a negative answer.
    msgs, asked = dialogue(nowhere, None, [tool(20, "find_symbol", {"name": "requireRemote"})])
    body = text(msgs[20]) if 20 in msgs else ""
    check(msgs.get(20, {}).get("result", {}).get("isError") is True,
          "a refused workspace answers with an error, not a result")
    check("no index" in body.lower(), f"the answer says there is no index (got {body[:60]!r})")
    check("index_workspace" in body, "the answer names the call that fixes it")
    check(not asked, "a client without the roots capability is not asked for roots")

    # 2. The client answers roots/list: the server adopts the project and the
    #    same call now resolves.
    # Path.as_uri() is what a correct client sends: file:///tmp/x on POSIX and
    # file:///C:/Users/... on Windows, percent-encoded. Hand-building
    # f"file://{proj}" produced file://C:\Users\... on Windows — a malformed URI
    # that the server rightly refused, so the whole recovery path went untested
    # on the one platform whose paths differ.
    msgs, asked = dialogue(nowhere, [pathlib.Path(proj).as_uri()],
                           [tool(21, "find_symbol", {"name": "requireRemote"}),
                            tool(22, "status", {})])
    check(asked, "a refused workspace asks the client for its roots")
    body = text(msgs[21]) if 21 in msgs else ""
    check("app.ts" in body, f"the adopted workspace answers the query (got {body[:60]!r})")
    st = json.loads(text(msgs[22])) if 22 in msgs else {}
    check(st.get("files", 0) >= 1, f"status counts the adopted files (got {st.get('files')})")
    check(st.get("watcher") is True, "the adopted workspace is watched")
    check(os.path.realpath(st.get("workspace", "")) == os.path.realpath(proj),
          f"status names the adopted root (got {st.get('workspace')!r})")

    # 3. CLAUDE_PROJECT_DIR, which Claude Code sets in every MCP server it
    #    spawns, is honoured without any round trip at all.
    msgs, asked = dialogue(nowhere, None,
                           [tool(23, "find_symbol", {"name": "requireRemote"}),
                            tool(24, "status", {})],
                           env_extra={"CLAUDE_PROJECT_DIR": proj})
    body = text(msgs[23]) if 23 in msgs else ""
    # The refusal carries the reason and the workspace it settled on, and a
    # 60-character slice cut both off — the Windows failure named no cause for
    # five releases. On failure, say everything the server said.
    st = text(msgs[24]) if 24 in msgs else ""
    adopted = "app.ts" in body
    check(adopted, "CLAUDE_PROJECT_DIR names the workspace" if adopted else
          f"CLAUDE_PROJECT_DIR names the workspace\n"
          f"      asked for: {proj!r}\n"
          f"      answered : {body!r}\n"
          f"      status   : {st!r}")


def session_moves_to_another_checkout():
    """An agent starts in one checkout and works in another: a second worktree,
    or a work folder with a `.desk-work` marker and no `.git`. The daemon of the
    first checkout serves other sessions and must not re-point, so the session
    itself moves to the daemon of the folder it names."""
    import threading
    print("\n-- a session moves to the daemon of another checkout --")
    first = tempfile.mkdtemp(prefix="codeindex_e2e_first_")
    os.makedirs(f"{first}/.git", exist_ok=True)
    with open(f"{first}/README.md", "w") as f:
        f.write("stub\n")
    work = tempfile.mkdtemp(prefix="codeindex_e2e_work_")
    os.makedirs(f"{work}/.desk-work", exist_ok=True)  # the only marker it has
    os.makedirs(f"{work}/src", exist_ok=True)
    with open(f"{work}/src/engine.py", "w") as f:
        f.write("def build_block(txs):\n    return list(txs)\n")
    # A review folder keeps the repositories it audits below it. Three of them
    # made the folder look like a parent of many projects and the move failed.
    for i in range(3):
        os.makedirs(f"{work}/research/audited{i}/.git", exist_ok=True)

    p = subprocess.Popen([BIN, "--mcp", "--workspace", first],
                         stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                         stderr=subprocess.DEVNULL, text=True, encoding="utf-8",
                         bufsize=1, env=server_env())
    msgs, extra = {}, []

    def reader():
        for line in p.stdout:
            line = line.strip()
            if not line:
                continue
            try:
                m = json.loads(line)
            except json.JSONDecodeError as e:
                failures.append(f"non-JSON line on stdout: {line[:80]!r} ({e})")
                continue
            if "id" in m:
                if m["id"] in msgs:
                    extra.append(m)
                msgs[m["id"]] = m

    threading.Thread(target=reader, daemon=True).start()

    def send(obj):
        p.stdin.write(json.dumps(obj) + "\n")
        p.stdin.flush()

    def wait_for(i, secs=60):
        deadline = time.time() + secs
        while time.time() < deadline and i not in msgs:
            time.sleep(0.1)
        return msgs.get(i)

    send({"jsonrpc": "2.0", "id": 1, "method": "initialize",
          "params": {"protocolVersion": "2024-11-05", "capabilities": {},
                     "clientInfo": {"name": "e2e", "version": "0"}}})
    send({"jsonrpc": "2.0", "method": "notifications/initialized"})
    wait_for(1)
    send(tool(2, "find_symbol", {"name": "build_block"}))
    before = wait_for(2)
    check(before is not None and "engine.py" not in text(before),
          "the first checkout does not know the symbol of the work folder")

    # A subfolder, as an agent passes it: the relay resolves the project root.
    send(tool(3, "index_workspace", {"path": f"{work}/src"}))
    moved = wait_for(3)
    body = text(moved) if moved else ""
    check(moved is not None and not moved["result"].get("isError"),
          f"index_workspace on another checkout is not refused (got {body!r})")
    send(tool(4, "find_symbol", {"name": "build_block"}))
    found = wait_for(4)
    check(found is not None and "engine.py" in text(found),
          f"later calls answer from the work folder (got {text(found) if found else None!r})")
    send(tool(5, "status", {}))
    st = wait_for(5)
    st = json.loads(text(st)) if st else {}
    check(os.path.realpath(st.get("workspace", "")) == os.path.realpath(work),
          f"status names the work folder (got {st.get('workspace')!r})")
    check(not extra, f"the replayed handshake sent the client no second answer (got {extra})")

    # The folder itself, as the session names it: the same project.
    send(tool(6, "index_workspace", {"path": work}))
    again = wait_for(6)
    check(again is not None and not again["result"].get("isError"),
          f"index_workspace on the work folder itself is not refused (got {text(again) if again else None!r})")

    try:
        p.stdin.close()
        p.wait(timeout=10)
    except Exception:
        p.kill()
    check(p.returncode == 0, f"the session ends cleanly after the move (exit {p.returncode})")


def session_move_without_its_own_executable():
    """A move that cannot start the daemon of the target: this process's own
    executable was replaced by an install or removed by a cache cleanup, so it
    has no file to launch. The daemon that serves the session is another tree
    and cannot say why the call arrived; the relay must answer for the move it
    could not make, and the session must keep serving its own tree."""
    import threading
    print("\n-- a move that cannot start the new daemon --")
    if os.name == "nt":
        # Windows locks a running .exe, so this cause cannot be produced there.
        print("  skip (a running executable cannot be removed on Windows)")
        return
    first = tempfile.mkdtemp(prefix="codeindex_e2e_first_")
    os.makedirs(f"{first}/.git", exist_ok=True)
    with open(f"{first}/engine.py", "w") as f:
        f.write("def served_here():\n    return 1\n")
    work = tempfile.mkdtemp(prefix="codeindex_e2e_work_")
    os.makedirs(f"{work}/.desk-work", exist_ok=True)  # the only marker it has
    with open(f"{work}/engine.py", "w") as f:
        f.write("def only_in_work():\n    return 2\n")

    copy = os.path.join(tempfile.mkdtemp(prefix="codeindex_e2e_bin_"), "codeindex")
    shutil.copy2(BIN, copy)
    p = subprocess.Popen([copy, "--mcp", "--workspace", first],
                         stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                         stderr=subprocess.DEVNULL, text=True, encoding="utf-8",
                         bufsize=1,
                         # The daemon retires when its executable is gone; keep it
                         # for the length of this test.
                         env=dict(server_env(), CODEINDEX_DAEMON_POLL_SECS="30"))
    msgs = {}

    def reader():
        for line in p.stdout:
            line = line.strip()
            if not line:
                continue
            try:
                m = json.loads(line)
            except json.JSONDecodeError as e:
                failures.append(f"non-JSON line on stdout: {line[:80]!r} ({e})")
                continue
            if "id" in m:
                msgs[m["id"]] = m

    threading.Thread(target=reader, daemon=True).start()

    def send(obj):
        p.stdin.write(json.dumps(obj) + "\n")
        p.stdin.flush()

    def wait_for(i, secs=60):
        deadline = time.time() + secs
        while time.time() < deadline and i not in msgs:
            time.sleep(0.1)
        return msgs.get(i)

    send({"jsonrpc": "2.0", "id": 1, "method": "initialize",
          "params": {"protocolVersion": "2024-11-05", "capabilities": {},
                     "clientInfo": {"name": "e2e", "version": "0"}}})
    send({"jsonrpc": "2.0", "method": "notifications/initialized"})
    wait_for(1)

    # From here the process has no executable file to start any daemon from.
    os.remove(copy)

    send(tool(2, "index_workspace", {"path": work}))
    moved = wait_for(2)
    body = text(moved) if moved else ""
    check(moved is not None and moved["result"].get("isError") is True,
          f"a move it cannot make answers with an error (got {body!r})")
    check(work in body, f"the answer names the folder it could not move to (got {body!r})")
    check(first in body, f"the answer names the tree the session still serves (got {body!r})")
    # The work folder holds `.desk-work`: an answer that blames a missing marker
    # sends the reader to the wrong place, and that was the reported failure.
    check("no project marker" not in body,
          f"the answer does not blame a marker the folder has (got {body!r})")

    send(tool(3, "status", {}))
    st = wait_for(3)
    st = json.loads(text(st)) if st else {}
    check(os.path.realpath(st.get("workspace", "")) == os.path.realpath(first),
          f"the session still serves its own tree (got {st.get('workspace')!r})")

    try:
        p.stdin.close()
        p.wait(timeout=10)
    except Exception:
        p.kill()
    check(p.returncode == 0, f"the session ends cleanly after the refused move (exit {p.returncode})")


def session_survives_an_install():
    """An install renames a new executable over the one that runs. The daemon of
    the old build retires, and a session attached to it must go on: the relay
    starts a daemon from the new file, replays the handshake and answers the
    next call."""
    import threading
    print("\n-- a session goes on after its executable is replaced --")
    if os.name == "nt":
        print("  skip (a running executable cannot be replaced on Windows)")
        return
    first = tempfile.mkdtemp(prefix="codeindex_e2e_first_")
    os.makedirs(f"{first}/.git", exist_ok=True)
    with open(f"{first}/engine.py", "w") as f:
        f.write("def served_here():\n    return 1\n")

    bindir = tempfile.mkdtemp(prefix="codeindex_e2e_bin_")
    copy = os.path.join(bindir, "codeindex")
    shutil.copy2(BIN, copy)
    errpath = os.path.join(bindir, "relay.err")
    errlog = open(errpath, "w")
    # By its bare name from a PATH entry, the way a client that runs `codeindex`
    # starts it. The relay must still find its own file to start a daemon from.
    p = subprocess.Popen(["codeindex", "--mcp", "--workspace", first],
                         stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                         stderr=errlog, text=True, encoding="utf-8",
                         bufsize=1,
                         env=dict(server_env(), CODEINDEX_DAEMON_POLL_SECS="1",
                                  PATH=bindir + os.pathsep + os.environ.get("PATH", "")))
    msgs = {}

    def reader():
        for line in p.stdout:
            line = line.strip()
            if not line:
                continue
            try:
                m = json.loads(line)
            except json.JSONDecodeError as e:
                failures.append(f"non-JSON line on stdout: {line[:80]!r} ({e})")
                continue
            if "id" in m:
                if m["id"] in msgs:
                    failures.append(f"a second answer for id {m['id']}: {line[:120]!r}")
                msgs[m["id"]] = m

    threading.Thread(target=reader, daemon=True).start()

    def send(obj):
        p.stdin.write(json.dumps(obj) + "\n")
        p.stdin.flush()

    def wait_for(i, secs=60):
        deadline = time.time() + secs
        while time.time() < deadline and i not in msgs:
            time.sleep(0.1)
        return msgs.get(i)

    send({"jsonrpc": "2.0", "id": 1, "method": "initialize",
          "params": {"protocolVersion": "2024-11-05", "capabilities": {},
                     "clientInfo": {"name": "e2e", "version": "0"}}})
    send({"jsonrpc": "2.0", "method": "notifications/initialized"})
    wait_for(1)
    send(tool(2, "find_symbol", {"name": "served_here"}))
    before = wait_for(2)
    check(before is not None and "engine.py" in text(before),
          f"the session answers before the install (got {text(before) if before else None!r})")

    # What an install does: a new file renamed over the path of the running one.
    shutil.copy2(BIN, copy + ".next")
    os.replace(copy + ".next", copy)
    # The daemon looks once a second and then retires. Wait for that, so the
    # next call is the first one that finds the old daemon gone. `ps -A -o
    # command=` prints the command lines on Linux and macOS alike; `pgrep -af`
    # prints them only on Linux, and on macOS the wait ended at once.
    deadline = time.time() + 30
    old_daemons = []
    while time.time() < deadline:
        found = subprocess.run(["ps", "-A", "-o", "command="],
                               capture_output=True, text=True).stdout
        # The daemon is started with the real path of its workspace. On macOS
        # the temp folder /var/folders/... is a link to /private/var/folders/...,
        # so a match on the path as written never found the daemon and the
        # wait ended at once.
        old_daemons = [line for line in found.splitlines()
                       if copy in line and any(f"daemon --workspace {w}" in line
                                               for w in {first, os.path.realpath(first)})]
        if not old_daemons:
            break
        time.sleep(0.2)
    # A wait that ran out is the cause of a later failure, so it is a failure
    # of its own, with the command line of the daemon that did not retire.
    check(not old_daemons,
          f"the old daemon retired after the install (still running: {old_daemons[:2]!r}; "
          f"daemon log: {daemon_logs()!r})")

    send(tool(3, "find_symbol", {"name": "served_here"}))
    after = wait_for(3)
    body = text(after) if after else ""
    check(after is not None and not after["result"].get("isError") and "engine.py" in body,
          f"the session answers after the install (got {body!r})")
    errlog.flush()
    with open(errpath, errors="replace") as f:
        relay_err = f.read()
    check("session reconnected to the daemon" in relay_err,
          f"the relay started a daemon from the new file (stderr {relay_err[-300:]!r}; "
          f"daemon log: {daemon_logs()!r})")

    try:
        p.stdin.close()
        p.wait(timeout=10)
    except Exception:
        p.kill()
    check(p.returncode == 0, f"the session ends cleanly after the install (exit {p.returncode})")


def session_follows_the_folder_of_the_hook():
    """The hook of the client reports the folder of each tool call in a file named
    for the client process. The relay reads it before a tool call and moves the
    session to the project of that folder, so the agent does not call
    index_workspace. This process is the client: the relay is its child."""
    import threading
    print("\n-- a session follows the folder that the hook reports --")
    if sys.platform != "linux":
        print("  skip (the process tree is read from /proc)")
        return
    first = tempfile.mkdtemp(prefix="codeindex_e2e_first_")
    os.makedirs(f"{first}/.git", exist_ok=True)
    with open(f"{first}/engine.py", "w") as f:
        f.write("def served_here():\n    return 1\n")
    work = tempfile.mkdtemp(prefix="codeindex_e2e_work_")
    os.makedirs(f"{work}/.desk-work", exist_ok=True)
    with open(f"{work}/engine.py", "w") as f:
        f.write("def only_in_work():\n    return 2\n")

    runtime = tempfile.mkdtemp(prefix="ci_rt_")
    os.chmod(runtime, 0o700)
    follow_dir = os.path.join(runtime, "codeindex-follow")
    os.makedirs(follow_dir, exist_ok=True)
    follow_file = os.path.join(follow_dir, str(os.getpid()))

    def hook_reports(folder):
        with open(follow_file, "w") as f:
            f.write(folder + "\n")

    p = subprocess.Popen([BIN, "--mcp", "--workspace", first],
                         stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                         stderr=subprocess.DEVNULL, text=True, encoding="utf-8",
                         bufsize=1, env=dict(server_env(), XDG_RUNTIME_DIR=runtime))
    msgs = {}

    def reader():
        for line in p.stdout:
            line = line.strip()
            if not line:
                continue
            try:
                m = json.loads(line)
            except json.JSONDecodeError as e:
                failures.append(f"non-JSON line on stdout: {line[:80]!r} ({e})")
                continue
            if "id" in m:
                if m["id"] in msgs:
                    failures.append(f"a second answer for id {m['id']}: {line[:120]!r}")
                msgs[m["id"]] = m

    threading.Thread(target=reader, daemon=True).start()

    def send(obj):
        p.stdin.write(json.dumps(obj) + "\n")
        p.stdin.flush()

    def wait_for(i, secs=60):
        deadline = time.time() + secs
        while time.time() < deadline and i not in msgs:
            time.sleep(0.1)
        return msgs.get(i)

    def ask(i, name, args):
        send(tool(i, name, args))
        m = wait_for(i)
        return text(m) if m else ""

    send({"jsonrpc": "2.0", "id": 1, "method": "initialize",
          "params": {"protocolVersion": "2024-11-05", "capabilities": {},
                     "clientInfo": {"name": "e2e", "version": "0"}}})
    send({"jsonrpc": "2.0", "method": "notifications/initialized"})
    wait_for(1)

    body = ask(2, "find_symbol", {"name": "only_in_work"})
    check("engine.py" not in body, f"before any report the session serves the first folder (got {body!r})")

    hook_reports(work)
    body = ask(3, "find_symbol", {"name": "only_in_work"})
    check("engine.py" in body, f"after the hook reports the work folder the session answers from it (got {body!r})")

    hook_reports(first)
    body = ask(4, "find_symbol", {"name": "served_here"})
    check("engine.py" in body, f"a later report of the first folder moves the session back (got {body!r})")

    # An explicit index_workspace stays until the hook reports another folder.
    ask(5, "index_workspace", {"path": work})
    body = ask(6, "find_symbol", {"name": "only_in_work"})
    check("engine.py" in body, f"index_workspace moves the session (got {body!r})")
    body = ask(7, "find_symbol", {"name": "only_in_work"})
    check("engine.py" in body, f"the report that was there before the move does not undo it (got {body!r})")

    # A report of a folder in no project changes nothing.
    nowhere = tempfile.mkdtemp(prefix="codeindex_e2e_nowhere_")
    hook_reports(nowhere)
    body = ask(8, "find_symbol", {"name": "only_in_work"})
    check("engine.py" in body, f"a report of a folder with no project keeps the session where it is (got {body!r})")

    try:
        p.stdin.close()
        p.wait(timeout=10)
    except Exception:
        p.kill()
    check(p.returncode == 0, f"the session ends cleanly (exit {p.returncode})")


def main():
    ws = tempfile.mkdtemp(prefix="codeindex_e2e_")
    os.makedirs(f"{ws}/src", exist_ok=True)
    os.makedirs(f"{ws}/src/tools", exist_ok=True)
    os.makedirs(f"{ws}/util", exist_ok=True)
    os.makedirs(f"{ws}/deploy", exist_ok=True)
    os.makedirs(f"{ws}/cfg/a", exist_ok=True)
    os.makedirs(f"{ws}/cfg/b", exist_ok=True)
    os.makedirs(f"{ws}/migrations", exist_ok=True)
    # Multi-language project. Go's import yields a quote-containing symbol name.
    files = {
        "src/lib.rs":  "pub mod helper;\npub fn run(){}\n",
        "src/helper.rs": "pub fn help(){}\n",
        # `mod runner;` declares a module with the name of a method elsewhere.
        "src/tools.rs": "pub mod runner;\n",
        "src/tools/runner.rs": "pub struct R;\nimpl R {\n    pub fn runner(&self) -> u32 {\n        7\n    }\n}\n",
        "main.go":     'package main\nimport "ex.com/m/util"\nfunc Main(){ util.Do() }\n',
        "util/util.go": "package util\nfunc Do(){}\n",
        "app.py":      "from helpers import thing\ndef run():\n    pass\n",
        "helpers.py":  "def thing():\n    pass\n",
        "a.ts":        "import { b } from './b';\nexport function aa(){return b;}\n",
        "b.ts":        "export const b = 1;\n",
        "conf.toml":   "title = \"x\"\n[server]\nhost = \"h\"\n",
        # Two files that share a suffix, and one function longer than the
        # default read_symbol window.
        "cfg/a/settings.py": "LEVEL = 1\n",
        "cfg/b/settings.py": "LEVEL = 2\n",
        "long.py": "def long_fn():\n" + "".join(f"    v{i} = {i}\n" for i in range(400)),
        # A file whose read_file answer passes 64 KiB, the size of the proxy's
        # read buffer. The answer came back cut, or never.
        "big.py": "".join(f"value_{i:05d} = {i}  # {'x' * 40}\n" for i in range(1500)),
        # Fixtures for the production-cost analyses. Each one is the shape of a
        # fault measured in a real repository, reduced to the smallest source
        # that still triggers it.
        "deploy/supervisor.sh":
            "#!/usr/bin/env bash\n"
            "POLL_SECS=\"${POLL_SECS:-15}\"\n"
            "s3() { aws --endpoint-url \"$S3_ENDPOINT\" s3 \"$@\"; }\n"
            "sync_app() {\n"
            "  local sha; sha=\"$(s3 cp \"$1/DEPLOYED_SHA\" -)\"\n"
            "}\n"
            "node /srv/server.mjs &\n"
            "while true; do\n"
            "  sync_app /data\n"
            "  sleep \"$POLL_SECS\"\n"
            "done\n",
        "deploy/deploy.sh":
            "#!/usr/bin/env bash\n"
            "kubectl set image deployment/api api=\"$IMAGE_DIGEST\"\n",
        "deploy/tenant.yaml":
            "apiVersion: apps/v1\nkind: Deployment\nmetadata:\n"
            "  annotations:\n    keel.sh/policy: force\n"
            "spec:\n  template:\n    spec:\n      containers:\n"
            "        - name: api\n          resources:\n            limits:\n"
            "              memory: \"512Mi\"\n",
        # 1 replica with a pool of 30 against a pooler that takes 20. The
        # three numbers sit in three files.
        "deploy/pooler.yaml":
            "apiVersion: postgresql.cnpg.io/v1\nkind: Pooler\nmetadata:\n  name: pg-pooler-rw\n"
            "spec:\n  instances: 1\n  pgbouncer:\n    parameters:\n      max_client_conn: \"20\"\n",
        "src/pool.rs":
            "pub async fn connect(url: &str) -> Result<PgPool> {\n"
            "    PgPoolOptions::new().max_connections(30).connect(url).await\n"
            "}\n",
        "src/k8s.rs":
            "pub fn tenant(image: &str) -> Deployment {\n"
            "    let container = Container {\n"
            "        image: Some(image.to_string()),\n"
            "    };\n"
            "    Deployment { spec: Some(DeploymentSpec { containers: vec![container] }) }\n"
            "}\n",
        "src/db.rs":
            "pub fn pool(path: &str) -> Result<SqlitePool> {\n"
            "    let o = SqliteConnectOptions::new()\n"
            "        .pragma(\"mmap_size\", \"268435456\");\n"
            "    SqlitePool::connect_with(o)\n"
            "}\n",
        "src/store.rs":
            "pub struct SessionStore {\n"
            "    sessions: Mutex<HashMap<String, Session>>,\n"
            "}\n"
            "impl SessionStore {\n"
            "    pub fn add(&self, k: String, v: Session) {\n"
            "        self.sessions.lock().unwrap().insert(k, v);\n"
            "    }\n"
            "}\n",
        # A loop over rows two calls from its queries: `import_all` calls
        # `import_triple`, which calls `insert_node` twice, which makes two
        # round trips. No query is written on the loop's own lines.
        "src/triples.rs":
            "pub async fn insert_node(p: &Pool, id: &str) -> Result<()> {\n"
            "    sqlx::query(\"INSERT INTO nodes VALUES ($1)\").bind(id).execute(p).await?;\n"
            "    sqlx::query(\"INSERT INTO edges VALUES ($1)\").bind(id).execute(p).await?;\n"
            "    Ok(())\n"
            "}\n"
            "pub async fn import_triple(p: &Pool, t: &Triple) -> Result<()> {\n"
            "    insert_node(p, &t.subject).await?;\n"
            "    insert_node(p, &t.object).await?;\n"
            "    Ok(())\n"
            "}\n",
        "src/import.rs":
            "use crate::triples::import_triple;\n"
            "pub async fn import_all(p: &Pool, rows: Vec<Triple>) -> Result<()> {\n"
            "    for row in rows {\n"
            "        import_triple(p, &row).await?;\n"
            "    }\n"
            "    Ok(())\n"
            "}\n",
        # `CREATE TABLE IF NOT EXISTS` recorded the table `IF`, twice.
        "migrations/0001_init.sql":
            "CREATE TABLE IF NOT EXISTS nodes (id TEXT);\n"
            "CREATE TABLE IF NOT EXISTS edges (id TEXT);\n"
            "CREATE TABLE forgotten (id TEXT);\n",
        "Cargo.toml":
            "[package]\nname = \"e2e\"\nversion = \"0.1.0\"\n\n"
            "[dependencies]\nserde_json = \"1\"\nnever_used_crate = \"0.1\"\n",
        "Cargo.lock":
            "[[package]]\nname = \"bitflags\"\nversion = \"1.3.2\"\n\n"
            "[[package]]\nname = \"bitflags\"\nversion = \"2.6.0\"\n",
    }
    for rel, content in files.items():
        with open(f"{ws}/{rel}", "w") as f:
            f.write(content)

    calls = [
        {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}},
        {"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}},
        tool(3, "index_workspace", {"path": ws}),
        tool(4, "get_outline", {"path": "main.go"}),     # quote-prone JSON
        tool(5, "get_imports", {"path": "main.go"}),
        tool(6, "get_outline", {"path": "src/lib.rs"}),
        tool(7, "get_imports", {"path": "app.py"}),
        tool(8, "get_outline", {"path": "a.ts"}),
        tool(9, "get_tree", {}),
        # File tools take the workspace-relative path the outline tools take.
        tool(12, "read_file", {"path": "src/lib.rs"}),
        tool(13, "read_file", {"path": "settings.py"}),
        tool(14, "read_symbol", {"name": "long_fn"}),
        tool(15, "read_symbol", {"name": "long_fn", "max_lines": 0}),
        tool(16, "find_callers", {"name": "insert_node"}),
        tool(17, "read_file", {"path": "big.py"}),
        tool(18, "status", {}),
        tool(19, "read_symbol", {"name": "runner"}),
        # Standard MCP methods this server does not implement. A client that
        # probes them on connect — Antigravity does — waited forever for a reply
        # that never came, because the dispatch chain fell off the end instead of
        # answering. JSON-RPC 2.0 §5: every REQUEST must be answered.
        {"jsonrpc": "2.0", "id": 10, "method": "resources/list", "params": {}},
        {"jsonrpc": "2.0", "id": 11, "method": "prompts/list", "params": {}},
        # ...and the other half of §5: a NOTIFICATION has no id and must be
        # answered with nothing at all. A fix that replies to everything would
        # pass the two checks above and still be wrong.
        {"jsonrpc": "2.0", "method": "notifications/cancelled", "params": {}},
        # The analyses hand-write their JSON, so a bad escape ships invalid
        # content that no unit test sees. Each one is parsed back here.
        tool(20, "analyze", {"analysis": "spawn_scan"}),
        tool(21, "analyze", {"analysis": "field_contention"}),
        tool(22, "analyze", {"analysis": "logic_shapes"}),
        tool(23, "analyze", {"analysis": "leak_shapes"}),
        tool(24, "analyze", {"analysis": "deps"}),
        tool(25, "analyze", {"analysis": "health"}),
        tool(26, "analyze", {"analysis": "call_cost"}),
        tool(27, "analyze", {"analysis": "dead_code"}),
        tool(28, "analyze", {"analysis": "db_schema"}),
        tool(29, "analyze", {"analysis": "near_clones"}),
        tool(30, "analyze", {"analysis": "complexity"}),
    ]
    m = rpc(ws, calls)

    # Envelope checks: every response well-formed JSON-RPC.
    for i in range(1, 12):
        check(i in m, f"response {i} received")
        if i in m:
            check(m[i].get("jsonrpc") == "2.0", f"response {i} jsonrpc=2.0")

    check("result" in m.get(2, {}), "tools/list has result")
    tools = m.get(2, {}).get("result", {}).get("tools", [])
    check(len(tools) >= 16, f"tools/list advertises >=16 tools (got {len(tools)})")

    # get_outline(main.go): content text must itself be valid JSON (the bug).
    try:
        go_outline = json.loads(text(m[4]))
        check(True, "get_outline(main.go) content is valid JSON")
        names = [s["name"] for s in go_outline.get("symbols", [])]
        check("Main" in names, f"go symbol 'Main' present (got {names})")
    except Exception as e:
        check(False, f"get_outline(main.go) content valid JSON ({e})")

    check("util.go" in text(m[5]), "go import resolves to util.go")
    check("helper" in text(m[6]).lower() or "run" in text(m[6]), "rust outline has symbols")
    check("helpers.py" in text(m[7]), "python import resolves to helpers.py")
    check(json.loads(text(m[8])).get("symbols"), "ts outline has symbols")
    check(json.loads(text(m[9])), "get_tree returns valid JSON array")
    check("pub fn run" in text(m.get(12, {"result": {"content": [{"text": ""}]}})),
          f"read_file resolves a workspace-relative path (got {text(m[12])[:60]!r})" if 12 in m else "read_file answered")
    body = text(m[13]) if 13 in m else ""
    check("2 indexed files end with settings.py" in body,
          f"read_file names an ambiguous suffix instead of picking a file (got {body[:80]!r})")
    body = text(m[14]) if 14 in m else ""
    check(body.count("\n") < 320 and "Pass max_lines=0" in body,
          f"read_symbol stops at its default window and says how to read on (got {len(body)} bytes)")
    body = text(m[15]) if 15 in m else ""
    check("v399 = 399" in body, "read_symbol with max_lines=0 returns the whole symbol")
    body = text(m[17]) if 17 in m else ""
    check(len(body) > 65536 and "value_01499 = 1499" in body,
          f"a read_file answer over 64 KiB arrives whole through the daemon (got {len(body)} bytes)")
    check(18 in m, "the session still answers after the large reply")
    body = text(m[19]) if 19 in m else ""
    check("(method)" in body and "7" in body,
          f"read_symbol reads the method, not the one-line module declaration (got {body[:80]!r})")
    # `insert_node` is called on lines 7 and 8 of src/triples.rs. The answer
    # used to be one line late.
    body = text(m[16]) if 16 in m else ""
    check("triples.rs:7 [call] in import_triple" in body and "triples.rs:8 " in body,
          f"find_callers names the call line and the calling function (got {body!r})")

    # Unknown methods: an error, the right code, and the method named back so the
    # client's log says which call it was.
    for i, method in ((10, "resources/list"), (11, "prompts/list")):
        err = m.get(i, {}).get("error", {})
        check(err.get("code") == -32601,
              f"{method} answered with -32601 (got {err.get('code')})")
        check(method in (err.get("message") or ""),
              f"{method} error message names the method (got {err.get('message')!r})")
        check("result" not in m.get(i, {}), f"{method} did not also return a result")

    # A reply to a notification would arrive as id:null, which rpc() records
    # under the key None.
    check(None not in m, "a notification got no reply")

    # Every analysis answers with parseable JSON, and each one reports the
    # fault its fixture holds.
    parsed = {}
    for i, name in ((20, "spawn_scan"), (21, "field_contention"), (22, "logic_shapes"),
                    (23, "leak_shapes"), (24, "deps"), (25, "health"), (26, "call_cost"),
                    (27, "dead_code"), (28, "db_schema"), (29, "near_clones"), (30, "complexity")):
        check(i in m, f"analyze({name}) answered")
        try:
            parsed[name] = json.loads(text(m[i]))
            check(True, f"analyze({name}) content is valid JSON")
        except Exception as e:
            check(False, f"analyze({name}) content valid JSON ({e})")

    if "spawn_scan" in parsed:
        f = parsed["spawn_scan"].get("findings", [])
        check(any(x["runtime"] == "aws" and x["period_secs"] == 15 and x["via"] == "s3"
                  for x in f),
              f"spawn_scan finds aws every 15s through the s3 wrapper (got {f})")
        check(any(x["long_lived_peer"] for x in f),
              "spawn_scan names the long-lived process in the same script")

    if "field_contention" in parsed:
        c = parsed["field_contention"].get("contended", [])
        check(any(x["field"] == "image" and x["owner_count"] >= 3 for x in c),
              f"field_contention finds three owners of image (got {c})")

    if "logic_shapes" in parsed:
        f = parsed["logic_shapes"].get("findings", [])
        check(any(x["kind"] == "sized_constant" and x["constant_bytes"] == 268435456
                  and x["percent_of_limit"] == 50 for x in f),
              f"logic_shapes finds mmap_size at 50% of the declared 512Mi (got {f})")
        check(any(x["kind"] == "pool_capacity" and x.get("demand") == 30 and x.get("capacity") == 20
                  and "pooler.yaml" in x["detail"] and "tenant.yaml" in x["detail"] for x in f),
              f"logic_shapes finds 30 connections against a pooler that takes 20 (got {f})")

    if "call_cost" in parsed:
        f = parsed["call_cost"].get("findings", [])
        hit = [x for x in f if x["file"].endswith("import.rs")]
        check(len(hit) == 1 and hit[0]["round_trips"] == 4
              and hit[0]["sites"][0]["via"] == "import_triple → insert_node",
              f"call_cost counts 4 round trips per row, two calls from the loop (got {f})")

    if "dead_code" in parsed:
        d = parsed["dead_code"]
        check("unused_public_api" in d and "checked" in d,
              f"dead_code separates unused public API from dead code (got keys {sorted(d)})")

    if "db_schema" in parsed:
        issues = parsed["db_schema"].get("issue_details", [])
        check([(i["issue_type"], i["table"]) for i in issues] == [("orphan_migration", "forgotten")],
              f"db_schema reports the one table no code names, and no table called IF (got {issues})")

    if "leak_shapes" in parsed:
        f = parsed["leak_shapes"].get("findings", [])
        check(any(x["subject"] == "SessionStore.sessions" for x in f),
              f"leak_shapes finds the growing struct field (got {f})")
        check(all(x.get("runtime_check") for x in f),
              "every leak shape names the runtime series that settles it")

    if "deps" in parsed:
        d = parsed["deps"]
        check(any(x["name"] == "bitflags" and len(x["versions"]) == 2
                  for x in d.get("duplicates", [])),
              f"deps finds bitflags in two versions (got {d.get('duplicates')})")
        check(any(x["name"] == "never_used_crate" for x in d.get("unreferenced", [])),
              f"deps finds the unreferenced crate (got {d.get('unreferenced')})")

    # The batch above closes stdin after the last request, which flushes the
    # proxy. A real client keeps stdin open and waits: an answer over 64 KiB
    # sat in the proxy's reader buffer until the next request arrived.
    print("\n-- a large answer with stdin open --")
    body = open_session_answer(ws, tool(40, "read_file", {"path": "big.py"}))
    check(len(body) > 65536 and "value_01499 = 1499" in body,
          f"an answer over 64 KiB arrives while the session stays open (got {len(body)} bytes)")

    workspace_recovery()
    session_moves_to_another_checkout()
    changes_under_a_build_folder_and_a_large_file()
    session_move_without_its_own_executable()
    session_survives_an_install()
    session_follows_the_folder_of_the_hook()
    daemon_without_socket()

    await_daemon_exit()

    print()
    if failures:
        print(f"E2E FAILED: {len(failures)} failure(s)")
        for f in failures:
            print("  - " + f)
        sys.exit(1)
    print("E2E PASSED")


if __name__ == "__main__":
    main()
