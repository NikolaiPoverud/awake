#!/usr/bin/python3
# Owner: Nikolai Poverud
# Record-first panel: board decisions, factory status and cached live AIDE health.
# Cards remain available to the awake://card handler and --card. No dispatch or launchd reads.
# Check: ./check-status.sh uses isolated fixture sources and cache.
import json, os, re, glob, datetime as dt
import urllib.request, urllib.error
from pathlib import Path
OPS = os.environ.get("OPS_DIR") or os.path.expanduser("~/.claude/ops")
if not os.path.isdir(OPS):
    print(json.dumps({"board": "", "cards": [], "max_cards": None, "card_approve": "", "status": None}))
    raise SystemExit(0)
P = lambda *a: os.path.join(OPS, *a)
now = dt.datetime.now(dt.timezone.utc)
def ts(s):
    try: t = dt.datetime.fromisoformat((s or "").replace("Z", "+00:00"))
    except (ValueError, TypeError): return None
    return t if t.tzinfo else t.replace(tzinfo=dt.timezone.utc)
def ex(p): return p if p and os.path.isfile(p) else None
short = lambda s, n: re.sub(r"\s+", " ", s or "").strip()[:n]

board = {}
with open(P("board.jsonl")) as source:
    for line in source:
        try: item = json.loads(line)
        except ValueError: continue
        board[item.get("id")] = item
waiting = [i for i in board.values() if i.get("status") in ("needs-nikolai", "draft-ready")
           or (i.get("class") == "GATE" and i.get("status") == "open")]
ages = [(now - u).total_seconds() / 3600 for i in waiting
        if (u := ts(i.get("updated")) or ts(i.get("created"))) is not None]
decisions = {"count": len(waiting), "oldest_h": round(max(ages), 1) if ages else None}

factory_file = Path(os.environ.get("STATUS_DIR") or os.path.expanduser("~/.claude/status")) / "pt-flow-v10.status"
factory = {"state": "unknown", "label": "No status file", "story": None, "updated": None, "file": str(factory_file)}
try:
    lines = factory_file.read_text().splitlines()
    phase = next((l.split(":", 1)[1].strip() for l in lines if l.lower().startswith("phase:")), "")
    updated = next((l.split(":", 1)[1].strip() for l in lines if l.lower().startswith("updated:")), None)
    # The state word can sit anywhere: "STOPPED on PTF10-93 (...)" or "PTF10-93 running (fline run ...)" (28 Nov live shape).
    state = ("stopped" if re.search(r"\bSTOP", phase, re.I) else
             "running" if re.search(r"\b(running|runs|building|watching|in progress)\b", phase, re.I) else "unknown")
    story = re.search(r"[A-Z][A-Z0-9]+-\d+", phase)
    factory.update(state=state, label={"stopped": "Stopped", "running": "Running"}.get(state, " ".join(phase.split()[:3])),
                   story=story[0] if story else None, updated=updated)
except FileNotFoundError:
    pass

def aide_live(body):
    weeks = body.get("weeks")
    problems = body.get("problems") or []
    if body.get("ok") is False or problems:
        return {"state": "problem", "label": "Problem", "detail": str(problems[0])[:60] if problems else "health check failed", "source": "live"}
    if not weeks:
        return {"state": "problem", "label": "Problem", "detail": "no week published", "source": "live"}
    if body.get("ok") is True and weeks >= 1:
        return {"state": "ready", "label": "Ready", "detail": f"{weeks} weeks live", "source": "live"}
    raise ValueError("Invalid health response")

def aide_status():
    url = os.environ.get("AIDE_HEALTH_URL") or "https://delightful-ground-066cd3703.8.azurestaticapps.net/api/health"
    cache = Path(os.environ.get("AWAKE_CACHE") or os.path.expanduser("~/Library/Caches/Awake")) / "aide.json"
    try:
        saved = json.loads(cache.read_text())
        if saved["url"] == url and 0 <= now.timestamp() - saved["time"] < 600:
            return aide_live(saved["body"])
    except (OSError, ValueError, KeyError, TypeError, AttributeError):
        pass
    try:
        try: response = urllib.request.urlopen(url, timeout=4)
        except urllib.error.HTTPError as error:
            if error.code != 503: raise
            response = error
        with response:
            body = json.load(response)
        result = aide_live(body)
        try:
            cache.parent.mkdir(parents=True, exist_ok=True)
            cache.write_text(json.dumps({"url": url, "time": now.timestamp(), "body": body}))
        except OSError:
            pass  # A read-only cache must not hide a successful live health read.
        return result
    except (OSError, ValueError, TypeError, AttributeError):
        local = Path(os.environ.get("AIDE_LOCAL") or os.path.expanduser("~/.claude/ops/work/aide-ready/result.md"))
        try:
            for line in local.read_text().splitlines():
                if "**YES" in line or "**NO" in line:
                    ready = "**YES" in line
                    date = dt.datetime.fromtimestamp(local.stat().st_mtime)
                    return {"state": "ready" if ready else "problem", "label": "Ready" if ready else "Problem",
                            "detail": f"local, {date.day} {date.strftime('%b')}", "source": "local"}
        except OSError:
            pass
        return {"state": "unknown", "label": "Unknown", "detail": "no source", "source": "local"}

cards = []
for f in sorted(glob.glob(P("cards", "*.json"))):
    try: c = json.load(open(f))
    except (OSError, ValueError): continue
    if c.get("state") not in ("open", "queued", "failed"): continue
    u = ts(c.get("created")); acts = c.get("actions") or []
    does = ", ".join({"teams_send_chat_message": "Teams chat", "teams_reply_channel_message": "Teams reply", "teams_send_channel_message": "Teams post",
                      "outlook_send_mail": "mail", "merge": "merge", "command": "command", "decision": "yes"}.get(a.get("kind"), a.get("kind") or "?") for a in acts)
    cards.append({"id": c.get("id"), "type": c.get("type") or "other", "state": c["state"], "summary": short(c.get("summary") or c.get("ask"), 200),
                  "does": does, "age_h": round((now - u).total_seconds() / 3600, 1) if u else None, "error": short(c.get("last_error"), 160) or None,
                  "open": next((a["body_file"] for a in acts if ex(a.get("body_file"))), None) or f,
                  "source": c.get("source_line"), "source_open": [p for p in c.get("source_open") or [] if ex(p)]})
cards.sort(key=lambda c: -(c["age_h"] or 0))
mc = re.search(r"MAX_CARDS = (\d+)", open(P("bin", "_chat.py")).read()) if ex(P("bin", "_chat.py")) else None

print(json.dumps({"board": P("board.jsonl"), "cards": cards, "max_cards": int(mc[1]) if mc else None,
                  "card_approve": P("bin", "card-approve"),
                  "status": {"factory": factory, "decisions": decisions, "aide": aide_status()}}, ensure_ascii=False))
