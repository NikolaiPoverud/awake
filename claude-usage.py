#!/usr/bin/python3
# Owner: Nikolai Poverud
# Read local Claude Code status-line usage without network access or logging.
# Check: ./check-usage.sh
import datetime as dt
import json
import math
import os
import time


def window(limits, key, now):
    value = limits.get(key)
    if not isinstance(value, dict):
        return None
    pct, reset = value.get('used_percentage'), value.get('resets_at')
    if any(isinstance(x, bool) or not isinstance(x, (int, float))
           or not math.isfinite(x) for x in (pct, reset)):
        return None
    if reset <= now:
        return None
    return round(max(0, min(100, pct))), dt.datetime.fromtimestamp(reset), reset


def read_usage():
    empty = dict(text='', five_hour=None, week=None)
    try:
        path = os.environ.get('AWAKE_USAGE_FILE') or os.path.expanduser('~/.claude/cache/statusline.json')
        with open(path) as source:
            data = json.load(source)
        limits = data.get('rate_limits') if isinstance(data, dict) else None
        if not isinstance(limits, dict):
            return empty
        now = float(os.environ.get('AWAKE_NOW', time.time()))
        if not math.isfinite(now):
            return empty
        parts = []
        result = empty.copy()
        for key, field, label in [('five_hour', 'five_hour', '5h'), ('seven_day', 'week', 'Week')]:
            try:
                value = window(limits, key, now)
            except (ValueError, OverflowError, OSError):
                value = None
            if value is None:
                continue
            pct, reset, epoch = value
            result[field] = pct
            when = reset.strftime('%H:%M' if key == 'five_hour' or epoch - now < 86400 else '%a')
            parts.append(f'{label} {pct}% · resets {when}')
        result['text'] = '    '.join(parts)
        return result
    except (OSError, ValueError, TypeError, OverflowError):
        return empty


print(json.dumps(read_usage()))
