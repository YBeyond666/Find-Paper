"""Read-only local fixtures. No credentials, network, installed services or real library."""
from pathlib import Path
from types import SimpleNamespace
import tempfile
import tracemalloc
from unittest.mock import patch

import library_status
from regression import fails
from translation import preflight, service
from translation.diagnostics import TranslationFailure
from translation.staged import StagedOutput, checksum
import translator
import worker
from zotero_local import LibraryChanged, Zotero, source_marker


def hints():
    paper = dict(title='Example', doi='10.1234/Article', edition='published')
    item = dict(itemType='journalArticle', title='Example', DOI=paper['doi'])
    rows = [dict(key='ABCD2345', data=item)]
    children = []
    calls = []

    def request(path, *, timeout):
        calls.append(path)
        assert path.startswith('/api/users/0/items/') and 0 < timeout <= 2
        if '/top?' in path:
            return rows, {}
        assert '/ABCD2345/children?' in path
        return children, {}

    db = SimpleNamespace(server_id='test', path=Zotero.path, request=request)

    def hint():
        return library_status.probe(db, 'test', [paper])[0]

    assert hint() == dict(state='metadata', key='ABCD2345')
    original = dict(itemType='attachment', title='原文PDF', parentItem='ABCD2345',
                    contentType='application/pdf', mtime=1234)
    children.append(dict(data=original))
    assert hint()['state'] == 'original'
    children.append(dict(data=dict(original, title='中文译文（单语）')))
    assert hint()['state'] == 'mono'
    children.append(dict(data=dict(original, title='中英对照PDF')))
    assert hint()['state'] == 'dual'
    children[-1]['data']['deleted'] = True
    assert hint()['state'] == 'mono'
    with (patch.object(worker.json, 'load', return_value=dict(action='library_status', zoteroURL='test',
                                                             papers=[paper], serverID='test')),
          patch.object(worker, 'Zotero', return_value=db), patch.object(worker, 'emit') as emit):
        worker.main()
        emit.assert_called_once_with('library_status', serverID='test', rows=[hint()])
    rows.append(dict(key='ABCDEFGH', data=item))
    assert hint() == dict(state='review')
    rows.pop()
    item['DOI'] = '10.1234/Other'
    assert hint() == dict(state='unmatched')
    item['DOI'] = ''
    assert hint() == dict(state='review')
    paper.update(doi='', arxiv='2302.12345', revision='2302.12345v3', edition='arxiv')
    item.update(itemType='preprint', archiveID='arXiv:2302.12345v2')
    assert hint() == dict(state='review')
    item['archiveID'] = 'arXiv:2302.12345v3'
    assert hint()['state'] == 'mono'
    paper['pinned'] = True
    assert hint() == dict(state='review')
    original['note'] = source_marker(paper)
    assert hint()['state'] == 'mono'
    print('PASS read-only candidate protocol, attachment hints, ambiguous DOI, title and pinned arXiv revision')
    calls.clear()
    fails(lambda: library_status.probe(db, 'other', [paper]), LibraryChanged)
    fails(lambda: library_status.probe(db, 'test', [paper] * 21), ValueError)
    assert library_status.probe(db, 'test', [paper] * 20, 0) == [dict(state='unknown')] * 20
    assert not calls
    db.request = lambda *a, **kw: (rows, {'Total-Results': '101'})
    assert hint() == dict(state='unknown')
    def switched(*args, **kwargs):
        raise LibraryChanged('changed')
    db.request = switched
    fails(hint, LibraryChanged)
    print('PASS switched library invalidation, 20-item limit, timeout and truncated results')


def runtime(root):
    assert preflight.engine_state({}) is None
    assert preflight.engine_state(dict(nextRuntime=dict(state='external'))) == 'external'
    for bad in [None, {}, dict(state='disabled'), dict(state=['ready']), dict(state='unknown')]:
        fails(lambda: preflight.engine_state(dict(nextRuntime=bad)), RuntimeError)
    fails(lambda: preflight.engine_state(dict(engines='pdf2zh_next')), RuntimeError)
    states = [dict(status='ok', outputDir=str(root), nextRuntime=dict(state=state))
              for state in ['starting', 'loading', 'warming', 'ready']]
    with patch.object(service, 'request', side_effect=states) as request, patch.object(service.time, 'sleep'):
        service.ensure_engine(8888, root)
        assert request.call_count == 4
    print('PASS extended engine startup states, malformed health, external and legacy services')


def outputs(root):
    size = 20 * 1024 * 1024
    stem = 'paper-inbox-' + '1' * 32
    names = [stem + '.' + kind + '.pdf' for kind in ('dual', 'mono')]
    for name in names:
        (root / name).write_bytes(b'x' * size)
    def record(value):
        pass
    record.capture = lambda kind, data, source: StagedOutput(source, checksum(source, data))
    def translate():
        return translator.translate_on_server(8888, b'paper', 'both', lambda *a, **kw: None, {},
                                               output_dir=root, engine_directory=root, checkpoint=record)
    with (patch.object(translator, 'submit_translation', return_value=dict(status='success', fileList=names)),
          patch.object(translator, 'request', side_effect=AssertionError('unexpected transfer')),
          patch.object(translator.uuid, 'uuid4', return_value=SimpleNamespace(hex='1' * 32))):
        tracemalloc.start()
        try:
            staged = translate()
            for value in staged.values():
                assert len(value.read()) == size
            peak = tracemalloc.get_traced_memory()[1]
        finally:
            tracemalloc.stop()
        assert peak < size + 1024 * 1024
        print(f'PASS two 20 MiB synthetic outputs, staged I/O peak {peak / 1048576:.3f} MiB, zero HTTP downloads')
        (root / names[0]).write_bytes(b'changed')
        fails(staged['dual'].read, TranslationFailure)
        names.append(stem + '.extra.dual.pdf')
        fails(translate, TranslationFailure)
        names.pop()
        (root / names[0]).unlink()
        (root / names[0]).symlink_to(root / names[1])
        fails(translate, TranslationFailure)
        fails(staged['dual'].read, OSError)
    print('PASS swapped file, duplicate output and symlink fail closed')


def run():
    hints()
    with tempfile.TemporaryDirectory() as tmp:
        runtime(Path(tmp))
        outputs(Path(tmp))
