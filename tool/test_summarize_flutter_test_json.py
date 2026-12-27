import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

TOOL = Path(__file__).with_name('summarize_flutter_test_json.py')


def write_report(path, events):
    path.write_text('\n'.join(json.dumps(event) for event in events) + '\n', encoding='utf-8')


def run_tool(path):
    return subprocess.run(
        [sys.executable, str(TOOL), str(path)],
        text=True,
        capture_output=True,
        check=False,
    )


class SummarizeFlutterTestJsonTest(unittest.TestCase):
    def test_counts_pass_skip_fail_and_deduplicates_test_done_events(self):
        with tempfile.TemporaryDirectory() as temp:
            report = Path(temp) / 'report.json'
            events = [
                {'type': 'testStart', 'test': {'id': 1, 'name': 'ok'}},
                {'type': 'testStart', 'test': {'id': 2, 'name': 'skip'}},
                {'type': 'testStart', 'test': {'id': 3, 'name': 'fail'}},
                {'type': 'testDone', 'testID': 1, 'result': 'success', 'skipped': False},
                {'type': 'testDone', 'testID': 1, 'result': 'success', 'skipped': False},
                {'type': 'testDone', 'testID': 2, 'result': 'success', 'skipped': True},
                {'type': 'testDone', 'testID': 3, 'result': 'error', 'skipped': False},
            ]
            write_report(report, events)
            result = run_tool(report)
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        summary = json.loads(result.stdout)
        self.assertEqual(
            summary,
            {'executed': 2, 'passed': 1, 'skipped': 1, 'failed': 1},
        )

    def test_zero_executed_cases_fails_even_when_nothing_failed(self):
        with tempfile.TemporaryDirectory() as temp:
            report = Path(temp) / 'empty.json'
            write_report(report, [{'type': 'done'}])
            result = run_tool(report)
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        self.assertEqual(json.loads(result.stdout)['executed'], 0)

    def test_all_pass_nonzero_cases_returns_zero(self):
        with tempfile.TemporaryDirectory() as temp:
            report = Path(temp) / 'pass.json'
            write_report(report, [
                {'type': 'testDone', 'testID': 1, 'result': 'success', 'skipped': False},
                {'type': 'testDone', 'testID': 2, 'result': 'success', 'skipped': True},
            ])
            result = run_tool(report)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(
            json.loads(result.stdout),
            {'executed': 1, 'passed': 1, 'skipped': 1, 'failed': 0},
        )


if __name__ == '__main__':
    unittest.main()
