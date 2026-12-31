"""Deterministic release checks. No live services, login or translation charges."""
import io
import socket
import tempfile
import threading
import time
from pathlib import Path
from unittest.mock import patch, Mock

from literature import discovery, providers, transport, validation, editions, acquisition, records
import worker
import translator
import zotero_local
from translation import progress, client


def fails(call, *errors):
    try:
        call()
    except errors:
        return
    raise AssertionError('operation unexpectedly succeeded')


def source_choices():
    title = 'A Reproducible Approach to Edition Selection'
    published = records.record(title, authors=['A First'], source='Crossref', doi='10.1000/one',
                               venue='CVPR', venue_source='Crossref', year='2025', url='https://doi.org/10.1000/one')
    preprint = records.record(title, authors=['A First'], source='arXiv', arxiv='1706.03762', year='2024',
                              url='https://arxiv.org/abs/1706.03762v7')
    repository = dict(published, source='OpenAlex', open_locations=[
        dict(is_oa=True, version='acceptedVersion', pdf_url='https://example.org/accepted.pdf'),
        dict(is_oa=True, version='submittedVersion', pdf_url='https://example.org/submitted.pdf')])
    ready = threading.Event()
    preview = []
    def slow(**kw):
        if not ready.wait(2):
            raise AssertionError('partial result was not delivered early')
        return [repository]
    def observe(rows, label, count, total):
        preview.append((label, count, total))
        ready.set()
    with (patch.object(providers, 'crossref', return_value=[published]),
          patch.object(providers, 'arxiv_search', return_value=[preprint]),
          patch.object(providers, 'openalex', side_effect=slow)):
        rows = discovery.lookup(title, '', '', 'auto', partial=observe)
    assert preview[0][0] != 'OpenAlex' and len(rows) == 1 and len(preview) == 2
    variants = rows[0]['versions']
    assert {p['edition'] for p in variants} == {'published', 'arxiv', 'submitted', 'accepted'}
    assert all(p['pinned'] and 'versions' not in p for p in variants)
    for p in variants:
        assert p['conference_tag'] == ('CVPR2025' if p['edition'] == 'published' else '')
    assert len(editions.groups([published, dict(published, doi='10.1000/another')])) == 2
    chosen = next(p for p in variants if p['edition'] == 'arxiv')
    unnumbered = dict(preprint, url='https://arxiv.org/abs/1706.03762')
    assert 'versions' not in editions.groups([preprint, unnumbered])[0]
    assert records.publication_tag(dict(published, year='2024',
        venue='2024 IEEE International Conference on Big Data (BigData)')) == 'BigData2024'
    assert chosen['year'] == '2024' and chosen['revision'] == '1706.03762v7'
    with (patch.object(transport, 'fetch', side_effect=OSError()) as fetch,
          patch.object(providers, 'openalex') as fallback):
        fails(lambda: acquisition.acquire_pdf(chosen), transport.PDFProblem)
        assert [args.args[0] for args in fetch.call_args_list] == ['https://arxiv.org/pdf/1706.03762v7']
        fallback.assert_not_called()
    print('PASS concurrent previews, version isolation, distinct DOI, pinned-only download and conference tags')


def withdrawals():
    xml = b"""<feed xmlns="http://www.w3.org/2005/Atom" xmlns:arxiv="http://arxiv.org/schemas/atom">
    <entry><id>https://arxiv.org/abs/2511.10254v2</id><title>Example</title>
    <author><name>A First</name></author><arxiv:comment>Withdrawn by the authors</arxiv:comment>
    </entry></feed>"""
    with patch.object(transport, 'fetch', return_value=(xml, '')):
        arxiv, = discovery.lookup('Example', '', '', 'arxiv')
        direct, = discovery.lookup('arXiv:2511.10254v2', '', '')
    assert direct['withdrawn'] and arxiv['withdrawn'] and not arxiv['pdfs']
    with patch.object(transport, 'fetch') as fetch, patch.object(worker, 'Zotero') as db:
        fails(lambda: acquisition.acquire_pdf(direct), ValueError)
        fails(lambda: worker.import_paper(dict(paper=direct)), ValueError)
        db.assert_not_called()
        fetch.assert_not_called()
    with (patch.object(transport, 'fetch', return_value=(
            b'<span class="error" style="color:red">This paper has been withdrawn by Author</span>',
            'https://arxiv.org/abs/2511.10254v2')) as check, patch.object(worker, 'Zotero') as db):
        fails(lambda: worker.import_paper(dict(paper=dict(direct, withdrawn=False))), ValueError)
        assert check.call_count == 1 and '/abs/' in check.call_args.args[0]
        db.assert_not_called()
    published = records.record('Example', authors=['A First'], source='Crossref',
                               doi='10.1000/example', venue='AAAI', year='2026', venue_source='Crossref')
    rows = editions.groups([published, arxiv])
    assert rows[0]['conference_tag'] == 'AAAI2026' and rows[0]['versions'][1]['withdrawn']
    print('PASS explicit withdrawal stays read-only and independent of publisher metadata')


def transport_limits():
    deadline = time.monotonic() + 10
    for ip in ['127.0.0.1', '10.0.0.1', '169.254.1.1', '192.168.0.1', '::1', 'fe80::1',
               '::ffff:127.0.0.1', 'fc00::1', '224.0.0.1', '100.64.0.1', '0.0.0.0']:
        assert not transport.routable(ip), ip
    def answer(ip):
        return (socket.AF_INET, socket.SOCK_STREAM, 6, '', (ip, 443))
    with (patch.object(socket, 'getaddrinfo', return_value=[answer('8.8.8.8'), answer('127.0.0.1')]),
          patch.object(socket, 'socket') as connect):
        for url in ('https://example.org/', 'https://user@example.org/', 'https://example.org:8000',
                    'http://localhost/', 'file:///not-allowed', 'https://openreview.net/pdf?id=1'):
            fails(lambda: transport.fetch(url), ValueError)
        connect.assert_not_called()
    with patch.object(transport, 'request_once', side_effect=[(None, 'https://example.org/next'),
                                                             (b'content', 'https://example.org/next')]) as hop:
        assert transport.fetch('https://api.openalex.org/works', token='test-only')[0] == b'content'
        assert 'Authorization' in hop.call_args_list[0].args[1] and 'Authorization' not in hop.call_args_list[1].args[1]
    for target in ('http://example.org/other', 'https://openreview.net/test', 'https://example.org/page'):
        with patch.object(transport, 'request_once', return_value=(None, target)) as hop:
            fails(lambda: transport.fetch('https://example.org/page'), ValueError)
            assert hop.call_count == 1
    with patch.object(transport, 'request_once', side_effect=[(None, f'https://example.org/{n}') for n in range(9)]) as hop:
        fails(lambda: transport.fetch('https://example.org/start'), ValueError)
        assert hop.call_count == 6
    for length, body in [('20', b''), (None, b'123456'), ('5', b'1234')]:
        response = Mock()
        response.getheader.return_value = length
        response.read1 = io.BytesIO(body).read1
        fails(lambda: transport.read_body(response, 5, deadline, None), ValueError)
    fails(lambda: transport.read_body(response, 5, 0, None), TimeoutError)
    fails(lambda: client.NoRedirect().redirect_request(None), RuntimeError)
    db = object.__new__(zotero_local.Zotero)
    db.request = Mock(return_value=([dict(key=str(i)) for i in range(100)], {}))
    fails(lambda: db.list_pages('/collections'), RuntimeError)
    assert db.request.call_count == 2
    print('PASS public DNS and redirect boundaries, token removal, body and timeout limits, repeated pagination')


def identities(f, directory):
    paper = records.record('Paper with a long unique title', authors=['Test One'], year='2024',
                           doi='10.1000/sample', arxiv='1706.03762')
    for text, result in [('Another paper Abstract mentions arXiv:1706.03762', 'unknown'),
                         ('10.1000/sample arXiv:1706.03761', 'conflict'),
                         ('10.1000/wrong', 'conflict'), ('10.1000/sample', 'match')]:
        assert validation.pdf_identity(f.sample_pdf(text), paper) == result
    v1 = dict(paper, revision='1706.03762v1', edition='arxiv', pinned=True)
    assert validation.pdf_identity(f.sample_pdf('arXiv:1706.03762v7'), v1) == 'conflict'
    assert validation.pdf_identity(f.sample_pdf(paper['title']), v1) == 'unknown'
    database = f.ZoteroDouble(directory)
    key = database.create(dict(title=paper['title'], itemType='journalArticle', DOI='10.1000/other',
                               creators=[dict(firstName='Different', lastName='Author')], date='2023'))
    before = dict(database.items[key]['data'])
    with patch.object(worker, 'emit'):
        fails(lambda: worker.import_paper(dict(paper=paper, mode='none', zoteroKey=key, collection='COLLECTION1'),
                                         database), ValueError)
    assert len(database.items) == 1 and database.items[key]['data'] == before and not database.upload_count
    assert database.find_paper(dict(paper, doi='', arxiv='')) is None
    data = f.sample_pdf('arXiv:1706.03762v1')
    for _ in range(2):
        database.attach(key, '原文PDF', '原文PDF.pdf', data, zotero_local.source_marker(v1))
    assert database.upload_count == 1
    assert database.original_pdf(key, v1) == data
    assert database.original_pdf(key, dict(v1, revision='1706.03762v7')) is None
    print('PASS conflicting identifiers, abstract citations, saved Zotero key, name collision and edition-specific reuse')


def recovery(f, directory):
    database = f.ZoteroDouble(directory)
    parent = database.create(dict(title='Fixture', itemType='journalArticle'))
    output = directory / 'translated'
    output.mkdir()
    history, submits, reads = [], [], []
    files = {'dual': f.sample_pdf('dual', 2), 'mono': f.sample_pdf('mono')}
    def submit(port, data, mode, detail, stem):
        submits.append(mode)
        return dict(status='accepted', taskId='t1')
    def finish(*args, **kwargs):
        return dict(status='success', fileList=[history[-1]['stem'] + '.' + kind + '.pdf' for kind in files])
    def request(port, endpoint, **kwargs):
        if endpoint == '/health':
            return dict(outputDir=str(output))
        if endpoint == '/api/tasks':
            return dict(tasks=[dict(taskId='t1', fileName=history[-1]['stem'] + '.pdf')])
        kind = endpoint.split('.')[-2]
        reads.append(kind)
        return files[kind]
    def write(path, data):
        if path.name.endswith('mono.pdf'):
            raise OSError('simulated disk full')
        path.parent.mkdir(exist_ok=True, parents=True)
        path.write_bytes(data)
    with (patch.object(worker, 'STATE', directory), patch.object(worker, 'emit'),
          patch.object(translator, 'submit_translation', side_effect=submit),
          patch.object(translator, 'request', side_effect=request),
          patch.object(translator, 'finish_job', side_effect=finish),
          translator.TranslationSession(directory) as session):
        def initial(data, mode, status):
            return translator.translate_on_server(8890, data, mode, status, {}, output_dir=output,
                                                  checkpoint=history.append)
        with patch.object(worker, 'private_write', side_effect=write):
            fails(lambda: worker.translate_and_attach(database, parent, f.ORIGINAL, 'both', initial), OSError)
        def resume(data, mode, status):
            assert mode == 'mono'
            return session.translate(data, mode, status, checkpoint=history.append, resume=history[-1])
        worker.translate_and_attach(database, parent, f.ORIGINAL, 'both', resume)
        worker.translate_and_attach(database, parent, f.ORIGINAL, 'both', resume)
        assert submits == ['both'] and reads == ['dual', 'mono', 'mono'] and database.upload_count == 2
        assert all(item['mode'] == 'both' for item in history)
        with patch.object(translator, 'find_previous_task', return_value=None):
            (output / (history[-1]['stem'] + '.mono.pdf')).write_bytes(files['mono'])
            assert resume(f.ORIGINAL, 'mono', lambda *a, **kw: None)['mono'] == files['mono']
            fails(lambda: resume(f.TRANSLATED, 'mono', lambda *a, **kw: None), translator.TranslationFailure)
            fails(lambda: session.translate(f.ORIGINAL, 'both', lambda *a, **kw: None,
                                           resume=dict(history[-1], state='failed')), translator.TranslationFailure)
        assert len(submits) == 1
    with (patch.object(progress, 'task_events', return_value=(x for x in [])),
          patch.object(progress, 'request', side_effect=[OSError()] * 3 + [dict(tasks=[dict(taskId='t1',status='success')])]),
          patch.object(progress.time, 'sleep') as sleep):
        assert progress.finish_job(8890, 't1', lambda *a, **kw: None)['status'] == 'success'
        assert [c.args[0] for c in sleep.call_args_list] == [0.75, 1.5, 3.0]
    print('PASS two-output disk interruption, subset recovery, offline output, three disconnects and one submission')


def run(fixtures):
    source_choices()
    withdrawals()
    transport_limits()
    with tempfile.TemporaryDirectory() as directory:
        identities(fixtures, Path(directory))
        recovery(fixtures, Path(directory))
