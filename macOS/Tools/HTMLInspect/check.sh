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
import json, struct, subprocess, sys

def run(data, *args):
    return subprocess.run([sys.argv[1], *args], input=data, capture_output=True,
                          env={}, cwd='/', timeout=12)

def packet(source, name='test.html', width=640, height=360):
    return struct.pack('>HH', width, height) + name.encode() + b'\0' + source.encode()

def sample(source, name='test.html', width=640, height=360):
    p = run(packet(source, name, width, height))
    assert p.returncode == 0
    facts, image = p.stdout.split(b'\0', 1)
    assert len(facts) <= 8192 and len(image) <= 3*1024*1024
    assert image[:8] == b'\x89PNG\r\n\x1a\n' and struct.unpack('>II',image[16:24]) == (width,height)
    facts = json.loads(facts)
    assert (facts['viewportWidth'], facts['viewportHeight']) == (width, height)
    return facts, image

# data: isn't a remote host. The request must still be denied by the guest CSP.
f, _ = sample('''<!doctype html><style>body{width:900px;height:550px}</style><p>before</p><script>
    document.querySelector('p').textContent = self.origin + ':' + typeof globalThis.inspectFacts;
    fetch('data:text/plain,fixture').catch(()=>{});
    throw new Error('test-only');
</script>''')
assert f['status'] == 'sampled' and f['text'] == 'null:undefined'
assert f['viewportWidth'] == 640 and f['viewportHeight'] == 360
assert f['scrollWidth'] >= 900 and f['scrollHeight'] >= 550
assert f['scriptErrorEvents'] >= 1 and f['cspViolationEvents'] >= 1
f, _ = sample('<p>' + 'a' * 1023 + '🙂' + 'b' * 40 + '</p>')
assert f['textTruncated'] and f['text'] == 'a' * 1023
page = '<p>At capacity</p>'.rjust(256*1024)
f, _ = sample(page)
assert f['text'] == 'At capacity'
# The same viewport must capture the rendered file, not a constant blank or native fallback.
svg = '<svg xmlns="http://www.w3.org/2000/svg" width="410" height="360"><rect width="100%" height="100%" fill="COLOR"/></svg>'
f, red = sample(svg.replace('COLOR','red'), 'shape.svg', 410, 180)
_, blue = sample(svg.replace('COLOR','blue'), 'shape.svg', 410, 180)
assert f['viewportWidth'] == 410 and red != blue
sample('<p>Tall viewport</p>', width=1440, height=2160)
for result in [run(b'no name delimiter'), run(packet('x' * (256*1024 + 1))), run(packet('abc', width=1)),
               run(packet('abc', height=179)), run(packet('abc', height=2161)), run(b'', '--path')]:
    assert result.returncode != 0 and not result.stdout
PY
# A signature that declares WebKit's client permission but omits the IP denial
# must not be sufficient. No packet or source is sent during the startup check.
cp Tools/HTMLInspect/Sandbox.entitlements "$tmp/weak.plist"
/usr/libexec/PlistBuddy -c 'Delete :com.apple.security.temporary-exception.sbpl' "$tmp/weak.plist"
codesign --force --sign - --entitlements "$tmp/weak.plist" "$app"
if printf '\002\200\001\150test.html\0<p>must not render</p>' | env -i "$app/Contents/MacOS/exec-html-inspect"; then
    echo 'Unexpectedly rendered without the IP denial' >&2; exit 1
fi
echo 'Private WebKit helper checks passed.'
