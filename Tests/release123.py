"""v1.23 regression cases. No sockets, account credentials or real libraries."""
import base64
from io import BytesIO
import json
from pathlib import Path
import socket
import tempfile
import tracemalloc
from unittest.mock import Mock, patch
from uuid import uuid4

from literature.records import record
from regression import fails
from translation import client, service, preflight
from translation.batch import BatchTranslation
from translation.diagnostics import TranslationFailure
import translator
import worker


class Sink:
    def __init__(self, capture=False):
        self.head = b''
        self.count = 0
        self.body = bytearray() if capture else None

    def sendall(self, data):
        if not self.head:
            assert data.startswith(b'POST /translate HTTP/') and data.endswith(b'\r\n\r\n')
            self.head = data.lower()
            return
        self.count += len(data)
        assert len(data) <= 262144
        if self.body is not None:
            self.body.extend(data)

    def makefile(self, *args, **kwargs):
        assert b'transfer-encoding:' not in self.head
        assert f'content-length: {self.count}\r\n'.encode() in self.head
        assert b'content-type: application/json' in self.head
        return BytesIO(b'HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{}')

    def setsockopt(self, *args):
        pass

    def close(self):
        pass


def transport():
    for n in (0, 1, 2, client.PDFBody.chunk - 1, client.PDFBody.chunk, client.PDFBody.chunk + 1):
        pdf = (bytes(range(256)) * (n // 256 + 1))[:n]
        sink = Sink(True)
        with patch.object(socket, 'create_connection', return_value=sink):
            translator.submit_translation(8888, pdf, 'both', {'deepseek_api_key': 'not-for-transport'}, '论文')
        payload = json.loads(sink.body)
        assert payload['fileName'] == '论文.pdf' and payload['dual'] and payload['mono']
        assert base64.b64decode(payload['fileContent'], validate=True) == pdf
        assert b'not-for-transport' not in sink.body
    print('PASS fixed-length JSON through urllib/http.client, base64 tails, unicode and model key isolation')


def peak_memory():
    for size in (5, 20, 50):
        pdf = b'x' * (size * 1024 * 1024)
        sink = Sink()
        with patch.object(socket, 'create_connection', return_value=sink):
            tracemalloc.start()
            try:
                translator.submit_translation(8888, pdf, 'dual', {}, 'paper-inbox-sample')
                peak = tracemalloc.get_traced_memory()[1]
            finally:
                tracemalloc.stop()
        assert peak < 2 * 1024 * 1024
        print(f'PASS {size} MiB before socket, extra Worker allocations {peak / 1048576:.3f} MiB, {sink.count} wire bytes')


def environment(root):
    output = root / 'translated'
    health = dict(status='ok', version='4.3.6', engines=['pdf2zh_next'], outputDir=str(output))
    running = dict(health, nextRuntime={'state': 'ready'})
    warming = dict(health, nextRuntime={'state': 'checking'})
    broken = dict(health, nextRuntime={'state': 'warmup-error'})
    with (patch.object(service, 'request', side_effect=[warming, running]),
          patch.object(service.time, 'sleep')):
        service.ensure_engine(8888, output)
    for state in (broken, dict(health, nextRuntime={'state': 'environment-error'}), dict(health, engines=[]),
                  dict(health, outputDir='/elsewhere'), warming):
        with patch.object(service, 'request', return_value=state):
            fails(lambda: service.ensure_engine(8888, output, timeout=0), RuntimeError)
    print('PASS active engine readiness, warmup, terminal failure, timeout and wrong output path')
    (root / 'server.py').write_text('__version__ = "4.3.6"')
    (root / 'utils').mkdir()
    (root / 'utils/execute.py').touch()
    (root / 'requirements.txt').write_text('pypdf>=7.1\n')
    with (patch.object(service, 'translation_config', return_value={}),
          patch.object(service, 'existing_service', return_value=None),
          patch.object(preflight, 'probe', return_value=([], ['pypdf 版本', 'psutil 无法导入'], [])) as probe):
        ok, message = service.check_environment(root)
        assert ok and '警告' in message and '4.3.6' in message and 'psutil' in message
        probe.return_value = (['BabelDOC 无法导入'], [], [])
        ready, message = service.check_environment(root)
        assert not ready and '阻断' in message and 'BabelDOC' in message
    with (patch.object(service, 'translation_config', return_value={}),
          patch.object(service, 'request', return_value=broken),
          patch.object(service, 'existing_service', return_value=8888)):
        fails(lambda: service.open_translation_server(root, lambda _: None, None).__enter__(), RuntimeError)
    print('PASS nonblocking dependency drift vs missing engine, no submission on unhealthy reused service')


def recovery(f, root):
    db = f.ZoteroDouble(root)
    job = dict(jobID=str(uuid4()), collection='COLLECTION1', mode='dual', paper=record('Example'),
               needsTranslationReview=True, requireExistingItem=True)
    with patch.object(worker, 'acquire_pdf') as acquire, patch.object(worker, 'emit'):
        fails(lambda: worker.import_paper(job, db), ValueError)
        assert not db.items
        acquire.assert_not_called()
    session = Mock(install=None)
    batch = BatchTranslation(session, job, None, root, Mock())
    with batch.prepare(db, 'ITEM0001', f.ORIGINAL):
        fails(lambda: batch(f.ORIGINAL, 'dual', Mock()), TranslationFailure)
        session.translate.assert_not_called()
        batch.restart = True
        batch(f.ORIGINAL, 'dual', Mock())
        session.translate.assert_called_once()
    print('PASS uncertain restoration cannot recreate absent item or submit without explicit consent')

    job = dict(jobID=str(uuid4()), collection='COLLECTION1', mode='none', paper=record('Example', doi='10.1000/sample'))
    with (patch.object(worker, 'Zotero', return_value=db), patch.object(worker, 'emit') as events,
          patch.object(worker, 'acquire_pdf', return_value=f.ORIGINAL),
          patch.object(db, 'file_paper', side_effect=OSError('lost acknowledgement'))):
        worker.run_batch([job])
        assert any(call.args == ('error',) and call.kwargs.get('requireExistingItem') for call in events.call_args_list)
    print('PASS lost creation response requires an existing Zotero target on recovery')

    with (patch.object(worker, 'Zotero', return_value=db), patch.object(worker, 'emit') as events,
          patch.object(db, 'has_collection', side_effect=worker.LibraryChanged('changed'))):
        worker.run_batch([job, dict(job, jobID=str(uuid4()))])
        assert [call.args[0] for call in events.call_args_list].count('started') == 1
        assert events.call_args.args == ('batch_paused',) and events.call_args.kwargs['access'] == 'changed'
        assert worker.current_job.get() is None
    print('PASS identity change pauses batch before next job')


def run(f):
    transport()
    peak_memory()
    with tempfile.TemporaryDirectory() as name:
        environment(Path(name))
        recovery(f, Path(name))
