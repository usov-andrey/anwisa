"""Run through scripts/tests/run-tests.ps1; only GitHub, download and provider I/O are fixtures."""
import base64
import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import zlib

ROOT = Path(sys.argv.pop(1)).resolve()
CONTRACT_OUTPUT = Path(sys.argv.pop(1)) if len(sys.argv) > 1 else None
spec = importlib.util.spec_from_file_location('blind_read', ROOT / 'scripts/lib/blind_read.py')
reader = importlib.util.module_from_spec(spec)
spec.loader.exec_module(reader)
SHA = 'a' * 40
# Old names from the transition reader itself, not from the collector's copy of its prefix.
LEGACY = dict(zip(('ANWISA_AGENT', 'ANWISA_AGENT_MODEL'), subprocess.run(
    ['pwsh', '-NoProfile', '-Command', f". '{ROOT / 'scripts/lib/legacy-env.ps1'}'; "
     "'ANWISA_AGENT', 'ANWISA_AGENT_MODEL' | ForEach-Object { Get-AnwisaLegacyEnvName -Name $_ }"],
    capture_output=True, text=True, check=True).stdout.split()))
URL = 'https://example.org/w864-a-crate.png'


def png_chunk(kind, data):
    return struct.pack('>I', len(data)) + kind + data + struct.pack('>I', zlib.crc32(kind + data))


# Generate fixture pixels instead of storing an opaque token in the public-export source.
PNG = (b'\x89PNG\r\n\x1a\n' + png_chunk(b'IHDR', struct.pack('>IIBBBBB', 1, 1, 8, 6, 0, 0, 0))
       + png_chunk(b'IDAT', zlib.compress(b'\0\xff\0\0\xff')) + png_chunk(b'IEND', b''))


class ReadTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        # Consumer frame labels may be Russian: \u0434\u043e = "before", \u043f\u043e\u0441\u043b\u0435 = "after".
        self.pr = {'head': {'sha': SHA}, 'body': 'Closes #864\nPR body secret\nrfg-implementer-session: author-run\n'
                   f'![\u0434\u043e: digit 21 at the crate]({URL})'}
        self.comments = [[], []]
        self.calls, self.posts, self.inputs, self.reader_envs = [], [], [], []
        self.asset_bytes = PNG
        self.assets = [{'id': 123, 'name': 'w864 before.jpg'}]
        self.addCleanup(patch.stopall)
        patch.object(reader.subprocess, 'run', side_effect=self.boundary).start()
        self.public_download = patch.object(reader.urllib.request, 'urlopen',
                                             side_effect=lambda *a, **k: io.BytesIO(PNG)).start()

    def boundary(self, args, **kwargs):
        self.calls.append(args)
        if args[0] == 'gh':
            if '/releases/assets/' in args[-1]:
                self.assertEqual(args, ['gh', 'api', '-H', 'Accept: application/octet-stream',
                                        'repos/owner/private-game/releases/assets/123'])
                self.assertNotIn('text', kwargs)
                return subprocess.CompletedProcess(args, 0, self.asset_bytes, b'')
            if 'POST' in args:
                self.posts.append(json.loads(kwargs['input'])['body'])
                value = {}
            elif '--paginate' in args:
                value = self.comments[0 if '/issues/' in args[-1] else 1]
                self.assertIn('--slurp', args)
            elif '/releases/tags/' in args[-1]:
                self.assertEqual(args[-1], 'repos/owner/private-game/releases/tags/frames%2Ftest')
                value = {'assets': self.assets}
            else:
                value = self.pr
            return subprocess.CompletedProcess(args, 0, json.dumps(value), '')
        if args[0] == 'sips':
            self.assertEqual(args[1:4], ['-s', 'format', 'png'])
            self.assertEqual(Path(args[4]).read_bytes(), self.asset_bytes)
            self.assertEqual(args[5], '--out')
            # The converter can preserve metadata; production must strip it after conversion.
            Path(args[6]).write_bytes(PNG[:33] + png_chunk(b'tEXt', b'Title\0w864 before.jpg') + PNG[33:])
            return subprocess.CompletedProcess(args, 0, b'', b'')
        self.assertEqual(args[0], 'claude')
        message = json.loads(kwargs['input'])
        self.inputs.append(message)
        self.reader_envs.append(kwargs['env'])
        cwd = Path(kwargs['cwd'])
        self.assertEqual(sorted(p.name for p in cwd.iterdir()),
                         [f'{i:02}.png' for i in range(1, len(message['message']['content']))])
        self.assertNotIn('864', str(cwd))
        for flag in ('--safe-mode', '--strict-mcp-config', '--no-session-persistence', '--disable-slash-commands'):
            self.assertIn(flag, args)
        for flag in ('--tools', '--setting-sources'):
            self.assertEqual(args[args.index(flag) + 1], '')
        self.assertNotIn('--resume', args)
        self.assertEqual(args[args.index('--output-format') + 1], 'stream-json')
        session = args[args.index('--session-id') + 1]
        value = {'type': 'result', 'session_id': session,
                 'structured_output': {'action': 'Open the box.', 'outcome': 'A coin appeared.'}}
        output = json.dumps({'type': 'system', 'session_id': session}) + '\n' + json.dumps(value) + '\n'
        return subprocess.CompletedProcess(args, 0, output, '')

    def invoke(self, brief=None):
        args = ['--pr', '40', '--repo', 'owner/game', '--repo-root', str(self.root)]
        if brief is not None:
            path = self.root / 'brief.txt'
            path.write_text(brief, encoding='utf-8')
            args += ['--brief', str(path)]
        with contextlib.redirect_stdout(io.StringIO()) as output:
            reader.main(args)
        return output.getvalue()

    def test_pr_to_fresh_reader_to_comment(self):
        self.invoke()
        marker = json.loads(self.posts[0].splitlines()[0].removeprefix('Blind-Read: '))
        self.assertEqual(marker['head'], SHA)
        self.assertEqual(marker['frames'], [URL])
        self.assertEqual(marker['role'], 'reader')
        self.assertNotEqual(marker['reader_session'], 'author-run')
        self.assertEqual(len(self.posts[0].split('\n- ')), 3)
        # The human repeat of the answers is English tracker text.
        self.assertIn('\n- What to do here: ', self.posts[0])
        self.assertIn('\n- What happened: ', self.posts[0])
        payload = json.dumps(self.inputs, ensure_ascii=False)
        for secret in ('PR body secret', '#864', 'digit 21', URL, 'w864-a-crate.png', 'author-run'):
            self.assertNotIn(secret, payload)
        self.assertIn('01.png before', payload)
        record = json.loads(next((self.root / '.state/blind-reads').glob('*.json')).read_text())
        self.assertEqual(record['run_id'], marker['reader_session'])
        self.assertEqual(record['frames'], [{'url': URL, 'phase': 'before'}])
        self.assertEqual(marker['action'], record['answer']['action'])
        self.assertEqual(marker['observed'], record['answer']['outcome'])
        requested = next(c[c.index('--session-id') + 1] for c in self.calls if c[0] == 'claude')
        self.assertEqual(marker['reader_session'], requested)

    def test_reader_child_gets_session_variables_under_neither_name(self):
        self.assertEqual(len(LEGACY), 2)
        session = {'ANWISA_AGENT': 'new-session', 'ANWISA_AGENT_MODEL': 'new-model',
                   LEGACY['ANWISA_AGENT']: 'old-session', LEGACY['ANWISA_AGENT_MODEL']: 'old-model',
                   'SORTIE_SESSION_ID': 'sortie-session', 'BLIND_READ_KEPT': 'kept'}
        with patch.dict(os.environ, session):
            self.invoke()
        # Compare names only: a failure must not print the rest of the child environment.
        self.assertEqual(sorted(name for name in session if name in self.reader_envs[0]), ['BLIND_READ_KEPT'])

    def test_multiple_ordered_frames_reach_reader(self):
        # Emit the POST body from main(), never reconstruct a positive receipt in PowerShell.
        # The production reader receives multiple ordered frames.
        self.pr['body'] += (f'\n<img alt="after" src="{URL}?2">'
                            f'\n![\u043f\u043e\u0441\u043b\u0435]({URL}?3)'
                            # Exercise a legacy heading alongside image input.
                            '\n\u041f\u043e\u043d\u044f\u0442\u043d\u043e-\u0440\u0435\u0431\u0451\u043d\u043a\u0443: Open the box.')
        self.invoke()
        if CONTRACT_OUTPUT:
            CONTRACT_OUTPUT.write_text(json.dumps({
                'pr': {'body': self.pr['body'], 'headRefOid': SHA},
                'comments': [{'body': self.posts[0]}],
            }, ensure_ascii=False), encoding='utf-8')
        self.assertEqual(len(self.inputs[0]['message']['content']), 4)

    def test_contamination_refused_before_reader_or_post(self):
        good = reader.canonical_brief(reader.frames_from_documents([self.pr]))
        for leak in ('PR body secret', 'Task text: bring the crate', 'what the player should understand',
                     'w864-a-crate.png', 'digit 21 at the crate'):
            with self.subTest(leak=leak):
                with self.assertRaisesRegex(ValueError, 'Contaminated brief'):
                    self.invoke(good + '\n' + leak)
        self.assertEqual(self.inputs, [])
        self.assertEqual(self.posts, [])

    def test_private_release_jpeg_without_pillow_reaches_reader_and_comment(self):
        url = 'https://github.com/owner/private-game/releases/download/frames%2Ftest/w864%20before.jpg'
        self.pr['body'] = self.pr['body'].replace(URL, url)
        self.asset_bytes = b'JPEG bytes from the private release'
        with patch.dict(sys.modules, {'PIL': None}), patch.object(reader.shutil, 'which', return_value='/usr/bin/sips'):
            self.invoke()
        self.public_download.assert_not_called()
        self.assertTrue(any(c[0] == 'sips' for c in self.calls))
        pixels = self.inputs[0]['message']['content'][1]['source']['data']
        self.assertEqual(base64.b64decode(pixels), PNG)
        self.assertNotIn('private-game', json.dumps(self.inputs))
        self.assertNotIn('w864', json.dumps(self.inputs))
        marker = json.loads(self.posts[0].splitlines()[0][12:])
        self.assertEqual(marker['frames'], [url])

    def test_failed_private_download_has_no_public_fallback_or_reader(self):
        self.pr['body'] = self.pr['body'].replace(
            URL, 'https://github.com/owner/private-game/releases/download/frames%2Ftest/w864%20before.jpg')
        original = self.boundary

        def denied(args, **kwargs):
            if '/releases/assets/' in args[-1]:
                return subprocess.CompletedProcess(args, 1, b'', b'private authentication details')
            return original(args, **kwargs)

        reader.subprocess.run.side_effect = denied
        with self.assertRaisesRegex(ValueError, '^gh failed \\(exit 1\\)$'):
            self.invoke()
        self.public_download.assert_not_called()
        self.assertEqual(self.inputs, [])
        self.assertEqual(self.posts, [])

    def test_public_jpeg_without_pillow_is_converted_and_metadata_is_stripped(self):
        self.asset_bytes = b'JPEG bytes from a public host'
        self.public_download.side_effect = lambda *a, **k: io.BytesIO(self.asset_bytes)
        with patch.dict(sys.modules, {'PIL': None}), patch.object(reader.shutil, 'which', return_value='/usr/bin/sips'):
            self.invoke()
        self.assertTrue(any(c[0] == 'sips' for c in self.calls))
        self.assertEqual(base64.b64decode(self.inputs[0]['message']['content'][1]['source']['data']), PNG)
        self.assertEqual(len(self.posts), 1)

    def test_unsupported_github_attachment_is_explicit_and_lookalike_uses_no_auth(self):
        self.pr['body'] = self.pr['body'].replace(URL, 'https://github.com/user-attachments/assets/abc')
        with self.assertRaisesRegex(ValueError, 'user-attachments are not supported'):
            self.invoke()
        self.public_download.assert_not_called()
        self.assertFalse(any('/releases/' in c[-1] for c in self.calls))
        self.assertEqual(self.inputs, [])
        self.assertEqual(self.posts, [])
        self.pr['body'] = self.pr['body'].replace('github.com/user-attachments/assets/abc',
                                                 'github.com.example.org/frame.png')
        self.invoke()
        self.public_download.assert_called_once_with('https://github.com.example.org/frame.png', timeout=60)
        self.assertFalse(any('/releases/' in c[-1] for c in self.calls))

    def test_comment_frames_on_both_comment_kinds_and_pages_refuse_before_reader_or_post(self):
        self.pr['body'] = 'rfg-implementer-session: loop-w864'
        self.comments = [[
            [{'id': 3, 'created_at': '2026-10-22T13:00:00Z', 'body': f'## \u041f\u043e\u0441\u043b\u0435\n![21 appeared]({URL}?3)'}],
            [{'id': 1, 'created_at': '2026-10-22T11:00:00Z', 'body': f'![\u0434\u043e]({URL}?1)'}]],
            [[{'id': 2, 'created_at': '2026-10-22T12:00:00Z',
               'body': f'<img alt="after" src="{URL}?2">'}]]]
        with self.assertRaisesRegex(ValueError, 'move comment frames into the PR body'):
            self.invoke()
        self.public_download.assert_not_called()
        self.assertEqual(self.inputs, [])
        self.assertEqual(self.posts, [])

    def test_kit_frame_list_mismatch_refuses_before_download_reader_or_post(self):
        original_body = self.pr['body']
        for case in ('comment frame', 'bare attachment', 'duplicate frame', 'bare image'):
            with self.subTest(case=case):
                self.pr['body'] = original_body + f'\n![after]({URL}?2)'
                self.comments = [[], []]
                if case == 'comment frame':
                    self.comments = [[[{'id': 1, 'created_at': '2026-10-27T10:00:00Z',
                                       'body': f'![after]({URL}?3)'}]], []]
                elif case == 'bare attachment':
                    self.pr['body'] = original_body + ('\nhttps://github.com/user-attachments/assets/video\n'
                                                       f'![after]({URL}?2)')
                elif case == 'duplicate frame':
                    self.pr['body'] += f'\n![after]({URL}?2)'
                else:
                    self.pr['body'] += '\nhttps://example.org/extra.webp?download=1'
                with self.assertRaisesRegex(ValueError, 'Frame list differs from kit body evidence'):
                    self.invoke()
                self.public_download.assert_not_called()
                self.assertEqual(self.inputs, [])
                self.assertEqual(self.posts, [])
                self.assertFalse((self.root / '.state/blind-reads').exists())

    def test_no_frames_does_not_start_reader_or_post(self):
        self.pr['body'] = 'No frames and no provenance'
        self.assertIn('nothing to read', self.invoke())
        self.assertEqual(self.inputs, [])
        self.assertEqual(self.posts, [])

    def test_push_during_read_refuses_stale_comment(self):
        original = self.boundary

        def pushed(args, **kwargs):
            result = original(args, **kwargs)
            if args[0] == 'claude':
                self.pr['head']['sha'] = 'b' * 40
            return result

        reader.subprocess.run.side_effect = pushed
        with self.assertRaisesRegex(ValueError, 'head changed'):
            self.invoke()
        self.assertEqual(self.posts, [])
        record = json.loads(next((self.root / '.state/blind-reads').glob('*.json')).read_text())
        self.assertEqual(record['head'], SHA)

    def test_provenance_and_phase_fail_closed(self):
        self.pr['body'] = self.pr['body'].replace('rfg-implementer-session:', 'missing:')
        with self.assertRaisesRegex(ValueError, 'provenance'):
            self.invoke()
        self.pr['body'] += '\nrfg-implementer-session: author-run'
        self.pr['body'] = self.pr['body'].replace('\u0434\u043e:', 'before and after:')
        with self.assertRaisesRegex(ValueError, 'unambiguous'):
            self.invoke()
        self.assertEqual(self.inputs, [])

    def test_blank_provenance_cannot_capture_the_next_line(self):
        self.pr['body'] = self.pr['body'].replace('session: author-run', 'session: \nNext section')
        with self.assertRaisesRegex(ValueError, 'provenance'):
            self.invoke()

    def test_reader_cannot_reuse_author_identity(self):
        with patch.object(reader.uuid, 'uuid4', return_value='author-run'):
            with self.assertRaisesRegex(ValueError, 'differ from the implementer'):
                self.invoke()
        self.assertEqual(self.inputs, [])

    def test_wrong_provider_session_refuses_publication(self):
        original = self.boundary

        def wrong_session(args, **kwargs):
            result = original(args, **kwargs)
            if args[0] == 'claude':
                data = json.loads(result.stdout.splitlines()[-1])
                data['session_id'] = 'author-run'
                result.stdout = json.dumps(data)
            return result

        reader.subprocess.run.side_effect = wrong_session
        with self.assertRaisesRegex(ValueError, 'fresh requested session'):
            self.invoke()
        self.assertEqual(self.posts, [])

    def test_strips_filename_metadata_and_rejects_bad_png(self):
        text = b'tEXt' + b'Title\0w864-a-crate.png'
        chunk = struct.pack('>I', len(text) - 4) + text + struct.pack('>I', zlib.crc32(text))
        with_metadata = PNG[:33] + chunk + PNG[33:]
        self.assertEqual(reader.clean_png(with_metadata), PNG)
        with self.assertRaisesRegex(ValueError, 'Incomplete|Invalid'):
            reader.clean_png(PNG[:-10])


if __name__ == '__main__':
    unittest.main()
