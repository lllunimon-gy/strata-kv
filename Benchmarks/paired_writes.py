"""Adjacent single-write comparisons. A/A runs estimate noise without changing either binary."""
import json
import statistics
import subprocess

BASE = 'v0.4.1'
NEW = 'candidate'
MODES = ('synchronized', 'buffered')
CASES = ('control', 'comparison')


def summarize(rows):
    # Each side occupies the first and last slots or the two middle slots.
    # Their mean position is identical, cancelling a linear time trend across a group.
    result = {}
    for metric in ('p50Microseconds', 'p99Microseconds'):
        pairs = []
        for row in rows:
            sides = [[s['sample'][metric] for s in row['runs'] if s['side'] == side] for side in ('A', 'B')]
            if not all(len(s) == 2 and min(s) > 0 for s in sides):
                raise ValueError('Unbalanced or empty block')
            pairs.append(tuple(statistics.mean(s) for s in sides))
        ratios = [(b / a - 1) * 100 for a, b in pairs]
        result[metric] = {
            'medianA': statistics.median(a for a, b in pairs),
            'medianB': statistics.median(b for a, b in pairs),
            'medianPairedPercent': statistics.median(ratios),
            'medianAbsolutePairedPercent': statistics.median(abs(v) for v in ratios),
            'slowerBlocks': sum(v > 0 for v in ratios),
            'fasterBlocks': sum(v < 0 for v in ratios),
            'pairedPercent': ratios,
        }
    return result


def compare_writes(binaries, workspace, blocks=12):
    if blocks < 4 or blocks % 4:
        raise ValueError('Use a multiple of four blocks per mode and case')

    def measure(revision, mode, label):
        path = workspace / ('pair-' + label)
        sample = json.loads(subprocess.check_output([binaries[revision], path, mode], text=True, timeout=60))
        expected = 1000 if mode == 'synchronized' else 3000
        if sample['samples'] != expected or sample['name'] != mode + '-write-batch-1':
            raise ValueError('Unexpected single-write sample')
        return sample

    for mode in MODES:
        for rev in (BASE, NEW):
            measure(rev, mode, f'warmup-{mode}-{rev}')
    rows = []
    for i in range(blocks):
        # Reverse both the control's place and each side's position, independently.
        for mode in (MODES if i % 4 in (0, 3) else MODES[::-1]):
            for case in (CASES if (i // 2) % 2 == 0 else CASES[::-1]):
                order = 'ABBA' if i % 2 == 0 else 'BAAB'
                runs = []
                for slot, side in enumerate(order):
                    revision = NEW if side == 'B' and case == 'comparison' else BASE
                    sample = measure(revision, mode, f'{i}-{mode}-{case}-{slot}')
                    runs.append({'side': side, 'revision': revision, 'sample': sample})
                rows.append({'block': i + 1, 'mode': mode, 'case': case, 'runs': runs})
        print(f'paired block {i + 1}/{blocks}', flush=True)

    summary = {mode: {case: summarize([r for r in rows if r['mode'] == mode and r['case'] == case])
                      for case in CASES} for mode in MODES}
    return {
        'blocksPerCase': blocks, 'warmupsPerModeAndRevision': 1,
        'summary': summary, 'raw': rows,
        'notes': [
            'Uninstrumented Release builds. Each process runs just one workload on a fresh store.',
            'Each request writes one 256 B value, with 1000 synchronized or 3000 buffered requests.',
            'Verify commit count, per-commit sync count, no rotation, strict reopen and endpoint values.',
            'ABBA alternates with BAAB. Control uses the same baseline executable on both sides.',
            'Average the two per-process quantiles for each side of a block, then compute 100 * (B/A - 1).',
            'Median paired percent differs from the change of the two medians. All blocks are retained.',
            'A/A spread is descriptive, not a significance test. No device or durability extrapolation.'
        ]
    }
