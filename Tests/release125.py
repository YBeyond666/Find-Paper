"""Recovery checks with simulated Zotero storage. No live services."""
import tempfile
from pathlib import Path
from unittest.mock import patch
from uuid import uuid4

import worker
from literature.records import record


def run(f):
    with tempfile.TemporaryDirectory() as name:
        root = Path(name)
        pdf = root / 'sample.pdf'
        pdf.write_bytes(f.ORIGINAL)
        db = f.ZoteroDouble(root)
        job = dict(jobID=str(uuid4()), paper=record('Test Paper', doi='10.1000/sample', authors=['Sample Author']),
                   collection='COLLECTION1', localPDF=str(pdf), mode='none')
        with (patch.object(worker, 'Zotero', return_value=db), patch.object(worker, 'STATE', root/'state'),
              patch.object(worker, 'emit') as events,
              patch.object(worker.TranslationSession, 'translate', side_effect=AssertionError('unexpected charge'))):
            worker.run_batch([dict(job, requireExistingItem=True)], translation_install=root)
            assert not db.items
            assert any(args[0] == 'error' and '停止自动新建' in kw['message'] for args, kw in events.call_args_list)
            print('PASS unconfirmed creation cannot create a second Zotero parent')
            events.reset_mock()
            worker.run_batch([job], translation_install=root)
            assert len(db.items) == 2 and db.upload_count == 1
            key = next(iter(db.items))
            retry = dict(job, mode='dual', localPDF='', originalSaved=True, zoteroKey=key,
                         requireExistingItem=True, needsTranslationReview=True)
            for _ in range(2):
                events.reset_mock()
                worker.run_batch([retry], translation_install=root)
                assert any(args[0] == 'error' and '未再次提交' in kw['message'] for args, kw in events.call_args_list)
                assert len(db.items) == 2 and db.upload_count == 1
            print('PASS missing translation receipt checks saved original twice without new uploads or submissions')


def recovery_boundaries(f):
    import json
    import urllib.error
    from contextlib import nullcontext
    import translator

    with tempfile.TemporaryDirectory() as name:
        root = Path(name)
        pdf = root / 'sample.pdf'
        pdf.write_bytes(f.ORIGINAL)
        db = f.ZoteroDouble(root)
        job = dict(jobID=str(uuid4()), paper=record('Test Paper', doi='10.1000/sample', authors=['Sample Author']),
                   collection='COLLECTION1', localPDF=str(pdf), mode='dual')
        events = []

        def execute(request):
            events.clear()
            worker.run_batch([request], translation_install=root)
            return [e for e in events if e['event'] == 'error']

        with (patch.object(worker, 'Zotero', return_value=db), patch.object(worker, 'STATE', root/'state'),
              patch('builtins.print', side_effect=lambda line, **kw: events.append(json.loads(line))),
              patch.object(translator, 'submit_translation') as send):
            real_request = db.request

            def deleted(path, **options):
                if path.endswith('/collections/COLLECTION1'):
                    raise urllib.error.HTTPError(path, 404, 'removed', {}, None)
                return real_request(path, **options)

            assert db.has_collection('COLLECTION1')
            with (patch.object(db, 'request', side_effect=deleted),
                  patch.object(db, 'collections', return_value=[])):
                error, = execute(job)
                assert error['phase'] == 'validate_collection' and not error.get('requireExistingItem')
                assert not db.items and all(e.get('phase') != 'file' for e in events)

            with patch.object(db, 'request', side_effect=deleted):
                assert db.confirm_collection('COLLECTION1')

            def unavailable(install, status, diagnostic, update):
                status('Checking dependencies')
                raise RuntimeError('Environment unavailable')

            with patch.object(translator, 'open_translation_server', side_effect=unavailable):
                error, = execute(job)
                assert error['phase'] == 'prepare_translation' and not send.called
                assert len(db.items) == 2 and db.upload_count == 1
                assert not any(e['event'] == 'translation_checkpoint' for e in events)
                key = next(e['key'] for e in events if e['event'] == 'filed')
            retry = dict(job, originalSaved=True, zoteroKey=key, localPDF='', requireExistingItem=True)

            def lost(*args):
                assert events[-1]['checkpoint']['state'] == 'submitting'
                assert events[-1]['phase'] == 'translate'
                raise TimeoutError('lost reply')

            with (patch.object(translator, 'open_translation_server',
                               return_value=nullcontext((8890, {}, 'fixture', None, None))),
                  patch.object(translator, 'find_previous_task', return_value=None)):
                send.side_effect = lost
                error, = execute(retry)
                assert error['phase'] == 'translate'
                saved = next(e['checkpoint'] for e in events if e['event'] == 'translation_checkpoint')
                error, = execute(dict(retry, translation=saved, needsTranslationReview=True))
                assert error['phase'] == 'translate' and send.call_count == 1
                assert db.upload_count == 1 and len(db.items) == 2
        print('PASS removed destination bypasses cached list, then retries without a prior item')
        print('PASS engine setup can retry once, lost submission response restores without resending')
