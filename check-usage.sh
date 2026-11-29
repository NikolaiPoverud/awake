#!/bin/sh
# Usage inputs are confined to a throwaway fixture. No real status-line reads or network.
set -eu
cd "$(dirname "$0")"
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
export TZ=Europe/Oslo AWAKE_NOW=1795942800 AWAKE_USAGE_FILE="$T/statusline.json"
python3 - "$T" <<'PY'
import json, os, subprocess, sys
from pathlib import Path
root = Path(sys.argv[1])
fixture = root / 'statusline.json'
now = int(os.environ['AWAKE_NOW'])
def check(label, data, expected, raw=False):
    if data is None:
        fixture.unlink(missing_ok=True)
    else:
        fixture.write_text(data if raw else json.dumps(data))
    p = subprocess.run(['/usr/bin/python3', 'claude-usage.py'], capture_output=True, text=True)
    assert p.returncode == 0 and p.stderr == '', (label, p.returncode, p.stderr)
    assert json.loads(p.stdout) == expected, (label, p.stdout, expected)
    print('OK usage: ' + label)
def usage(five=None, week=None):
    return {'rate_limits': {'five_hour': five, 'seven_day': week}, 'other': 'ignored'}
def w(pct, reset):
    return dict(used_percentage=pct, resets_at=reset)
def result(text='', five=None, week=None):
    return dict(text=text, five_hour=five, week=week)
five = w(65.6, now + 5*3600 + 10*60)
week = w(74, now + 3*86400)
check('both windows', usage(five, week), result('5h 66% · resets 15:10    Week 74% · resets Wed', 66, 74))
check('week within 24 h', usage(None, w(74, now + 3600)), result('Week 74% · resets 11:00', week=74))
check('expired 5h drops independently', usage(w(66, now - 1), week), result('Week 74% · resets Wed', week=74))
check('missing file is quiet', None, result())
check('bad JSON is quiet', '{bad', result(), raw=True)
check('no rate_limits', {}, result())
check('no usable window', usage(w('bad', now+1), w(74, now)), result())
check('clamp and round', usage(w(-4, now+3600), w(101, now+86400)), result('5h 0% · resets 11:00    Week 100% · resets Mon', 0, 100))
check('bad window preserves good sibling', usage(w(True, now+1), week), result('Week 74% · resets Wed', week=74))
check('invalid root', [], result())
check('non-finite values', usage(w(float('nan'), now+1), w(1, float('inf'))), result())
PY
