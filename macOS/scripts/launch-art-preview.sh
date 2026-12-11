#!/bin/bash
# Build and detach a single real native window. Requires a logged-in GUI session.
set -euo pipefail
cd "$(dirname "$0")/.."
out="$PWD/.build/art-preview"
mkdir -p "$out"
if [[ ${1:-} != --no-build ]]; then
    source ./scripts/shared-transcript.sh
    sources=()
    while IFS= read -r file; do sources+=("$file"); done < <(
        find Sources/Exec Tests/ExecTests ../shared/ExecRemote/Sources/ExecRemote -name '*.swift' \
            ! -name ExecApp.swift ! -name SparkleUpdater.swift ! -name Runner.swift | sort
    )
    swiftc -swift-version 6 -parse-as-library "${exec_transcript_flags[@]}" "${sources[@]}" \
        Tools/ArtPreview/ExecArtPreview.swift -o "$out/ExecArtPreview"
    copy_exec_transcript_resources "$out"
    cp Tools/ArtPreview/oak-forest.html "$out/oak-forest.html"
fi
# Only synthetic data and native layout metadata in the per-run directory. A
# new session plus closed stdio leaves the GUI independent of the calling shell.
/usr/bin/python3 - "$out" <<'PY'
import json, os, pathlib, subprocess, sys, tempfile, time
out = pathlib.Path(sys.argv[1]); run = pathlib.Path(tempfile.mkdtemp(prefix='run-', dir=out))
home = run / 'home'; home.mkdir(); tmp = run / 'tmp'; tmp.mkdir()
env = dict(PATH='/usr/bin:/bin', HOME=str(home), CFFIXED_USER_HOME=str(home), TMPDIR=str(tmp)+'/', LANG='en_US.UTF-8', TZ='UTC')
if os.environ.get('EXEC_PREVIEW_PAINTING'):
    env['EXEC_PREVIEW_PAINTING'] = str(pathlib.Path(os.environ['EXEC_PREVIEW_PAINTING']).resolve(strict=True))
with (run/'app.log').open('wb') as log:
    proc = subprocess.Popen([str(out/'ExecArtPreview'), '-AppleLanguages', '(en)', '-AppleLocale', 'en_US', '-ApplePersistenceIgnoreState', 'YES'], cwd=run, env=env,
                            stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
print(f'Run directory: {run}', flush=True)
for _ in range(250):
    if proc.poll() is not None: sys.exit(f'Exited {proc.returncode}; see {run}/app.log')
    if (run/'ready.json').is_file():
        print(json.dumps(json.loads((run/'ready.json').read_text()), ensure_ascii=False, indent=2)); break
    time.sleep(.1)
else:
    proc.terminate(); sys.exit(f'No ready window; see {run}/app.log')
PY
