"""Pure JSON oracle for the Dart manual plan v2 model; no device probes.

With --caps: the V2_MAX_* constants; with --refusals: the admission refusal codes. Otherwise stdin: a JSON list of
{"snapshot": ..., "request": ...}. stdout: per case the
helper's canonical request and resolved plan, or the rejection code. Any other
exception is reported as a crash so the Dart test fails instead of matching it."""
import importlib.util
import json
from pathlib import Path
import sys

spec = importlib.util.spec_from_file_location('parity_gpt_v2', Path(__file__).resolve().parents[2] / 'linux/ro_installer_gpt.py')
gpt = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gpt)


def run(function, *args):
    try:
        return {'ok': function(*args)}
    except gpt.ManualPlanError as error:
        return {'error': error.code}
    except Exception as error:  # noqa: BLE001 - surfaced, never matched
        return {'crash': type(error).__name__}


if sys.argv[1:] == ['--caps']:  # the v2 caps the Dart model must mirror
    print(json.dumps({name: getattr(gpt, name) for name in dir(gpt) if name.startswith('V2_MAX_')}))
    sys.exit(0)
if sys.argv[1:] == ['--refusals']:  # the helper's v2 admission refusal codes and 'other' disk reasons
    print(json.dumps({'refusals': list(gpt.V2_ADMISSION_REFUSALS), 'otherReasons': list(gpt.V2_OTHER_REASONS)}))
    sys.exit(0)

print(json.dumps([{'request': run(gpt.manual_request_v2, case['request']),
                   'plan': run(gpt.manual_plan_v2, case['snapshot'], case['request'])}
                  for case in json.loads(sys.stdin.read())], separators=(',', ':')))
