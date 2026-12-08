#!/usr/bin/env python3
"""Oracle for the Dart manual v2 executor tests: approvals ({snapshot, approval}) exactly as the helper
builds them (gpt executor_steps_v2 included) for the synthetic disks of manual_v2_executor_test.py."""
import json

from gpt_proof_v2_test import MIXED_OPS, REUSE_OPS, RawDisk, fixture_disk
from manual_v2_executor_test import GROW_INTO_DELETED_OPS, MULTI_OPS, NEW_TABLE_OPS, Case, multi_disk

CASES = {'mixed': lambda: Case(fixture_disk(), MIXED_OPS), 'reuse': lambda: Case(fixture_disk(), REUSE_OPS),
         'multi': lambda: Case(multi_disk(), MULTI_OPS), 'growIntoDeleted': lambda: Case(multi_disk(), GROW_INTO_DELETED_OPS),
         'newTable': lambda: Case(fixture_disk(), NEW_TABLE_OPS, True), 'blank': lambda: Case(RawDisk(), NEW_TABLE_OPS, True),
         'mixed4k': lambda: Case(fixture_disk(4096), MIXED_OPS)}

if __name__ == '__main__':
    print(json.dumps({name: (lambda case: {'snapshot': case.snapshot, 'approval': case.approval()})(build())
                      for name, build in CASES.items()}))
