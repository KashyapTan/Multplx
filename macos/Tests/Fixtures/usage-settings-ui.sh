#!/bin/bash
# Usage: bash usage-settings-ui.sh setup|verify FIXTURE_ROOT
# The signed test runner only selects files. The fixture owner creates and verifies them.
set -euo pipefail
root="${2:?Expected a disposable UI fixture root}/settings-usage"
case "${1:-}" in
  setup)
    /usr/bin/python3 - "$root" <<'PY'
from datetime import datetime, timedelta, timezone
from pathlib import Path
import json, sys

root = Path(sys.argv[1])
sessions = root / 'user/.codex/sessions'
sessions.mkdir(parents=True, exist_ok=True)
now = datetime.now(timezone.utc)

def timestamp(age):
    return (now - timedelta(days=age)).strftime('%Y-%m-%dT%H:%M:%SZ')

# Away from the range boundaries so a UTC midnight during the job is harmless.
with (sessions / 'usage.jsonl').open('w') as log:
    def emit(age, kind, **payload):
        print(json.dumps(dict(timestamp=timestamp(age), type=kind, payload=payload)), file=log)

    emit(45, 'turn_context', model='gpt-5.4')
    for age, size in [(45, 1), (13, 2), (2, 4), (1, 8)]:
        usage = dict(input_tokens=7500*size, cached_input_tokens=2500*size,
                     output_tokens=500*size, total_tokens=8000*size)
        emit(age, 'event_msg', type='token_count', info=dict(last_token_usage=usage),
             rate_limits=dict(plan_type='plus', primary=dict(window_minutes=10080, used_percent=42)))
        for i in range(2 if age == 2 else 1):
            emit(age, 'response_item', type='function_call', call_id=f'call-{age}-{i}')

exports = root / 'exports'
exports.mkdir()
header = 'Date,Model,Input (w/ Cache Write),Input (w/o Cache Write),Cache Read,Output Tokens,Total Tokens,Cost'
for name, total in [('mismatch', 99), ('dashboard', 36000)]:
    row = f'{timestamp(1)},gpt-5.4,1000,20000,10000,5000,{total},$0.35'
    (exports / (name + '.csv')).write_text(f'{header}\n{row}\n')
PY
    (cd "$root" && shasum -a 256 user/.codex/sessions/usage.jsonl exports/*.csv > usage-inputs.sha256)
    ;;
  verify)
    (cd "$root" && shasum -a 256 -c usage-inputs.sha256)
    test ! -e "$root/user/.cursor/usage.csv"
    ;;
  *) exit 2 ;;
esac
