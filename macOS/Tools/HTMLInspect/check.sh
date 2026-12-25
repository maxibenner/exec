#!/bin/bash
# Synthetic loopback only. No Exec app, provider, workspace or remote host.
set -euo pipefail
cd "$(dirname "$0")/../.."
mkdir -p .build
tmp="$(mktemp -d "$PWD/.build/html-inspect-check.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
app="$tmp/HTMLInspect.app"
bash Tools/HTMLInspect/build.sh "$app" local.exec.test.html-inspect 14.0 - --force
codesign --verify --strict "$app"
python3 - "$app/Contents/MacOS/exec-html-inspect" <<'PY'
import http.server, json, struct, subprocess, sys, threading

class Site(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args): pass
    def do_GET(self):
        if self.path == '/start':
            self.send_response(302)
            self.send_header('Location', '/deck/index.html')
            self.end_headers()
            return
        if self.path not in files:
            self.send_error(404)
            return
        mime, text = files[self.path]
        if self.headers.get('Sec-Fetch-Site') not in (None, 'same-origin', 'none'):
            self.send_error(403)
            return
        self.send_response(200)
        self.send_header('Content-Type', mime)
        self.send_header('Cross-Origin-Resource-Policy', 'same-origin')
        self.send_header('Referrer-Policy', 'no-referrer')
        self.end_headers()
        self.wfile.write(text.encode())

files = {
    '/deck/index.html': ('text/html; charset=utf-8', '''<!doctype html>
        <link rel="stylesheet" href="../style.css"><p>before</p><img src="missing.png">
        <script type="module" src="./load.mjs"></script><script>throw new Error('test')</script>'''.rjust(300*1024)),
    '/style.css': ('text/css', 'body {width:900px;height:550px}'),
    '/deck/load.mjs': ('text/javascript', '''fetch('./data%20file.json').then(r=>r.json()).then(data=>{
        document.querySelector('p').textContent = data.value + ':' + typeof globalThis.inspectFacts;
    });'''),
    '/deck/data%20file.json': ('application/json', '{"value":"loaded"}'),
    '/long.html': ('text/html; charset=utf-8', '<p>' + 'a' * 1023 + '🙂' + 'b' * 40 + '</p>'),
}
server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Site)
threading.Thread(target=server.serve_forever, daemon=True).start()
base = 'http://127.0.0.1:%d' % server.server_port

def run(data, *args):
    return subprocess.run([sys.argv[1], *args], input=data, capture_output=True, env={}, cwd='/', timeout=12)

def packet(url, width=640, height=360):
    return struct.pack('>HH', width, height) + url.encode()

def sample(path, width=640, height=360, local=False):
    p = run(packet(base + path, width, height), *(["--local-site"] if local else []))
    assert p.returncode == 0, (path, p.returncode)
    facts, image = p.stdout.split(b'\0', 1)
    assert len(facts) <= 8192 and len(image) <= 16*1024*1024
    assert image[:8] == b'\x89PNG\r\n\x1a\n' and struct.unpack('>II',image[16:24]) == (width,height)
    facts = json.loads(facts)
    assert (facts['viewportWidth'], facts['viewportHeight']) == (width, height)
    return facts, image

files['/accent.html'] = ('text/html', """<!doctype html><script>
    const accent = document.documentElement.style.getPropertyValue('--exec-native-accent');
    document.write(accent || 'none');</script>""")
assert sample('/accent.html')[0]['text'] == 'none'
assert sample('/accent.html', local=True)[0]['text'].startswith('rgb(')
f, _ = sample('/start')
assert f['status'] == 'sampled' and f['httpStatus'] == 200 and f['text'].strip() == 'loaded:undefined', f
assert f['scrollWidth'] >= 900 and f['scrollHeight'] >= 550, f
assert f['scriptErrorEvents'] >= 1 and f['resourceErrorEvents'] >= 1, f
f, _ = sample('/long.html', 1440, 2160)
assert f['textTruncated'] and f['text'] == 'a' * 1023
svg = '<svg xmlns="http://www.w3.org/2000/svg" width="410" height="180"><rect width="100%" height="100%" fill="COLOR"/></svg>'
files['/shape.svg'] = ('image/svg+xml', svg.replace('COLOR', 'red'))
_, red = sample('/shape.svg', 410, 180)
files['/shape.svg'] = ('image/svg+xml', svg.replace('COLOR', 'blue'))
_, blue = sample('/shape.svg', 410, 180)
assert red != blue
for bad in [b'', packet('file:///not-a-site'), packet('data:text/html,test'), packet('http://user@127.0.0.1/'),
            packet(base, width=1), packet(base, height=179), packet(base, height=2161)]:
    p = run(bad)
    assert p.returncode != 0 and not p.stdout
server.shutdown()
PY
echo 'Private WebKit helper checks passed.'
