"""Deterministic checks for ordering, accounting and paired statistics."""
import json
from pathlib import Path
import unittest
from unittest.mock import patch

from paired_writes import BASE, NEW, compare_writes, summarize


class PairedWritesTests(unittest.TestCase):
    def test_linear_drift_cancels_within_block(self):
        runs = [{'side': name, 'sample': {'p50Microseconds': 10 + i, 'p99Microseconds': 30 + i}}
                for i, name in enumerate('ABBA')]
        for result in summarize([{'runs': runs}]).values():
            self.assertEqual(result['medianPairedPercent'], 0)
            self.assertEqual(result['slowerBlocks'], 0)
            self.assertEqual(result['fasterBlocks'], 0)
        with self.assertRaises(ValueError):
            summarize([{'runs': runs[:-1]}])

    def test_control_uses_the_same_binary_and_comparisons_are_balanced(self):
        paths = set()

        def example(args, **kwargs):
            executable, path, mode = args
            self.assertNotIn(path, paths)
            paths.add(path)
            value = 110 if executable == 'new' else 100
            return json.dumps({'samples': 1000 if mode == 'synchronized' else 3000,
                               'name': mode + '-write-batch-1', 'p50Microseconds': value,
                               'p99Microseconds': value * 2})

        with patch('paired_writes.subprocess.check_output', side_effect=example):
            report = compare_writes({BASE: 'old', NEW: 'new'}, Path('data'), blocks=4)
        self.assertEqual(len(paths), 4 + 4 * 2 * 2 * 4)
        for mode in ['synchronized', 'buffered']:
            for case in ['comparison', 'control']:
                groups = [r for r in report['raw'] if r['mode'] == mode and r['case'] == case]
                self.assertEqual(len(groups), 4)
                self.assertEqual([''.join(s['side'] for s in r['runs']) for r in groups],
                                 ['ABBA', 'BAAB', 'ABBA', 'BAAB'])
                for result in report['summary'][mode][case].values():
                    self.assertAlmostEqual(result['medianPairedPercent'], 10 if case == 'comparison' else 0)

    def test_incomplete_trial_is_rejected(self):
        with patch('paired_writes.subprocess.check_output', return_value='{"samples": 0}'):
            with self.assertRaises(ValueError):
                compare_writes({BASE: 'old', NEW: 'new'}, Path('data'), blocks=4)


if __name__ == '__main__':
    unittest.main()
