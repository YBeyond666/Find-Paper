"""v1.20 release gates using temporary files and simulated endpoints only."""
import tempfile
from contextlib import contextmanager
from pathlib import Path
from unittest.mock import Mock, patch
from uuid import uuid4

from literature import editions, providers, records, transport, validation
from regression import fails
from translation import client, progress
import translator
import worker


def publication(f, root):
    db = f.ZoteroDouble(root)
    doi = '10.65215/r5bs2d54'
    title = 'Attention Is All You Need'
    pre = providers.crossref_item(dict(title=[title], DOI=doi, type='posted-content', subtype='preprint',
                                      event=dict(name='CVPR'), published={'date-parts': [[2025]]}))
    index = providers.openalex_item(dict(title=title, doi=doi, type='article',
        primary_location=dict(source=dict(type='journal', display_name='Journal'))))
    for rows in ([pre, index], [index, pre]):
        group, = editions.groups(rows)
        assert all(x['edition'] == 'preprint' and not x['conference_tag'] for x in group['versions'])
    with patch.object(worker, 'acquire_pdf', return_value=f.sample_pdf(title)):
        worker.import_paper(dict(paper=group, collection='COLLECTION1', mode='none'), db)
    parent = db.items['ITEM0001']['data']
    assert parent['itemType'] == 'preprint' and not parent['tags']
    for raw, kind in [('proceedings-article', 'conferencePaper'), ('journal-article', 'journalArticle'),
                      ('dataset', 'dataset'), ('book-chapter', 'bookSection'), ('', 'document')]:
        item, = editions.groups([providers.crossref_item(dict(title=[title], type=raw, DOI='10.1000/abc'))])
        key = db.file_paper(item, None, 'COLLECTION1', '', '', '')
        assert db.items[key]['data']['itemType'] == kind and not item['conference_tag']
        assert (item['edition'] == 'record') == (kind == 'document')
    print('PASS Crossref preprint, mixed index order, untyped DOI, four publication types and no inferred tags')
    with patch.object(transport, 'fetch', return_value=(b'<title>Sign In</title>', 'https://arxiv.org/abs/1706.03762')):
        fails(lambda: providers.verify_arxiv_status(dict(edition='arxiv', arxiv='1706.03762')), ValueError)
    for kind in ['submitted', 'accepted', 'repository']:
        assert validation.pdf_identity(f.ORIGINAL, dict(doi='10.1000/sample', edition=kind)) == 'unknown'
    print('PASS repository evidence and arXiv sign-in page do not establish an edition')


def identity(f, root):
    db = f.ZoteroDouble(root)
    title = 'A Detailed Analysis of Emotion Recognition'
    tr = Mock(return_value={'dual': f.TRANSLATED})
    pdf = root / 'first.pdf'
    pdf.write_bytes(f.sample_pdf(title))
    job = dict(paper=records.record(title), localPDF=str(pdf), mode='dual', collection='COLLECTION1')
    worker.import_paper(job, db, tr)
    copy = root / 'copy.pdf'
    copy.write_bytes(pdf.read_bytes())
    worker.import_paper(dict(job, localPDF=str(copy), collection='COLLECTION2'), db, tr)
    assert len(db.items) == 3 and tr.call_count == 1 and db.upload_count == 2
    assert db.items['ITEM0001']['data']['collections'] == ['COLLECTION1', 'COLLECTION2']
    copy.write_bytes(f.sample_pdf(title, 2))
    worker.import_paper(dict(job, localPDF=str(copy), mode='none'), db, tr)
    assert len(db.items) == 5
    print('PASS same local bytes reuse original and translation across collections, distinct same-title files survive')
    key = db.create(dict(title=title, DOI='10.1000/different', itemType='journalArticle'))
    stale = dict(job, zoteroKey=key)
    with patch.object(worker, 'confirm_link', return_value='skip') as review:
        fails(lambda: worker.import_paper(stale, db, tr), ValueError)
        review.assert_called_once()
    assert not db.children(key) and not db.items[key]['data'].get('collections') and tr.call_count == 1
    with patch.object(worker, 'confirm_link', return_value='new'):
        worker.import_paper(dict(stale, mode='none'), db)
    assert not db.children(key) and len(db.items) == 8
    print('PASS stale weak key has zero side effects before confirmation and supports separate creation')


def monitoring():
    frames = ([dict(taskId='t', progress=p, message=f'translate {p}/100')] for p in [10, 25, 55, 82])
    seen = []
    with (patch.object(progress, 'task_events', return_value=frames),
          patch.object(progress, 'structured_engine_progress', side_effect=[(10, '')] + [(None, '')]*3),
          patch.object(progress, 'request', side_effect=lambda port, url, **kw:
                       {'lines': []} if url.endswith('/log') else {'tasks': [dict(taskId='t',status='success')]})):
        progress.finish_job(8890, 't', lambda msg, progress=None: seen.append(progress))
    assert seen == [10, 25, 55, 82]
    print('PASS engine loss falls back to service progress 10, 25, 55, 82')
    stream = Mock()
    stream.headers.get_content_type.return_value = 'text/event-stream'
    stream.read1.return_value = b': keep-alive\n\n'
    with (patch.object(client.LOCAL_OPENER, 'open') as connect,
          patch.object(progress.time, 'monotonic', side_effect=range(50)),
          patch.object(progress, 'request', return_value={'tasks':[dict(taskId='t',status='success')]}) as poll):
        connect.return_value.__enter__.return_value = stream
        progress.finish_job(8890, 't', Mock())
        assert stream.read1.call_count <= 5 and poll.call_count == 1 and poll.call_args.args[1] == '/api/tasks'
    print('PASS heartbeats trigger a read-only poll of the existing job')


def recovery(f, root):
    db = f.ZoteroDouble(root)
    service = root / 'service'
    job = dict(jobID=str(uuid4()), paper=records.record('Test Paper', doi='10.1000/sample'),
               collection='COLLECTION1', localPDF=str(root/'original.pdf'), mode='both')
    Path(job['localPDF']).write_bytes(f.ORIGINAL)
    events, submissions = [], []
    @contextmanager
    def running(*args):
        with tempfile.TemporaryDirectory(dir=root) as tmp:
            folder = Path(tmp)
            log = folder/'server.log'
            log.touch()
            (folder/'translated').mkdir()
            yield 8890, {}, 'test', log, None
    def submit(port, data, mode, detail, stem):
        submissions.append(mode)
        output = Path(events[-1][1]['checkpoint']['outputDir'])
        names = [stem + '.dual.pdf', stem + '.mono.pdf']
        for name in names:
            (output/name).write_bytes(f.TRANSLATED)
        return dict(status='success', fileList=names)
    with (patch.object(worker, 'Zotero', return_value=db),
          patch.object(worker, 'emit', side_effect=lambda name, **kw: events.append((name,kw))),
          patch.object(translator, 'open_translation_server', side_effect=running),
          patch.object(translator, 'submit_translation', side_effect=submit),
          patch.object(translator, 'request', side_effect=AssertionError('redundant HTTP read'))):
        attach = db.attach
        def interrupt_upload(key, title, *args):
            if title != '原文PDF':
                raise OSError('lost after generation')
            return attach(key, title, *args)
        with patch.object(db, 'attach', side_effect=interrupt_upload):
            worker.run_batch([job], translation_install=service)
        assert events[-2][0] == 'error' and submissions == ['both']
        saved = [payload['checkpoint'] for name,payload in events if name == 'translation_checkpoint'][-1]
        assert not Path(saved['outputDir']).exists() and len(list(worker.STATE.rglob('*.pdf'))) == 2
        another = dict(job, jobID=str(uuid4()), collection='COLLECTION2')
        worker.run_batch([another], translation_install=service)
        assert events[-2][0] == 'complete' and db.upload_count == 3, events[-2]
        worker.run_batch([dict(job, translation=saved, originalSaved=True, zoteroKey='ITEM0001')], translation_install=service)
        assert events[-2][0] == 'complete' and submissions == ['both'] and db.upload_count == 3
        assert not list(worker.STATE.rglob('*.pdf'))
        print('PASS two managed outputs survive service teardown, independent resubmission and original-job recovery')
        with patch('translation.batch.translation_config', return_value={'deepseek_model':'another-model'}):
            worker.run_batch([another], translation_install=service)
        assert submissions == ['both','both']
        print('PASS model change isolates translation reuse')


def uncertain(f, root):
    db = f.ZoteroDouble(root)
    job = dict(jobID=str(uuid4()), paper=records.record('Test Paper', doi='10.1000/sample'),
               collection='COLLECTION1', localPDF=str(root/'original.pdf'), mode='dual')
    Path(job['localPDF']).write_bytes(f.ORIGINAL)
    @contextmanager
    def running(*args):
        yield 8890, {}, 'test', None, None
    with (patch.object(worker, 'Zotero', return_value=db),
          patch.object(translator, 'open_translation_server', side_effect=running),
          patch.object(translator, 'find_previous_task', return_value=None),
          patch.object(translator, 'submit_translation', side_effect=OSError('unconfirmed POST')) as submit):
        for _ in range(2):
            worker.run_batch([dict(job, jobID=str(uuid4()))], translation_install=root)
        assert submit.call_count == 1
        worker.run_batch([dict(job, restartTranslation=True)], translation_install=root)
        assert submit.call_count == 2
    print('PASS unknown submission blocks a new job until explicit restart')


def run(f):
    monitoring()
    for check in (publication, identity, recovery, uncertain):
        with tempfile.TemporaryDirectory() as name, patch.object(worker, 'emit'), patch.object(worker, 'STATE', Path(name)/'state'):
            check(f, Path(name))
