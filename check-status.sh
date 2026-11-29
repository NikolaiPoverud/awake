#!/bin/sh
# All inputs and cache are confined to a throwaway fixture. No real ops reads or network.
set -eu
cd "$(dirname "$0")"
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
export OPS_DIR="$T/ops" STATUS_DIR="$T/status" AIDE_HEALTH_URL="file://$T/health.json" AIDE_LOCAL="$T/local.md" AWAKE_CACHE="$T/cache"
OPS_DIR="$T/nonexistent" python3 ops-glance.py > "$T/no-ops.json" 2> "$T/no-ops.err"
python3 - "$T/no-ops.json" "$T/no-ops.err" <<'PY'
import json,sys
from pathlib import Path
g=json.load(open(sys.argv[1]))
assert g==dict(board='',cards=[],max_cards=None,card_approve='',status=None), g
assert Path(sys.argv[2]).read_text()=='', 'missing ops directory must be quiet'
print('OK status: nonexistent OPS_DIR returns empty JSON quietly with exit 0')
PY
mkdir -p "$OPS_DIR/bin" "$OPS_DIR/cards" "$STATUS_DIR"
python3 - <<'PY'
import datetime as dt, json, os
from pathlib import Path
p = Path(os.environ['OPS_DIR']); t = p.parent
now = dt.datetime.now(dt.timezone.utc)
def ago(h): return (now - dt.timedelta(hours=h)).isoformat()
items = [dict(id='B1', status='done', updated=ago(9)),
         dict(id='B2', status='draft-ready', updated=ago(1)),
         dict(id='B3', status='open', **{'class':'GATE'}, created=ago(2)),
         dict(id='B4', status='blocked', updated=ago(8)),
         dict(id='B5', status='done', updated=ago(8)),
         dict(id='B1', status='needs-nikolai', updated=ago(3))]
(p/'board.jsonl').write_text('\n'.join(map(json.dumps, items)))
for ident, state, hours in [('B1','open',3), ('B7','open',48), ('B8','done',80)]:
    (p/'cards'/f'{ident}.json').write_text(json.dumps(dict(id=ident,state=state,created=ago(hours),actions=[dict(kind='decision')])))
(p/'bin/_chat.py').write_text('MAX_CARDS = 10\n')
Path(os.environ['STATUS_DIR'], 'pt-flow-v10.status').write_text('phase: STOPPED on PTF10-93 (run 1 failure)\nupdated: yesterday\n')
(t/'health.json').write_text(json.dumps(dict(ok=True,weeks=3,problems=[])))
Path(os.environ['AIDE_LOCAL']).write_text('# x\n**NO.** text\n')
PY
python3 ops-glance.py > "$T/first.json"
python3 - "$T/first.json" <<'PY'
import json,sys
from pathlib import Path
g=json.load(open(sys.argv[1])); s=g['status']
assert s['decisions']['count']==3 and 2.9 <= s['decisions']['oldest_h'] <= 3.1, s
assert s['factory']['state']=='stopped' and s['factory']['story']=='PTF10-93' and s['factory']['updated']=='yesterday', s
assert s['aide']==dict(state='ready',label='Ready',detail='3 weeks live',source='live'), s
assert [c['id'] for c in g['cards']]==['B7','B1'] and g['max_cards']==10, g
assert g['card_approve'].endswith('/bin/card-approve') and g['board'].endswith('/board.jsonl'), g
assert set(g)=={'board','cards','max_cards','card_approve','status'}, g
assert Path(__import__('os').environ['AWAKE_CACHE'],'aide.json').exists()
print('OK status: 3 decisions, oldest 3 h; stopped PTF10-93; AIDE ready, 3 weeks live; cards open-only, oldest-first')
PY
# Cached live body survives a changed fixture for ten minutes.
printf '{"ok":false,"weeks":3,"problems":["storage: x"]}' > "$T/health.json"
python3 ops-glance.py > "$T/cached.json"
python3 - "$T/cached.json" <<'PY'
import json,sys
assert json.load(open(sys.argv[1]))['status']['aide']['state']=='ready'
print('OK AIDE: live result cached')
PY
rm "$AWAKE_CACHE/aide.json"
printf 'phase: PTF10-95 running (fline run 46145498192, factory auto-merge)\nupdated: now\n' > "$STATUS_DIR/pt-flow-v10.status"
python3 ops-glance.py > "$T/problem.json"
python3 - "$T/problem.json" <<'PY'
import json,sys
s=json.load(open(sys.argv[1]))['status']
assert s['factory']['state']=='running' and s['factory']['story']=='PTF10-95', s
assert s['aide']['state']=='problem' and s['aide']['detail']=='storage: x' and s['aide']['source']=='live', s
print('OK status: running PTF10-95; AIDE problem storage: x')
PY
rm "$AWAKE_CACHE/aide.json"
AIDE_HEALTH_URL=http://127.0.0.1:9/ python3 ops-glance.py > "$T/local.json"
python3 - "$T/local.json" <<'PY'
import json,sys,os
from pathlib import Path
s=json.load(open(sys.argv[1]))['status']['aide']
assert s['state']=='problem' and s['source']=='local' and s['detail'].startswith('local, '), s
assert not Path(os.environ['AWAKE_CACHE'],'aide.json').exists()
print('OK AIDE: unreachable URL uses second-line local NO; fallback is never cached')
PY
# Zero weeks, missing sources and no decisions are explicit, not stale values.
printf '{"ok":true,"weeks":0,"problems":[]}' > "$T/health.json"
python3 ops-glance.py > "$T/zero.json"
python3 - "$T/zero.json" <<'PY'
import json,sys
s=json.load(open(sys.argv[1]))['status']['aide']
assert s['state']=='problem' and s['detail']=='no week published', s
print('OK AIDE: zero weeks is a problem')
PY
rm "$AWAKE_CACHE/aide.json" "$AIDE_LOCAL" "$STATUS_DIR/pt-flow-v10.status"
: > "$OPS_DIR/board.jsonl"
AIDE_HEALTH_URL=http://127.0.0.1:9/ python3 ops-glance.py > "$T/missing.json"
python3 - "$T/missing.json" <<'PY'
import json,sys
s=json.load(open(sys.argv[1]))['status']
assert s['decisions']==dict(count=0,oldest_h=None), s
assert s['factory']['state']=='unknown' and s['factory']['label']=='No status file', s
assert s['aide']['state']=='unknown' and s['aide']['detail']=='no source', s
print('OK status: missing sources unknown; no decisions has null age')
PY
# Exercise HTTP 503 and malformed JSON without a server or any external request.
python3 - <<'PY'
import contextlib, io, json, os, runpy, urllib.error
from pathlib import Path
from unittest.mock import patch
root=Path(os.environ['OPS_DIR']).parent
local=Path(os.environ['AIDE_LOCAL']); local.write_text('# x\n**YES.** verified locally\n')
cache=Path(os.environ['AWAKE_CACHE'],'aide.json')
def run(response):
    cache.unlink(missing_ok=True)
    output=io.StringIO()
    with patch('urllib.request.urlopen', side_effect=response), contextlib.redirect_stdout(output):
        runpy.run_path('ops-glance.py',run_name='__main__')
    return json.loads(output.getvalue())['status']['aide']
error=urllib.error.HTTPError(os.environ['AIDE_HEALTH_URL'],503,'unavailable',{},io.BytesIO(b'{"ok":false,"weeks":3,"problems":["storage: x"]}'))
s=run(error)
assert s==dict(state='problem',label='Problem',detail='storage: x',source='live'),s
assert cache.exists()
s=run(lambda *args,**kwargs: io.BytesIO(b'{bad json'))
assert s['state']=='ready' and s['source']=='local' and not cache.exists(),s
print('OK AIDE: HTTP 503 body read; bad JSON falls back to local YES without caching')
PY
