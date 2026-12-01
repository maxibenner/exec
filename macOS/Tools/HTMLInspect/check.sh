#!/bin/bash
# Offline, synthetic-only integration check. Run from macOS; does not launch Exec.
set -euo pipefail
cd "$(dirname "$0")/../.."
mkdir -p .build
tmp="$(mktemp -d "$PWD/.build/html-inspect-check.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
app="$tmp/HTMLInspect.app"
bash Tools/HTMLInspect/build.sh "$app" local.exec.test.html-inspect 14.0 - --force
codesign --verify --strict "$app"
python3 - "$app/Contents/MacOS/exec-html-inspect" <<'PY'
import json, subprocess, sys

def run(data, *args):
    return subprocess.run([sys.argv[1], *args], input=data, capture_output=True,
                          env={}, cwd='/', timeout=12)

def sample(source):
    p = run(b'test.html\0' + source.encode())
    assert p.returncode == 0 and len(p.stdout) <= 8192
    return json.loads(p.stdout)

# data: isn't a remote host. The request must still be denied by the guest CSP.
f = sample('''<!doctype html><style>body{width:900px;height:550px}</style><p>before</p><script>
    document.querySelector('p').textContent = self.origin + ':' + typeof globalThis.inspectFacts;
    fetch('data:text/plain,fixture').catch(()=>{});
    throw new Error('test-only');
</script>''')
assert f['status'] == 'sampled' and f['text'] == 'null:undefined'
assert f['viewportWidth'] == 640 and f['viewportHeight'] == 360
assert f['scrollWidth'] >= 900 and f['scrollHeight'] >= 550
assert f['scriptErrorEvents'] >= 1 and f['cspViolationEvents'] >= 1
f = sample('<p>' + 'a' * 1023 + '🙂' + 'b' * 40 + '</p>')
assert f['textTruncated'] and f['text'] == 'a' * 1023
for result in [run(b'no name delimiter'), run(b'test.html\0' + b'x' * 24577), run(b'', '--path')]:
    assert result.returncode != 0 and not result.stdout
PY
# A signature that declares WebKit's client permission but omits the IP denial
# must not be sufficient. No packet or source is sent during the startup check.
cp Tools/HTMLInspect/Sandbox.entitlements "$tmp/weak.plist"
/usr/libexec/PlistBuddy -c 'Delete :com.apple.security.temporary-exception.sbpl' "$tmp/weak.plist"
codesign --force --sign - --entitlements "$tmp/weak.plist" "$app"
if printf 'test.html\0<p>must not render</p>' | env -i "$app/Contents/MacOS/exec-html-inspect"; then
    echo 'Unexpectedly rendered without the IP denial' >&2; exit 1
fi
echo 'Private WebKit helper checks passed.'
