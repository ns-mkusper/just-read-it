import hashlib
import importlib.util
import itertools
from functools import lru_cache
import json
from pathlib import Path
import shutil
import subprocess
import tempfile
from types import SimpleNamespace
import unittest
from unittest import mock
import wave

MODULE_PATH = Path(__file__).with_name('android_acoustic_accuracy.py')
spec = importlib.util.spec_from_file_location('android_acoustic_accuracy', MODULE_PATH)
diagnostic = importlib.util.module_from_spec(spec)
spec.loader.exec_module(diagnostic)


def fixture(count=100):
    words = ['word'] * count
    text = ' '.join(words)
    return {
        'corpus': text,
        'boundaries': [{'index': i, 'word': word} for i, word in enumerate(words)],
        'chunks': [{'index': 0, 'text': text, 'wav': 'just_read_it_android_1_0.wav'}],
        'cues': [{'wordIndex': i, 'chunkIndex': 0, 'localStartUs': i * 200000,
                  'hasReliableEnd': True}
                 for i in range(count)],
    }


def align(_index, _chunk, words):
    return [i * 200 for i in range(len(words))], len(words) * .2 + 1


class ComparisonTests(unittest.TestCase):
    def test_missing_duplicate_and_wrong_chunk_are_counted(self):
        data = fixture()
        data['cues'] = [c for c in data['cues'] if c['wordIndex'] != 0]
        data['cues'].append(dict(data['cues'][0]))
        next(c for c in data['cues'] if c['wordIndex'] == 2)['chunkIndex'] = 1
        summary, rows = diagnostic.compare_words(data, align)
        self.assertEqual(summary['words_total'], 100)
        self.assertEqual(summary['compared'], 97)
        self.assertEqual(summary['unavailable_or_ambiguous'], 3)
        self.assertEqual(summary['missing_cue_words'], 1)
        self.assertEqual(summary['duplicate_cue_words'], 1)
        self.assertEqual(summary['within_signed_window'], 97)
        self.assertFalse(summary['candidate_gate_passed'])
        self.assertEqual(rows[0]['failure'], 'missing or duplicate cue')
        self.assertEqual(rows[1]['failure'], 'missing or duplicate cue')
        self.assertEqual(rows[2]['failure'], 'cue mapped to wrong chunk')
        self.assertEqual(len(summary['failures']), 3)

    def test_extra_cue_index_cannot_silently_pass(self):
        data = fixture()
        data['cues'].append({'wordIndex': 999, 'chunkIndex': 0, 'localStartUs': 0})
        with self.assertRaisesRegex(ValueError, 'outside the document'):
            diagnostic.compare_words(data, align)

    def test_gate_includes_signed_edges_and_exactly_99_percent(self):
        data = fixture()
        data['cues'][1]['localStartUs'] -= 30000
        data['cues'][2]['localStartUs'] += 50000
        data['cues'][3]['localStartUs'] -= 30001
        summary, rows = diagnostic.compare_words(data, align)
        self.assertTrue(rows[1]['within_signed_window'])
        self.assertEqual(rows[1]['signed_error_ms'], -30)
        self.assertTrue(rows[2]['within_signed_window'])
        self.assertEqual(rows[2]['signed_error_ms'], 50)
        self.assertFalse(rows[3]['within_signed_window'])
        self.assertEqual(summary['within_signed_window'], 99)
        self.assertTrue(summary['candidate_gate_passed'])
        data['cues'][4]['localStartUs'] += 50001
        summary, _ = diagnostic.compare_words(data, align)
        self.assertEqual(summary['within_signed_window'], 98)
        self.assertFalse(summary['candidate_gate_passed'])

    def test_median_absolute_must_be_strictly_below_20(self):
        data = fixture()
        for cue in data['cues']:
            cue['localStartUs'] += 20000
        summary, _ = diagnostic.compare_words(data, align)
        self.assertTrue(summary['candidate_window_gate_passed'])
        self.assertEqual(summary['p50_absolute_error_ms_compared_only'], 20)
        self.assertFalse(summary['candidate_p50_absolute_gate_passed'])
        self.assertFalse(summary['candidate_gate_passed'])
        data['cues'][0]['localStartUs'] -= 1000
        summary, _ = diagnostic.compare_words(data, align)
        self.assertFalse(summary['candidate_gate_passed'])
        for cue in data['cues'][1:51]:
            cue['localStartUs'] -= 1000
        summary, _ = diagnostic.compare_words(data, align)
        self.assertEqual(summary['p50_absolute_error_ms_compared_only'], 19)
        self.assertTrue(summary['candidate_gate_passed'])

    def test_signed_and_absolute_percentiles_use_compared_values(self):
        data = fixture(4)
        for cue, delta in zip(data['cues'], [0, -30000, 10000, 50000]):
            cue['localStartUs'] += delta
        summary, _ = diagnostic.compare_words(data, align)
        self.assertEqual(summary['p50_signed_error_ms_compared_only'], 5)
        self.assertEqual(summary['p99_signed_error_ms_compared_only'], 50)
        self.assertEqual(summary['p50_absolute_error_ms_compared_only'], 20)
        self.assertEqual(summary['p99_absolute_error_ms_compared_only'], 50)

    def test_gate_is_exact_for_380_words(self):
        data = fixture(380)
        for cue in data['cues'][:3]:
            cue['chunkIndex'] = 1
        summary, _ = diagnostic.compare_words(data, align)
        self.assertEqual(summary['within_signed_window'], 377)
        self.assertTrue(summary['candidate_gate_passed'])
        data['cues'][3]['chunkIndex'] = 1
        summary, _ = diagnostic.compare_words(data, align)
        self.assertEqual(summary['within_signed_window'], 376)
        self.assertFalse(summary['candidate_gate_passed'])

    def test_unavailable_or_ambiguous_alignment_fails_every_word(self):
        data = fixture()
        def unavailable(*_args):
            raise ValueError('missing audio')
        summary, rows = diagnostic.compare_words(data, unavailable)
        self.assertEqual(summary['words_total'], 100)
        self.assertEqual(summary['compared'], 0)
        self.assertEqual(summary['unavailable_or_ambiguous'], 100)
        self.assertFalse(summary['candidate_gate_passed'])
        self.assertTrue(all('alignment unavailable' in row['failure'] for row in rows))
        self.assertIsNone(summary['p50_absolute_error_ms_compared_only'])

    def test_missing_reference_and_source_provenance_are_counted(self):
        data = fixture(3)
        data['playbackRate'] = 1.5
        data['backend'] = 'flite'
        data['cues'][0]['hasSourceTiming'] = True
        data['cues'][1]['hasSourceTiming'] = False
        data['cues'][2]['hasSourceTiming'] = True
        summary, rows = diagnostic.compare_words(data, lambda *_: ([0, None, 400], 2))
        self.assertEqual(summary['within_signed_window'], 2)
        self.assertEqual(rows[1]['failure'], 'reference missing or ambiguous')
        self.assertEqual(summary['cues_without_source_timing'], 1)
        self.assertEqual(summary['configured_playback_rate'], 1.5)
        self.assertIn('unmeasured', summary['playback_accuracy'])
        self.assertIn('not manually', summary['notice'])

    def test_source_comparison_is_not_rescaled_at_1_5(self):
        data = fixture(3)
        data['cues'][1]['localStartUs'] += 100000
        data['backend'] = 'flite'
        data['playbackRate'] = 1.0
        normal, normal_rows = diagnostic.compare_words(data, align)
        data['playbackRate'] = 1.5
        fast, fast_rows = diagnostic.compare_words(data, align)
        self.assertEqual(normal_rows, fast_rows)
        self.assertEqual(normal['within_signed_window'], fast['within_signed_window'])
        self.assertEqual(fast['configured_playback_rate'], 1.5)
        self.assertIn('unmeasured', fast['playback_accuracy'])
        self.assertTrue(all(status == 'unmeasured'
                            for routes in fast['actual_playback_by_rate_and_route'].values()
                            for status in routes.values()))
        self.assertIn('unknown', fast['reference_alignment_uncertainty'])
        self.assertIn('resolution, not validated accuracy', fast['notice'])

    def test_legacy_cue_with_unknown_or_unreliable_end_cannot_pass(self):
        data = fixture(3)
        data['cues'][0]['hasReliableEnd'] = False
        del data['cues'][1]['hasReliableEnd']
        summary, rows = diagnostic.compare_words(data, align)
        self.assertEqual(summary['targets_total'], 3)
        self.assertEqual(summary['within_signed_window'], 1)
        self.assertEqual(summary['unreliable_end_targets'], 1)
        self.assertEqual(summary['unknown_end_reliability_targets'], 1)
        self.assertFalse(rows[0]['within_signed_window'])
        self.assertIsNone(rows[0]['candidate_ms'])
        self.assertIsNone(rows[1]['cue_ms'])

    def test_invalid_cue_onset_is_failure(self):
        data = fixture()
        data['cues'][0]['localStartUs'] = -1
        summary, rows = diagnostic.compare_words(data, align)
        self.assertEqual(rows[0]['failure'], 'invalid cue onset')
        self.assertEqual(summary['unavailable_or_ambiguous'], 1)


def source_fixture():
    return {
        'corpus': 'one two three four', 'backend': 'flite', 'playbackRate': 1.5,
        'cueRepresentation': 'source-ranges', 'cues': [],
        'boundaries': [
            {'index': 0, 'start': 0, 'end': 3, 'word': 'one'},
            {'index': 1, 'start': 4, 'end': 7, 'word': 'two'},
            {'index': 2, 'start': 8, 'end': 13, 'word': 'three'},
            {'index': 3, 'start': 14, 'end': 18, 'word': 'four'},
        ],
        'chunks': [
            {'index': 0, 'text': 'one two ', 'wav': 'just_read_it_flite_start_1.wav'},
            {'index': 1, 'text': 'three four', 'wav': 'just_read_it_flite_queue_2_0.wav'},
        ],
        'sourceRanges': [
            {'textStart': 0, 'textLength': 8, 'timings': [
                {'textStart': 0, 'textEnd': 3, 'startUs': 0, 'endUs': 100000, 'hasReliableEnd': True},
                {'textStart': 4, 'textEnd': 7, 'startUs': 200000, 'endUs': 300000, 'hasReliableEnd': True},
            ]},
            {'textStart': 8, 'textLength': 10, 'timings': [
                {'textStart': 0, 'textEnd': 5, 'startUs': 0, 'endUs': 100000, 'hasReliableEnd': True},
                {'textStart': 6, 'textEnd': 10, 'startUs': 200000, 'endUs': 300000, 'hasReliableEnd': True},
            ]},
        ],
    }


class SourceRangeTests(unittest.TestCase):
    def test_empty_word_cues_use_source_ranges_and_chunk_local_times(self):
        data = source_fixture()
        summary, rows = diagnostic.compare_words(data, align)
        self.assertEqual(summary['within_signed_window'], 4)
        self.assertEqual([row['cue_ms'] for row in rows], [0, 200, 0, 200])
        self.assertTrue(summary['source_timing_provenance_available'])
        self.assertIn('unmeasured', summary['playback_accuracy'])
        self.assertEqual(summary['configured_playback_rate'], 1.5)
        # Old derived or stale word cues must not override source ranges.
        data['cues'] = [{'wordIndex': 0, 'chunkIndex': 0, 'localStartUs': 999999}]
        self.assertEqual(diagnostic.compare_words(data, align)[0]['within_signed_window'], 4)

    def test_multiword_and_partial_ranges_are_failures_not_group_onsets(self):
        data = source_fixture()
        data['sourceRanges'][0]['timings'] = [
            {'textStart': 0, 'textEnd': 7, 'startUs': 0, 'endUs': 300000, 'hasReliableEnd': True}]
        data['sourceRanges'][1]['timings'][0]['textEnd'] = 3
        summary, rows = diagnostic.compare_words(data, align)
        self.assertEqual(summary['within_signed_window'], 1)
        self.assertEqual(summary['unavailable_or_ambiguous'], 3)
        self.assertTrue(all('ambiguous, partial, or multiword' in rows[i]['failure']
                            and rows[i]['cue_ms'] is None for i in (0, 1, 2)))
        data['backend'] = 'android'
        summary, rows = diagnostic.compare_words(data, align)
        self.assertEqual(summary['within_signed_window'], 2)
        self.assertEqual(summary['targets_total'], 3)
        self.assertEqual(summary['grouped_interior_words'], 1)
        self.assertFalse(rows[1]['scored'])
        self.assertIsNone(rows[1]['cue_ms'])
        self.assertEqual(rows[0]['candidate_ms'], 0)

    def test_android_group_uses_first_independent_reference_and_missing_fails(self):
        data = source_fixture()
        data['backend'] = 'android'
        data['sourceRanges'][0]['timings'] = [
            {'textStart': 0, 'textEnd': 7, 'startUs': 40000, 'endUs': 300000, 'hasReliableEnd': True}]
        def reference(index, _chunk, _words):
            return ([10, 200] if index == 0 else [0, 200]), 2
        summary, rows = diagnostic.compare_words(data, reference)
        self.assertEqual(summary['targets_total'], 3)
        self.assertEqual(summary['within_signed_window'], 3)
        self.assertEqual(rows[0]['candidate_ms'], 10)
        self.assertEqual(rows[0]['signed_error_ms'], 30)
        self.assertFalse(rows[1]['scored'])
        self.assertIsNone(rows[1]['candidate_ms'])
        def missing(index, _chunk, _words):
            return ([None, 200] if index == 0 else [0, 200]), 2
        summary, rows = diagnostic.compare_words(data, missing)
        self.assertEqual(summary['targets_total'], 3)
        self.assertEqual(summary['within_signed_window'], 2)
        self.assertEqual(rows[0]['failure'], 'reference missing or ambiguous')
        self.assertFalse(rows[1]['scored'])

    def test_partially_covered_android_group_does_not_use_first_onset(self):
        data = source_fixture()
        data['backend'] = 'android'
        data['sourceRanges'][0]['timings'] = [
            {'textStart': 0, 'textEnd': 6, 'startUs': 0, 'endUs': 300000, 'hasReliableEnd': True}]
        summary, rows = diagnostic.compare_words(data, align)
        self.assertEqual(summary['targets_total'], 4)
        self.assertEqual(summary['within_signed_window'], 2)
        self.assertTrue(rows[0]['scored'])
        self.assertTrue(rows[1]['scored'])
        self.assertIsNone(rows[0]['cue_ms'])
        self.assertIsNone(rows[1]['cue_ms'])

    def test_ambiguous_android_group_never_excludes_words(self):
        data = source_fixture()
        data['backend'] = 'android'
        data['sourceRanges'][0]['timings'].append(
            {'textStart': 0, 'textEnd': 7, 'startUs': 0, 'endUs': 300000, 'hasReliableEnd': True})
        summary, rows = diagnostic.compare_words(data, align)
        self.assertEqual(summary['targets_total'], 4)
        self.assertEqual(summary['within_signed_window'], 2)
        self.assertTrue(rows[0]['scored'])
        self.assertTrue(rows[1]['scored'])
        self.assertEqual(summary['grouped_interior_words'], 0)

    def test_unknown_end_fails_highlight_even_when_onset_is_exact(self):
        data = source_fixture()
        data['sourceRanges'][0]['timings'][0]['hasReliableEnd'] = False
        summary, rows = diagnostic.compare_words(data, align)
        self.assertEqual(summary['targets_total'], 4)
        self.assertEqual(summary['within_signed_window'], 3)
        self.assertEqual(summary['unavailable_or_ambiguous'], 1)
        self.assertEqual(summary['unreliable_end_targets'], 1)
        self.assertEqual(summary['cues_without_source_timing'], 0)
        self.assertEqual(rows[0]['failure'], 'highlight unavailable: source end is unreliable')
        self.assertFalse(rows[0]['has_reliable_end'])
        self.assertIsNone(rows[0]['cue_ms'])
        self.assertIn('unmeasured', summary['seek_accuracy'])
        self.assertIn('unmeasured', summary['playback_accuracy'])

    def test_missing_or_invalid_end_flag_fails_closed(self):
        for flag in (None, 'true', 1):
            with self.subTest(flag=flag):
                data = source_fixture()
                timing = data['sourceRanges'][0]['timings'][0]
                if flag is None:
                    del timing['hasReliableEnd']
                else:
                    timing['hasReliableEnd'] = flag
                summary, rows = diagnostic.compare_words(data, align)
                self.assertEqual(summary['targets_total'], 4)
                self.assertEqual(summary['within_signed_window'], 3)
                self.assertEqual(summary['unknown_end_reliability_targets'], 1)
                self.assertEqual(rows[0]['failure'],
                                 'highlight unavailable: source end reliability unknown')

    def test_unreliable_android_group_remains_one_failed_target(self):
        data = source_fixture()
        data['backend'] = 'android'
        data['sourceRanges'][0]['timings'] = [
            {'textStart': 0, 'textEnd': 7, 'startUs': 0, 'endUs': 300000,
             'hasReliableEnd': False}]
        summary, rows = diagnostic.compare_words(data, align)
        self.assertEqual(summary['targets_total'], 3)
        self.assertEqual(summary['within_signed_window'], 2)
        self.assertEqual(summary['unreliable_end_targets'], 1)
        self.assertEqual(rows[0]['failure'], 'highlight unavailable: source end is unreliable')
        self.assertFalse(rows[1]['scored'])
        self.assertIsNone(rows[1]['cue_ms'])

    def test_missing_duplicate_and_invalid_ranges_are_failures(self):
        data = source_fixture()
        first = data['sourceRanges'][0]['timings']
        first.append(dict(first[0]))
        first.pop(1)
        data['sourceRanges'][1]['timings'][0]['endUs'] = 10_000_000
        summary, rows = diagnostic.compare_words(data, align)
        self.assertEqual(summary['within_signed_window'], 1)
        self.assertEqual(summary['missing_cue_words'], 1)
        self.assertEqual(summary['duplicate_cue_words'], 1)
        self.assertEqual(rows[2]['failure'], 'invalid source timing range')

    def test_source_offsets_are_utf16_code_units(self):
        data = source_fixture()
        data['corpus'] = '😀one'
        data['chunks'] = [{'index': 0, 'text': '😀one',
                           'wav': 'just_read_it_flite_start_1.wav'}]
        data['boundaries'] = [{'index': 0, 'start': 2, 'end': 5, 'word': 'one'}]
        data['sourceRanges'] = [{'textStart': 0, 'textLength': 5, 'timings': [
            {'textStart': 2, 'textEnd': 5, 'startUs': 0, 'endUs': 100000, 'hasReliableEnd': True}]}]
        summary, rows = diagnostic.compare_words(data, align)
        self.assertEqual(summary['within_signed_window'], 1)
        self.assertEqual(rows[0]['cue_ms'], 0)

    def test_malformed_offsets_fail_closed(self):
        data = source_fixture()
        data['sourceRanges'][1]['textStart'] = 9
        with self.assertRaisesRegex(ValueError, 'chunk offsets'):
            diagnostic.compare_words(data, align)
        data = source_fixture()
        data['boundaries'][2]['start'] = 9
        with self.assertRaisesRegex(ValueError, 'boundary offsets'):
            diagnostic.compare_words(data, align)
        data = source_fixture()
        data['sourceRanges'][0]['timings'][0]['textEnd'] = 100
        summary, _ = diagnostic.compare_words(data, align)
        self.assertEqual(summary['within_signed_window'], 2)


class FakeSegment:
    def __init__(self, word, index):
        self.word = word
        self.start_frame = index * 20
        self.end_frame = self.start_frame + 10


class CandidateMappingTests(unittest.TestCase):
    @staticmethod
    def map_words(expected, emitted):
        segments = [FakeSegment(word, i) for i, word in enumerate(emitted)]
        return diagnostic.unique_candidate_onsets(expected, segments, 100)

    def test_missing_word_is_one_failure_and_others_keep_original_times(self):
        data = fixture(3)
        words = ['one', 'two', 'three']
        data['corpus'] = data['chunks'][0]['text'] = ' '.join(words)
        for boundary, word in zip(data['boundaries'], words):
            boundary['word'] = word
        segments = [FakeSegment('one', 0), FakeSegment('three', 2)]
        onsets = diagnostic.unique_candidate_onsets(words, segments, 2)
        self.assertEqual(onsets, [0, None, 400])
        summary, rows = diagnostic.compare_words(data, lambda *_: (onsets, 2))
        self.assertEqual(summary['targets_total'], 3)
        self.assertEqual(summary['within_signed_window'], 2)
        self.assertEqual(summary['unavailable_or_ambiguous'], 1)
        self.assertEqual(rows[1]['failure'], 'reference missing or ambiguous')

    def test_repeated_expected_or_emitted_words_are_ambiguous(self):
        self.assertEqual(self.map_words(['a', 'a', 'b'], ['a', 'b']),
                         [None, None, 200])
        self.assertEqual(self.map_words(['a', 'b'], ['a', 'a', 'b']),
                         [None, 400])
        self.assertEqual(self.map_words(['a', 'b', 'a', 'c'], ['a', 'b', 'c']),
                         [0, 200, None, 400])

    def test_substitution_and_out_of_order_do_not_guess(self):
        self.assertEqual(self.map_words(['a', 'b', 'c'], ['a', 'x', 'c']),
                         [0, None, 400])
        self.assertEqual(self.map_words(['a', 'b', 'c'], ['b', 'a', 'c']),
                         [None, None, 400])
        self.assertEqual(self.map_words(['a', 'b'], ['b', 'a']), [None, None])

    def test_invalid_and_nonmonotonic_times_only_fail_affected_words(self):
        segments = [FakeSegment(word, i) for i, word in enumerate(['a', 'b', 'c', 'd'])]
        segments[1].end_frame = -1
        self.assertEqual(diagnostic.unique_candidate_onsets(['a', 'b', 'c', 'd'], segments, 2),
                         [0, None, 400, 600])
        segments[1].end_frame = 30
        segments[2].start_frame = segments[1].start_frame
        self.assertEqual(diagnostic.unique_candidate_onsets(['a', 'b', 'c', 'd'], segments, 2),
                         [0, None, None, 600])

    def test_exhaustive_short_sequences_match_all_optimal_paths(self):
        sequences = [p for n in range(4) for p in itertools.product(('a', 'b'), repeat=n)]
        for expected in sequences:
            for emitted in sequences:
                @lru_cache(None)
                def paths(i, j):
                    if i == len(expected) and j == len(emitted):
                        return 0, ((),)
                    choices = []
                    if i < len(expected):
                        cost, tails = paths(i + 1, j)
                        choices.append((cost + 1, [(None,) + t for t in tails]))
                    if j < len(emitted):
                        cost, tails = paths(i, j + 1)
                        choices.append((cost + 1, list(tails)))
                    if i < len(expected) and j < len(emitted):
                        cost, tails = paths(i + 1, j + 1)
                        same = expected[i] == emitted[j]
                        choices.append((cost + (not same),
                                        [((j if same else None),) + t for t in tails]))
                    best = min(c for c, _ in choices)
                    return best, tuple(t for c, group in choices if c == best for t in group)
                _, optimal = paths(0, 0)
                want = []
                for i in range(len(expected)):
                    options = {path[i] for path in optimal}
                    want.append(next(iter(options)) * 200
                                if len(options) == 1 and None not in options else None)
                self.assertEqual(self.map_words(expected, emitted), want,
                                 (expected, emitted))


class FakeDecoder:
    def __init__(self, **_kwargs):
        self.words = []

    def lookup_word(self, _word):
        return 'W ER D'

    def set_align_text(self, text):
        self.words = text.split()

    def start_utt(self):
        pass

    def process_raw(self, _pcm, full_utt):
        assert full_utt

    def end_utt(self):
        pass

    def seg(self):
        return [FakeSegment(word, i) for i, word in enumerate(self.words)]


def fake_ffmpeg(args, **_kwargs):
    if args == ['ffmpeg', '-version']:
        return SimpleNamespace(stdout='ffmpeg version test\n', stderr='')
    with wave.open(str(args[-1]), 'wb') as audio:
        audio.setnchannels(1)
        audio.setsampwidth(2)
        audio.setframerate(16000)
        audio.writeframes(bytes(16000 * 2 * 77))


class HostIntegrationTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.source = self.root / 'source'
        self.source.mkdir()
        self.data = fixture(380)
        self.metadata = self.source / 'acoustic-metadata.json'
        self.write_metadata()
        (self.source / self.data['chunks'][0]['wav']).write_bytes(b'fixture-input')
        # The old tool overwrote this file; it must remain untouched.
        (self.source / 'resampled-000.wav').write_bytes(b'preserve me')
        self.patches = [
            mock.patch('builtins.print'),
            mock.patch.object(diagnostic, 'check_dependencies', return_value=FakeDecoder),
            mock.patch.object(diagnostic, 'run', side_effect=fake_ffmpeg),
            mock.patch.object(diagnostic, 'version', return_value='5.1.1'),
        ]
        for patch in self.patches:
            patch.start()
            self.addCleanup(patch.stop)

    def write_metadata(self):
        self.metadata.write_text(json.dumps(self.data), encoding='utf-8')

    def test_cli_gate_status_and_reports(self):
        for i in range(4):
            self.data['cues'][i]['chunkIndex'] = 2
        self.write_metadata()
        output = self.root / 'failed-result'
        result = diagnostic.main(['--analyze', str(self.source), '--output', str(output)])
        self.assertEqual(result, 1)
        report = json.loads((output / 'report.json').read_text())
        self.assertEqual(report['within_signed_window'], 376)
        self.assertFalse(report['candidate_gate_passed'])
        self.assertEqual(len(report['failures']), 4)
        self.assertTrue((output / 'words.csv').exists())
        self.assertEqual((self.source / 'resampled-000.wav').read_bytes(), b'preserve me')
        self.data['cues'][3]['chunkIndex'] = 0
        self.write_metadata()
        passed = self.root / 'passed-result'
        self.assertEqual(diagnostic.main(['--analyze', str(self.source), '--output', str(passed)]), 0)
        self.assertEqual(json.loads((passed / 'report.json').read_text())['within_signed_window'], 377)

    def test_candidate_report_keeps_other_words_when_one_token_is_missing(self):
        words = ['alpha'] + ['word'] * 379
        self.data['corpus'] = self.data['chunks'][0]['text'] = ' '.join(words)
        for boundary, word in zip(self.data['boundaries'], words):
            boundary['word'] = word
        self.write_metadata()
        class MissingFirstDecoder(FakeDecoder):
            def seg(self):
                return [FakeSegment(word, i) for i, word in enumerate(self.words) if i != 0]
        output = self.root / 'missing-token'
        with mock.patch.object(diagnostic, 'check_dependencies', return_value=MissingFirstDecoder):
            status = diagnostic.main(['--analyze', str(self.source), '--output', str(output)])
        report = json.loads((output / 'report.json').read_text())
        self.assertEqual(status, 0)
        self.assertEqual(report['targets_total'], 380)
        self.assertEqual(report['within_signed_window'], 379)
        self.assertEqual(report['unavailable_or_ambiguous'], 1)
        self.assertEqual(report['failures'][0]['index'], 0)
        self.assertEqual(report['failures'][0]['failure'], 'reference missing or ambiguous')
        self.assertIn('minimum-edit', report['candidate_token_mapping'])

    def test_hash_bound_annotations_count_missing_and_duplicate_rows(self):
        wav = self.source / self.data['chunks'][0]['wav']
        with wave.open(str(wav), 'wb') as audio:
            audio.setnchannels(1)
            audio.setsampwidth(2)
            audio.setframerate(16000)
            audio.writeframes(bytes(16000 * 2 * 77))
        self.data['cueRepresentation'] = 'source-ranges'
        self.data['cues'] = []
        self.data['boundaries'] = [
            {'index': i, 'start': i * 5, 'end': i * 5 + 4, 'word': 'word'}
            for i in range(380)]
        self.data['sourceRanges'] = [{
            'textStart': 0, 'textLength': len(self.data['corpus']),
            'timings': [{'textStart': i * 5, 'textEnd': i * 5 + 4,
                         'startUs': i * 200000, 'endUs': i * 200000 + 100000, 'hasReliableEnd': True}
                        for i in range(380)]}]
        self.write_metadata()
        annotation = {
            'version': 1,
            'corpus_sha256': hashlib.sha256(self.data['corpus'].encode()).hexdigest(),
            'wav_sha256': {wav.name: hashlib.sha256(wav.read_bytes()).hexdigest()},
            'reviewer': 'independent reviewer', 'method': 'listening and waveform',
            'words': [{'index': i, 'word': 'word', 'chunk': 0,
                       'status': 'accepted', 'onset_ms': i * 200}
                      for i in range(380)],
        }
        annotation['words'].pop(0)
        annotation['words'].append(dict(annotation['words'][0]))
        annotation['words'][1]['word'] = 'wrong'
        path = self.root / 'annotations.json'
        path.write_text(json.dumps(annotation))
        output = self.root / 'annotated'
        status = diagnostic.main(['--analyze', str(self.source), '--output', str(output),
                                  '--annotations', str(path)])
        self.assertEqual(status, 0)  # 377/380 exceeds the 99% gate
        report = json.loads((output / 'annotation-report.json').read_text())
        self.assertEqual(report['within_signed_window'], 377)
        self.assertEqual(report['unavailable_or_ambiguous'], 3)
        self.assertIn('unmeasured', report['playback_accuracy'])
        self.assertIn('self-declared', report['notice'])
        self.assertTrue((output / 'annotation-words.csv').is_file())
        self.data['sourceRanges'][0]['timings'][3]['hasReliableEnd'] = False
        self.write_metadata()
        missing_end = self.root / 'annotation-missing-end'
        self.assertEqual(diagnostic.main(['--analyze', str(self.source), '--output', str(missing_end),
                                          '--annotations', str(path)]), 1)
        second = json.loads((missing_end / 'annotation-report.json').read_text())
        self.assertEqual(second['within_signed_window'], 376)
        self.assertEqual(second['targets_total'], 380)
        self.assertEqual(second['unreliable_end_targets'], 1)
        annotation['wav_sha256'][wav.name] = 'incorrect'
        path.write_text(json.dumps(annotation))
        with self.assertRaisesRegex(ValueError, 'hashes'):
            diagnostic.main(['--analyze', str(self.source), '--output', str(self.root / 'bad-hash'),
                             '--annotations', str(path)])

    def test_output_inside_source_is_rejected(self):
        with self.assertRaisesRegex(ValueError, 'inside the source'):
            diagnostic.main(['--analyze', str(self.source), '--output', str(self.source / 'new')])
        self.assertFalse((self.source / 'new').exists())

    def test_existing_output_is_never_overwritten(self):
        output = self.root / 'existing'
        output.mkdir()
        (output / 'report.json').write_text('keep')
        with self.assertRaises(FileExistsError):
            diagnostic.main(['--analyze', str(self.source), '--output', str(output)])
        self.assertEqual((output / 'report.json').read_text(), 'keep')
        self.assertEqual((self.source / 'resampled-000.wav').read_bytes(), b'preserve me')

    def test_scratch_is_removed_on_success_and_alignment_failure(self):
        original = tempfile.TemporaryDirectory
        created = []
        def tracked(*args, **kwargs):
            kwargs['dir'] = self.root
            temp = original(*args, **kwargs)
            created.append(Path(temp.name))
            return temp
        with mock.patch.object(diagnostic.tempfile, 'TemporaryDirectory', side_effect=tracked):
            self.assertEqual(diagnostic.main(['--analyze', str(self.source), '--output', str(self.root / 'ok')]), 0)
            def fail_conversion(args, **kwargs):
                if args == ['ffmpeg', '-version']:
                    return fake_ffmpeg(args, **kwargs)
                raise OSError('ffmpeg failed')
            with mock.patch.object(diagnostic, 'run', side_effect=fail_conversion):
                self.assertEqual(diagnostic.main(['--analyze', str(self.source), '--output', str(self.root / 'bad')]), 1)
        self.assertEqual(len(created), 2)
        self.assertTrue(all(not path.exists() for path in created))
        report = json.loads((self.root / 'bad/report.json').read_text())
        self.assertEqual(report['unavailable_or_ambiguous'], 380)


class ProjectRegenerationTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.source = self.root / 'source'
        self.source.mkdir()
        project = MODULE_PATH.parent.parent
        for name in ('pubspec.yaml', 'pubspec.lock', 'lib/main.dart',
                     'lib/services/tts_service.dart', *diagnostic.ANDROID_SOURCES):
            destination = self.source / name
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(project / name, destination)
        self.package = 'com.example.just_read_it.acousticdiagabcdef123456'
        self.original = {name: (self.source / name).read_bytes()
                         for name in ('pubspec.yaml', 'pubspec.lock', *diagnostic.ANDROID_SOURCES)}

    def write_scaffold(self, destination):
        for name in diagnostic.ANDROID_GENERATED_FILES:
            file = destination / name
            file.parent.mkdir(parents=True, exist_ok=True)
            file.write_text('generated')
        gradle = destination / 'android/app/build.gradle.kts'
        gradle.write_text('namespace = "com.example.just_read_it"\n'
                          'applicationId = "com.example.just_read_it"\n')

    def test_missing_generated_files_trigger_create_and_restore_lock(self):
        destination = self.root / 'copy'
        def fake_create(args, **kwargs):
            self.assertEqual(args, ['flutter', 'create', '--no-pub', '--no-overwrite',
                                    '--platforms=android', '--project-name', 'just_read_it', '.'])
            self.assertEqual(kwargs['cwd'], destination)
            self.write_scaffold(destination)
            (destination / 'pubspec.lock').write_text('flutter rewrote this')
        with mock.patch.object(diagnostic, 'run', side_effect=fake_create) as call:
            diagnostic.prepare_copy(self.source, destination, self.package)
        call.assert_called_once()
        self.assertEqual((destination / 'pubspec.lock').read_bytes(), self.original['pubspec.lock'])
        self.assertEqual((destination / diagnostic.ANDROID_SOURCES[1]).read_bytes(),
                         self.original[diagnostic.ANDROID_SOURCES[1]])
        for name, content in self.original.items():
            self.assertEqual((self.source / name).read_bytes(), content)
        self.assertIn(self.package, (destination / 'android/app/build.gradle.kts').read_text())

    def test_flite_instrumentation_is_confined_to_copy(self):
        self.write_scaffold(self.source)
        original = (self.source / 'lib/services/tts_service.dart').read_text()
        destination = self.root / 'copy'
        diagnostic.prepare_copy(self.source, destination, self.package, backend='flite')
        instrumented = (destination / 'lib/services/tts_service.dart').read_text()
        self.assertIn("File('${firstFile.path}.txt').writeAsString(chunks.first", instrumented)
        self.assertIn("File('${file.path}.txt').writeAsString(chunks[index]", instrumented)
        self.assertEqual((self.source / 'lib/services/tts_service.dart').read_text(), original)
        self.assertEqual((destination / diagnostic.ANDROID_SOURCES[2]).read_bytes(),
                         self.original[diagnostic.ANDROID_SOURCES[2]])

    def test_flite_changed_capture_anchor_fails_closed(self):
        self.write_scaffold(self.source)
        service = self.source / 'lib/services/tts_service.dart'
        service.write_text(service.read_text().replace(
            'final firstDuration = await wavDuration(firstFile);', 'changed anchor'))
        with self.assertRaisesRegex(RuntimeError, 'Flite source capture point'):
            diagnostic.prepare_copy(self.source, self.root / 'copy', self.package, backend='flite')

    def test_existing_complete_scaffold_does_not_run_create(self):
        self.write_scaffold(self.source)
        with mock.patch.object(diagnostic, 'run') as call:
            diagnostic.prepare_copy(self.source, self.root / 'copy', self.package)
        call.assert_not_called()

    def test_partial_scaffold_triggers_create(self):
        self.write_scaffold(self.source)
        (self.source / 'android/settings.gradle.kts').unlink()
        destination = self.root / 'copy'
        def fake_create(_args, **_kwargs):
            (destination / 'android/settings.gradle.kts').write_text('generated')
        with mock.patch.object(diagnostic, 'run', side_effect=fake_create) as call:
            diagnostic.prepare_copy(self.source, destination, self.package)
        call.assert_called_once()
        self.assertTrue((destination / 'android/settings.gradle.kts').is_file())
        self.assertFalse((self.source / 'android/settings.gradle.kts').exists())

    def test_create_failure_restores_lock_in_copy(self):
        destination = self.root / 'copy'
        def fake_create(_args, **_kwargs):
            (destination / 'pubspec.lock').write_text('overwritten')
            raise subprocess.CalledProcessError(1, 'flutter create')
        with mock.patch.object(diagnostic, 'run', side_effect=fake_create):
            with self.assertRaises(subprocess.CalledProcessError):
                diagnostic.prepare_copy(self.source, destination, self.package)
        self.assertEqual((destination / 'pubspec.lock').read_bytes(), self.original['pubspec.lock'])
        self.assertEqual((self.source / 'pubspec.lock').read_bytes(), self.original['pubspec.lock'])

    def test_create_that_changes_protected_source_fails(self):
        destination = self.root / 'copy'
        def fake_create(_args, **_kwargs):
            self.write_scaffold(destination)
            (destination / diagnostic.ANDROID_SOURCES[1]).write_text('overwritten')
            (destination / 'pubspec.lock').write_text('overwritten')
        with mock.patch.object(diagnostic, 'run', side_effect=fake_create):
            with self.assertRaisesRegex(RuntimeError, 'changed protected files'):
                diagnostic.prepare_copy(self.source, destination, self.package)
        self.assertEqual((destination / 'pubspec.lock').read_bytes(), self.original['pubspec.lock'])
        self.assertEqual((self.source / diagnostic.ANDROID_SOURCES[1]).read_bytes(),
                         self.original[diagnostic.ANDROID_SOURCES[1]])

    @unittest.skipUnless(shutil.which('flutter'), 'Flutter SDK not available')
    def test_real_flutter_create_from_clean_checkout_layout(self):
        destination = self.root / 'copy'
        def real_create(args, **kwargs):
            return subprocess.run(args, check=True, capture_output=True, text=True, **kwargs)
        with mock.patch.object(diagnostic, 'run', side_effect=real_create):
            diagnostic.prepare_copy(self.source, destination, self.package)
        for name in diagnostic.ANDROID_GENERATED_FILES:
            self.assertTrue((destination / name).is_file(), name)
        self.assertEqual((destination / 'pubspec.lock').read_bytes(), self.original['pubspec.lock'])
        self.assertEqual((destination / 'pubspec.yaml').read_bytes(), self.original['pubspec.yaml'])
        manifest, main, bridge = diagnostic.ANDROID_SOURCES
        self.assertEqual((destination / main).read_bytes(), self.original[main])
        self.assertEqual((destination / manifest).read_text(),
                         self.original[manifest].decode().replace(
                             'android:name=".MainActivity"',
                             'android:name="com.example.just_read_it.MainActivity"'))
        original_bridge = self.original[bridge].decode()
        call = 'val status = current.synthesizeToFile(request.text, Bundle(), request.file, request.id)'
        instrumented = ('File(request.file.absolutePath + ".txt").writeText(request.text, Charsets.UTF_8)\n'
                        '            ' + call)
        self.assertEqual((destination / bridge).read_text(), original_bridge.replace(call, instrumented))
        for name, content in self.original.items():
            self.assertEqual((self.source / name).read_bytes(), content)


class CaptureSafetyTests(unittest.TestCase):
    def test_flite_capture_forwards_rate_and_retains_actual_wavs(self):
        with tempfile.TemporaryDirectory() as temp:
            output = Path(temp) / 'out'
            output.mkdir()
            commands = []
            names = ['just_read_it_flite_start_1.wav',
                     'just_read_it_flite_queue_2_0.wav']
            def prepare(_root, destination, _package, backend):
                self.assertEqual(backend, 'flite')
                lib = destination / 'android/app/src/main/jniLibs/arm64-v8a/librust_core.so'
                lib.parent.mkdir(parents=True)
                lib.write_bytes(b'native')
                (destination / 'pubspec.lock').write_text('resolved')
            def fake_run(args, **_kwargs):
                commands.append(args)
                if args[-2:] == ['getprop', 'ro.kernel.qemu']:
                    return SimpleNamespace(stdout='1')
                if args == ['flutter', '--version', '--machine']:
                    return SimpleNamespace(stdout='{}')
                if args[:2] in (['flutter', 'pub'], ['flutter', 'drive']):
                    return SimpleNamespace(stdout='')
                if args[-1] == 'cache/acoustic-metadata.json':
                    return SimpleNamespace(stdout=json.dumps({
                        'backend': 'flite', 'playbackRate': 1.5,
                        'chunks': [{'wav': name} for name in names],
                    }).encode())
                if args[-1].startswith('cache/just_read_it_flite_'):
                    return SimpleNamespace(stdout=b'RIFF' + args[-1].encode())
                if 'uninstall' in args:
                    return SimpleNamespace(stdout='Success', stderr='')
                raise AssertionError(args)
            with mock.patch.object(diagnostic, 'package_installed', side_effect=[False, True]), \
                 mock.patch.object(diagnostic, 'prepare_copy', side_effect=prepare), \
                 mock.patch.object(diagnostic, 'run', side_effect=fake_run), \
                 mock.patch.object(diagnostic, 'candidate_align', return_value=0), \
                 mock.patch('builtins.print'):
                self.assertEqual(diagnostic.capture(['adb', '-s', 'emulator-test'], output,
                                                   FakeDecoder, backend='flite', rate=1.5), 0)
            drive = next(c for c in commands if c[:2] == ['flutter', 'drive'])
            self.assertIn('--dart-define=JRI_ACOUSTIC_BACKEND=flite', drive)
            self.assertIn('--dart-define=JRI_ACOUSTIC_RATE=1.5', drive)
            self.assertTrue(all((output / 'source' / name).read_bytes().startswith(b'RIFF')
                                for name in names))
            self.assertTrue((output / 'native-libraries-sha256.json').is_file())
            self.assertEqual(commands[-1][-2], 'uninstall')

    def test_failed_drive_cleans_only_temporary_package_and_build(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            build = []
            commands = []
            def prepare(_root, destination, _package):
                destination.mkdir()
                (destination / 'pubspec.lock').write_text('resolved')
                build.append(destination.parent)
            def fake_run(args, **_kwargs):
                commands.append(args)
                if args == ['flutter', '--version', '--machine']:
                    return SimpleNamespace(stdout='{}', stderr='')
                if args == ['flutter', 'pub', 'get']:
                    return SimpleNamespace(stdout='', stderr='')
                if args[:3] == ['flutter', 'drive', '-d']:
                    raise subprocess.CalledProcessError(1, args)
                if args[-2:] == ['getprop', 'ro.kernel.qemu']:
                    return SimpleNamespace(stdout='1', stderr='')
                if 'uninstall' in args:
                    return SimpleNamespace(stdout='Success', stderr='')
                raise AssertionError(args)
            output = root / 'retained-output'
            output.mkdir()
            with mock.patch.object(diagnostic, 'package_installed', side_effect=[False, True]), \
                 mock.patch.object(diagnostic, 'prepare_copy', side_effect=prepare), \
                 mock.patch.object(diagnostic, 'run', side_effect=fake_run), \
                 mock.patch.object(diagnostic.secrets, 'token_hex', return_value='abcdef123456'), \
                 mock.patch('builtins.print'):
                with self.assertRaises(subprocess.CalledProcessError):
                    diagnostic.capture(['adb', '-s', 'emulator-test'], output, FakeDecoder)
            self.assertTrue(output.exists())
            self.assertEqual((output / 'resolved-pubspec.lock').read_text(), 'resolved')
            self.assertEqual((output / 'flutter-version.json').read_text(), '{}')
            self.assertEqual(len(build), 1)
            self.assertFalse(build[0].exists())
            self.assertEqual(commands[-1], ['adb', '-s', 'emulator-test', 'uninstall',
                            'com.example.just_read_it.acousticdiagabcdef123456'])

    def test_interrupt_cleans_temporary_package_and_build(self):
        with tempfile.TemporaryDirectory() as temp:
            output = Path(temp) / 'out'
            output.mkdir()
            builds = []
            commands = []
            def prepare(_root, destination, _package):
                destination.mkdir()
                (destination / 'pubspec.lock').write_text('resolved')
                builds.append(destination.parent)
            def fake_run(args, **_kwargs):
                commands.append(args)
                if args[-2:] == ['getprop', 'ro.kernel.qemu']:
                    return SimpleNamespace(stdout='1', stderr='')
                if args == ['flutter', '--version', '--machine']:
                    return SimpleNamespace(stdout='{}', stderr='')
                if args == ['flutter', 'pub', 'get']:
                    return SimpleNamespace(stdout='', stderr='')
                if args[:2] == ['flutter', 'drive']:
                    raise KeyboardInterrupt
                if 'uninstall' in args:
                    return SimpleNamespace(stdout='Success', stderr='')
                raise AssertionError(args)
            with mock.patch.object(diagnostic, 'package_installed', side_effect=[False, True]), \
                 mock.patch.object(diagnostic, 'prepare_copy', side_effect=prepare), \
                 mock.patch.object(diagnostic, 'run', side_effect=fake_run), \
                 mock.patch('builtins.print'):
                with self.assertRaises(KeyboardInterrupt):
                    diagnostic.capture(['adb', '-s', 'emulator-test'], output, FakeDecoder)
            self.assertFalse(builds[0].exists())
            self.assertIn('uninstall', commands[-1])
            self.assertTrue(output.exists())

    def test_lockfile_enforcement_failure_does_not_install_or_uninstall(self):
        with tempfile.TemporaryDirectory() as temp:
            output = Path(temp) / 'out'
            output.mkdir()
            commands = []
            def prepare(_root, destination, _package):
                destination.mkdir()
            def fake_run(args, **_kwargs):
                commands.append(args)
                if args[-2:] == ['getprop', 'ro.kernel.qemu']:
                    return SimpleNamespace(stdout='1', stderr='')
                if args == ['flutter', '--version', '--machine']:
                    return SimpleNamespace(stdout='{}', stderr='')
                if args == ['flutter', 'pub', 'get', '--enforce-lockfile']:
                    raise subprocess.CalledProcessError(1, args)
                raise AssertionError(args)
            with mock.patch.object(diagnostic, 'package_installed', return_value=False), \
                 mock.patch.object(diagnostic, 'prepare_copy', side_effect=prepare), \
                 mock.patch.object(diagnostic, 'run', side_effect=fake_run), \
                 mock.patch('builtins.print'):
                with self.assertRaises(subprocess.CalledProcessError):
                    diagnostic.capture(['adb', '-s', 'emulator-test'], output, FakeDecoder,
                                       enforce_lockfile=True)
            self.assertTrue(output.exists())
            self.assertFalse(any('uninstall' in command for command in commands))
            self.assertFalse(any(command[:2] == ['flutter', 'drive'] for command in commands))

    def test_preexisting_package_is_not_uninstalled(self):
        with tempfile.TemporaryDirectory() as temp:
            output = Path(temp) / 'out'
            output.mkdir()
            with mock.patch.object(diagnostic, 'run', return_value=SimpleNamespace(stdout='1')), \
                 mock.patch.object(diagnostic, 'package_installed', return_value=True), \
                 mock.patch.object(diagnostic.secrets, 'token_hex', return_value='abcdef123456'):
                with self.assertRaisesRegex(RuntimeError, 'already installed'):
                    diagnostic.capture(['adb', '-s', 'emulator-test'], output, FakeDecoder)
                self.assertFalse((output / 'source').exists())


if __name__ == '__main__':
    unittest.main()
