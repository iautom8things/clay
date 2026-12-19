#!/bin/sh
set -eu
cd "$(dirname "$0")"

tf_bin=${TF_BIN:-tofu}
export AWS_EC2_METADATA_DISABLED=true

case "$("$tf_bin" version)" in
  OpenTofu\ *) ;;
  *)
    printf '%s\n' 'check.sh requires OpenTofu 1.9 or later for mocked plan JSON.' >&2
    exit 1
    ;;
esac

"$tf_bin" fmt -check -recursive
"$tf_bin" validate -no-color
if "$tf_bin" test -json -verbose > .terraform/offline-tests.jsonl; then
  python3 - <<'PY'
import json
from pathlib import Path
for line in Path('.terraform/offline-tests.jsonl').read_text().splitlines():
    event = json.loads(line)
    if event['type'] == 'test_summary':
        print(event['@message'])
PY
else
  python3 - <<'PY'
import json
from pathlib import Path
for line in Path('.terraform/offline-tests.jsonl').read_text().splitlines():
    event = json.loads(line)
    if event['type'] in ('diagnostic', 'test_summary'):
        print(event['@message'])
        if 'diagnostic' in event:
            print(event['diagnostic']['detail'])
PY
  exit 1
fi
python3 -m unittest discover -s tests -p 'test_*.py' -v
