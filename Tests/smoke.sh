#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
repo="$PWD"
swift build -c release
tool="$(swift build -c release --show-bin-path)/testrelay"
test_dir="$(mktemp -d)"
trap 'rm -rf "$test_dir"' EXIT
mkdir "$test_dir/source"
cd "$test_dir/source"
mkdir .build DerivedData "a folder"
echo 'gitdir: /some/worktree' > .git
echo original > "a folder/file"
ln -s "a folder/file" link

# The two children overlap and each must see only its own edit.
check_copy() {
    "$tool" run -- sh -ec '
        test "$(cat link)" = original
        test ! -e .git && test ! -e DerivedData && test ! -e .build || exit 1
        test "$PWD" = "$(pwd)"
        test "$HOME" = "${PWD%/*}/home"
        test "$TMPDIR" = "${PWD%/*}/tmp/"
        touch "$HOME/marker" "$TMPDIR/marker"
        echo "$1" > link
        echo "$PWD"
        sleep 0.3
        test "$(cat link)" = "$1"
    ' sh "$1" > "$test_dir/$1"
}
check_copy one & one=$!
check_copy two & two=$!
wait "$one"
wait "$two"
test "$(cat "$test_dir/one")" != "$(cat "$test_dir/two")"
test "$(cat link)" = original
echo 'PASS concurrent writes and private paths'

status=0
"$tool" run -- sh -c 'pwd; rm link; exit 42' > "$test_dir/failure" || status=$?
test "$status" = 42
test -L link
echo 'PASS failure status and deletion in clone'

"$tool" run -- sh -c 'pwd; exec sleep 10' > "$test_dir/interrupted" &
pid=$!
for i in {1..100}; do
    if test -s "$test_dir/interrupted"; then break; fi
    sleep 0.05
done
test -s "$test_dir/interrupted"
kill -TERM "$pid"
status=0
wait "$pid" || status=$?
test "$status" = 143
for run in one two failure interrupted; do
    path="$(cat "$test_dir/$run")"
    test -n "$path"
    test ! -e "${path%/*}"
done
echo 'PASS cleanup after success, failure and SIGTERM'

ln -s ../outside escape
if "$tool" run -- true 2> "$test_dir/error"; then exit 1; fi
grep -q 'Refusing.*symlink' "$test_dir/error"
echo 'PASS escaping symlink rejected'

unlink escape
if "$tool" run -- sh -c 'echo escaped > "$1"' sh "$test_dir/outside" 2> "$test_dir/write-error"; then exit 1; fi
test ! -e "$test_dir/outside"
grep -q 'Operation not permitted' "$test_dir/write-error"
echo 'PASS direct write outside workspace blocked'

if "$tool" desktop --user "$(id -un)" -- touch ran > "$test_dir/desktop" 2>&1; then exit 1; fi
grep -q 'Refusing to use your own login' "$test_dir/desktop"
test ! -e ran
echo 'PASS UI jobs refuse the current user'

"$tool" mcp --root "$PWD" > "$test_dir/mcp" <<'JSON'
{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}
{"jsonrpc":"2.0","method":"notifications/initialized"}
{"jsonrpc":"2.0","id":2,"method":"tools/list"}
{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"testrelay_run","arguments":{"argv":["sh","-c","echo agent > link && cat link"]}}}
JSON
python3 - "$test_dir/mcp" <<'PY'
import json,sys
init,tools,run = [json.loads(line) for line in open(sys.argv[1])]
assert init["result"]["serverInfo"]["name"] == "TestRelay"
assert {t["name"] for t in tools["result"]["tools"]} == {"testrelay_run", "testrelay_status", "testrelay_demo"}
assert not run["result"]["isError"] and "agent" in run["result"]["content"][0]["text"]
PY
test "$(cat link)" = original
echo 'PASS stdio agent protocol and command execution'

python3 - "$tool" <<'PY'
import json, pathlib, subprocess, sys, time
directory = pathlib.Path.home() / "Library/Caches/org.testrelay.desktop/Active"
runs = [subprocess.Popen([sys.argv[1], "run", "--", "sleep", "2"]) for _ in range(2)]
def entries():
    records = []
    for path in directory.glob("*.json"):
        try:
            job = json.loads(path.read_text())
        except FileNotFoundError:
            continue
        if job["pid"] in {p.pid for p in runs}:
            records.append(job)
    return records
for _ in range(80):
    if len(entries()) == 2: break
    time.sleep(.02)
items = entries()
assert all(p.wait() == 0 for p in runs)
assert len(items) == 2 and len({x["workspace"] for x in items}) == 2
assert all(x["kind"] == "Command" and "arguments" not in x for x in items)
assert entries() == []
PY
echo 'PASS concurrent menu registration and cleanup'

# No validation path may fall back to the active desktop, even when no
# second user exists. The bundled probes are in the checkout when unbundled.
(
    cd "$repo"
    for kind in mac ios preview; do
        set --
        case "$kind" in
            ios) set -- --ios 'iPhone 18 Pro';;
            preview) set -- --preview;;
        esac
        if "$tool" verify --user "$(id -un)" "$@" > "$test_dir/$kind.err" 2>&1; then exit 1; fi
        if [[ $kind == ios ]]; then
            grep -q "iOS tests require Tart VM" "$test_dir/$kind.err"
        else
            grep -q "Refusing to use your own login" "$test_dir/$kind.err"
        fi
    done
)
echo 'PASS Mac, iOS and preview checks refuse the foreground user'

if "$tool" run --copy-home ../escape -- true > "$test_dir/invalid" 2>&1; then exit 1; fi
grep -q 'inside your home' "$test_dir/invalid"
"$tool" run -- sh -ec '
    test -d "$HOME/Applications"
    test -d "$HOME/.local/bin"
    test "$CARGO_HOME" = "$HOME/.cargo"
    test "$CFFIXED_USER_HOME" = "$HOME"
    test "$XDG_CONFIG_HOME" = "$HOME/.config"
    test "$TESTRELAY_FRAME" = "$TESTRELAY_ROOT/frame.png"
    touch "$HOME/Applications/temporary" "$CARGO_HOME/test-file"
    echo "$TESTRELAY_ROOT"
' > "$test_dir/profile"
test ! -e "$(cat "$test_dir/profile")"
echo 'PASS disposable developer profile and extra path validation'

python3 - "$tool" <<'PY'
import json, pathlib, subprocess, sys, time, urllib.parse
directory = pathlib.Path.home() / "Library/Caches/org.testrelay.desktop/Active"
with subprocess.Popen([sys.argv[1], "demo"], stderr=subprocess.PIPE) as proc:
    root = None
    images = set()
    while proc.poll() is None:
        for f in directory.glob("*.json"):
            try:
                item = json.loads(f.read_text())
                if item["pid"] != proc.pid: continue
                assert item["kind"] == "Offscreen view"
                root = pathlib.Path(urllib.parse.unquote(urllib.parse.urlparse(item["workspace"]).path)).parent
                data = (root / "frame.png").read_bytes()
                assert data.startswith(b"\x89PNG\r\n\x1a\n")
                images.add(data)
            except FileNotFoundError:
                pass
        time.sleep(.1)
    log = proc.stderr.read()
    assert proc.returncode == 0 and b"Received Test 3" in log, log
    assert len(images) >= 3 and not root.exists()
PY
echo 'PASS offscreen input, live frames and session deletion'
