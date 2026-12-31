import hashlib
import io
import json
import sys
import tempfile
import urllib.error
import urllib.parse
from pathlib import Path
from contextlib import contextmanager
from unittest.mock import patch

import paper_sources
from literature import providers, transport, validation
import pdf2zh_update
import translator
from translation import progress as monitor
import worker
import zotero_local


def sample_pdf(text='', count=1):
    from pypdf import PdfWriter
    from pypdf.generic import DictionaryObject, NameObject, DecodedStreamObject
    writer = PdfWriter()
    for _ in range(count):
        page = writer.add_blank_page(612, 792)
        if text:
            font = DictionaryObject({NameObject('/Type'): NameObject('/Font'),
                                     NameObject('/Subtype'): NameObject('/Type1'),
                                     NameObject('/BaseFont'): NameObject('/Helvetica')})
            page[NameObject('/Resources')] = DictionaryObject({
                NameObject('/Font'): DictionaryObject({NameObject('/F1'): font})})
            content = DecodedStreamObject()
            content.set_data(f'BT /F1 12 Tf 60 700 Td ({text}) Tj ET'.encode())
            page[NameObject('/Contents')] = content
    output = io.BytesIO()
    writer.write(output)
    return output.getvalue()


ORIGINAL = sample_pdf('DOI: 10.1000/sample')
TRANSLATED = sample_pdf('Translation')


class ZoteroDouble(zotero_local.Zotero):
    def __init__(self, directory):
        self.root = 'http://127.0.0.1:23119'
        self.server_id = 'test-server'
        self.key = 'fixture-key'
        self.directory = directory
        self.items = {}
        self.uploads = {}
        self.upload_count = 0

    def request(self, path, **request):
        route = urllib.parse.urlsplit(path).path
        if route.startswith('/api/local/uploads/'):
            key = route.split('/')[-1]
            self.uploads[key] = request['raw']
            return b'', {}
        assert route.startswith('/api/users/0/')
        route = route.removeprefix('/api/users/0/')
        if route == 'collections':
            return [{'key': 'COLLECTION1', 'data': {'name': '情感计算', 'parentCollection': False}},
                    {'key': 'COLLECTION2', 'data': {'name': '其他', 'parentCollection': False}}], {}
        if route.startswith('collections/'):
            key = route.split('/')[1]
            if key not in ('COLLECTION1', 'COLLECTION2'):
                raise urllib.error.HTTPError(path, 404, 'Not found', {}, None)
            return {'key': key}, {}
        if route == 'items/top':
            assert 'q=' in path
            return [item for item in self.items.values() if item['data']['itemType'] != 'attachment'], {}
        if route == 'items':
            assert request['headers']['Zotero-API-Key'] == 'fixture-key'
            value = request['data'][0]
            key = f'ITEM{len(self.items) + 1:04}'
            self.items[key] = {'key': key, 'version': 1, 'data': dict(value)}
            return {'successful': {'0': {'key': key}}, 'failed': {}}, {}
        _, key, *suffix = route.split('/')
        item = self.items[key]
        if suffix == ['children']:
            return [row for row in self.items.values() if row['data'].get('parentItem') == key], {}
        if suffix == ['file', 'view', 'url']:
            return (self.directory / key).as_uri().encode(), {}
        if suffix == ['file']:
            assert request['headers']['If-None-Match'] == '*'
            form = request['form']
            if 'upload' not in form:
                return {'url': f'http://localhost:23119/api/local/uploads/{key}', 'uploadKey': key,
                        'contentType': 'application/octet-stream', 'prefix': '', 'suffix': ''}, {}
            payload = self.uploads[key]
            (self.directory / key).write_bytes(payload)
            item['data'].update(md5=hashlib.md5(payload).hexdigest(), mtime=1000)
            self.upload_count += 1
            return b'', {}
        if request.get('method') == 'PATCH':
            assert request['headers']['If-Unmodified-Since-Version'] == str(item['version'])
            item['data'].update(request['data'])
            item['version'] += 1
        return item, {}


def workflow(directory):
    source = directory / 'sample.pdf'
    source.write_bytes(ORIGINAL)
    database = ZoteroDouble(directory)
    paper = paper_sources.record('Test Paper', authors=['Sample Author'], doi='10.1000/sample',
                                 venue='AAAI', year='2026', venue_source='mock publication record')
    job = {'paper': paper, 'venue': 'CVPR', 'year': '2026', 'collection': 'COLLECTION1',
           'mode': 'dual', 'localPDF': str(source)}
    with (patch.object(worker, 'Zotero', return_value=database),
          patch.object(worker, 'STATE', directory / 'state'),
          patch.object(worker, 'translate', return_value={'dual': TRANSLATED}) as translate,
          patch.object(worker, 'emit') as events):
        worker.import_paper(job)
        first_key = next(iter(database.items))
        tags = database.items[first_key]['data']['tags']
        assert tags == [{'tag': 'AAAI2026'}]
        assert database.items[first_key]['data']['collections'] == ['COLLECTION1']
        worker.import_paper({**job, 'localPDF': ''})
        worker.import_paper({**job, 'collection': 'COLLECTION2', 'venue': 'ICCV', 'year': '2025'})
        assert len(database.items) == 3 and database.upload_count == 2
        assert translate.call_count == 1
        assert database.items[first_key]['data']['collections'] == ['COLLECTION1', 'COLLECTION2']
        assert database.items[first_key]['data']['tags'] == [{'tag': 'AAAI2026'}]
        assert [call.kwargs.get('outcome') for call in events.call_args_list if call.args == ('complete',)] == ['done'] * 3
        titles = [row['data']['title'] for row in database.items.values()]
        assert titles == ['Test Paper', '原文PDF', '中英对照PDF']
        assert [row['data']['filename'] for row in database.children(first_key)] == ['原文PDF.pdf', '中英对照PDF.pdf']
    print('PASS simulated import, verified AAAI2026 instead of query hint CVPR2026, original + translation upload and idempotency')


def translation_progress():
    result = {'status': 'success', 'fileList': ['result-dual.pdf']}
    query = [
        {'tasks': [{'taskId': 'a', 'progress': 42, 'finished': False}]},
        {'tasks': []}, {'history': [{'taskId': 'a', 'finished': True, 'status': 'success', 'result': result}]},
    ]
    updates = []

    def report(message, *, progress=None):
        updates.append((message, progress))

    def disconnected_events(*_):
        yield [{'taskId': 'other', 'progress': 99}, {'taskId': 'a', 'progress': 17, 'message': 'translate 2/12'}]
        yield [{'taskId': 'a', 'progress': 17, 'message': 'translate 2/12'}]
        raise urllib.error.URLError('simulated SSE disconnect')

    def without_task_log(port, path, **kwargs):
        if path.endswith('/log'):
            raise urllib.error.HTTPError(path, 404, 'older server', {}, None)
        return query.pop(0)

    with (patch.object(monitor, 'task_events', side_effect=disconnected_events),
          patch.object(monitor, 'request', side_effect=without_task_log), patch.object(monitor.time, 'sleep')):
        completed = monitor.finish_job(8890, 'a', report)
        assert completed['status'] == 'success' and completed['fileList'] == result['fileList']
    assert updates == [('PDF2zh 正在翻译 · 2/12', 17), ('PDF2zh 正在处理…', 42)]
    live_job = {'taskId': 'a', 'finished': True, 'status': '完成', 'result': result}
    with patch.object(monitor, 'task_events', return_value=([job] for job in [live_job])):
        completed = monitor.finish_job(8890, 'a', report)
        assert completed['status'] == 'success' and completed['fileList'] == result['fileList']
    live_job = {'taskId': 'a', 'finished': True, 'status': '失败', 'error': 'HTTP 429 rate limit'}
    with patch.object(monitor, 'task_events', return_value=([job] for job in [live_job])):
        try:
            monitor.finish_job(8890, 'a', report)
        except translator.FailedTranslationJob as error:
            assert '限流' in translator.error_reason(error)
        else:
            raise AssertionError('A finished failed task was accepted')
    running = {'taskId': 'a', 'status': 'running', 'progress': 94}
    live = [[running], [running], [{'taskId': 'a', 'status': 'success', 'result': result}]]
    progress_log = [{'lines': [
        'translate ━━━ 51/100 0:00:01 0:00:01',
        'translate ━━━ 96/100 0:00:03 0:00:01',
        'Typesetting (2/3) ━━━ 25/40 0:00:03 0:00:01',
    ]}, {'lines': ['translate ━━━ 100/100 0:00:05 0:00:00']}]
    with (patch.object(monitor, 'task_events', return_value=(snapshot for snapshot in live)),
          patch.object(monitor, 'request', side_effect=progress_log) as log):
        assert monitor.finish_job(8890, 'a', report)['status'] == 'success'
        assert all(call.args[1] == '/api/task/a/log' for call in log.call_args_list)
    assert updates[-2:] == [
        ('PDF2zh · Typesetting · 25/40 · 第 2/3 部分', 96),
        ('翻译引擎已完成，PDF2zh 正在生成译文…', 100),
    ]
    assert paper_sources.conference_label('CVPR2026') == ('CVPR', '2026')
    assert paper_sources.conference_label('Proceedings of the IEEE/CVF Conference on Computer Vision and Pattern Recognition', '2026') == ('CVPR', '2026')
    print('PASS PDF2zh live progress, deduplication, polling fallback and history')


def translation_server_cleanup(directory):
    other = directory / 'another-job.pdf'
    other.write_bytes(ORIGINAL)
    submitted = []
    updates = []

    def report(message, *, progress=None):
        updates.append((message, progress))

    def request(port, endpoint, payload=None, **_):
        if endpoint == '/translate':
            payload = json.loads(b''.join(payload))
            assert payload['dual'] and payload['noMono']
            assert not payload['mono'] and not payload['noDual']
            source = directory / payload['fileName']
            source.write_bytes(ORIGINAL)
            output = source.with_suffix('.zh-CN.dual.pdf')
            output.write_bytes(TRANSLATED)
            submitted.append(output.name)
            return {'status': 'accepted', 'taskId': 'job'}
        assert endpoint == '/translatedFile/' + submitted[-1]
        return (directory / submitted[-1]).read_bytes()

    with (patch.object(translator, 'request', side_effect=request),
          patch.object(translator, 'has_test_translation', return_value=False),
          patch.object(translator, 'finish_job') as finish):
        finish.side_effect = lambda *args, **kwargs: {'status': 'success', 'fileList': submitted[-1:]}
        assert translator.translate_on_server(8890, ORIGINAL, 'dual', report, {}, output_dir=directory) == {'dual': TRANSLATED}
        assert updates[-1][1] == 100
        assert list(directory.iterdir()) == [other]
        finish.side_effect = translator.FailedTranslationJob('terminal failure')
        try:
            translator.translate_on_server(8890, ORIGINAL, 'dual', report, {}, output_dir=directory)
        except translator.FailedTranslationJob:
            pass
        else:
            raise AssertionError('Expected PDF2zh to fail')
        assert list(directory.iterdir()) == [other]
        finish.side_effect = urllib.error.URLError('active job, connection lost')
        try:
            translator.translate_on_server(8890, ORIGINAL, 'dual', report, {}, output_dir=directory)
        except urllib.error.URLError:
            pass
        else:
            raise AssertionError('Expected the connection to fail')
        assert len(list(directory.iterdir())) == 3
    print('PASS terminal PDF2zh file cleanup, mode flags and preservation of active/other jobs')


def translation_update(directory):
    (directory / 'server.py').write_text('__version__ = "4.1.8"\n')
    (directory / 'utils').mkdir()
    (directory / 'utils/auto_update.py').touch()
    response = directory / 'update-decision'

    def select(decision):
        def announce(current, latest):
            assert (current, latest) == ('4.1.8', '4.3.0')
            response.write_text(decision)
        return pdf2zh_update.UpdatePrompt(response, announce)

    with (patch.object(pdf2zh_update, 'release', side_effect={'github': '4.3.0', 'gitee': '4.1.9'}.__getitem__),
          patch.object(pdf2zh_update, 'install_update') as update):
        select('skip')(directory, lambda _: None)
        update.assert_not_called()
        prompt = select('update')
        prompt(directory, lambda _: None)
        prompt(directory, lambda _: None)
        update.assert_called_once_with(directory, '4.1.8', '4.3.0', 'github')
    with patch.object(pdf2zh_update, 'release', return_value='4.1.8'):
        assert pdf2zh_update.available_update(directory) is None
    python = directory / '.venv/bin/python'
    python.parent.mkdir(parents=True)
    python.symlink_to(sys.executable)
    config = directory / 'config'
    config.mkdir()
    (config / 'config.toml').write_text('test_key = "existing"\n')
    updater = directory / 'utils/auto_update.py'
    updater.write_text("""
from pathlib import Path

def perform_update_optimized(target, current, expected_version, update_source):
    path = Path(target)
    (path / 'server.py').write_text(f'__version__ = "{expected_version}"')
    (path / 'config').mkdir()
    (path / 'config/config.toml').write_text('test_key = ""')
    (path / 'config/config.toml.example').write_text('new_setting = true')
""")
    pdf2zh_update.install_update(directory, '4.1.8', '4.3.0', 'github')
    assert pdf2zh_update.installed_version(directory) == '4.3.0'
    assert (config / 'config.toml').read_text() == 'test_key = "existing"\n'
    assert (config / 'config.toml.example').is_file()
    updater.write_text("""
from pathlib import Path
def perform_update_optimized(target, current, expected_version, update_source):
    (Path(target) / 'server.py').write_text(f'__version__ = "{expected_version}"\\nfrom update_server import PENDING')
""")
    try:
        pdf2zh_update.install_update(directory, '4.3.0', '4.3.6', 'github')
    except RuntimeError as error:
        assert 'update_server.py' in str(error)
    else:
        raise AssertionError('incomplete update was accepted')
    assert pdf2zh_update.installed_version(directory) == '4.3.0'
    print('PASS incomplete PDF2zh upgrade retains previous server')
    print('PASS update source selection, approval, staged activation and preservation of active settings')


def isolated_server_layout(directory):
    from translation import service
    from translation.layout import startup_files
    from translation.diagnostics import report_failure

    python = directory / '.venv/bin/python'
    python.parent.mkdir(parents=True)
    python.symlink_to(sys.executable)
    (directory / 'utils').mkdir()
    (directory / 'utils/__init__.py').touch()
    (directory / 'utils/execute.py').touch()
    (directory / 'config').mkdir()
    (directory / 'config/config.toml').write_text('[deepseek_detail]\ndeepseek_api_key = "fixture"\n')
    (directory / 'unrelated.py').touch()
    (directory / '.pdf2zh-upgrade.json').touch()
    entry = directory / 'server.py'

    def launch(name):
        work = directory / name
        work.mkdir()
        with (work / 'test.log').open('wb') as log:
            process = service.start_server(directory, work, 8890, log)
            try:
                assert process.wait(timeout=10) == 0, (work / 'test.log').read_text()
            finally:
                service.stop_child(process)
        assert (work / 'ready').read_text() == name
        assert not (work / '.pdf2zh-upgrade.json').exists()
        assert not (work / 'unrelated.py').exists()
        return work

    entry.write_text("from pathlib import Path\nPath('ready').write_text('legacy')\n")
    assert not (launch('legacy') / 'update_server.py').exists()
    print('PASS legacy isolated server starts without updater or unrelated recovery state')

    entry.write_text("""from pathlib import Path
if __name__ == '__main__':
    from update_server import PENDING, recover_on_start
    assert not Path(PENDING).exists()
    Path('ready').write_text('current')
""")
    with patch.object(service, 'existing_service', return_value=None):
        ok, problem = service.check_environment(directory)
        assert not ok and 'update_server.py' in problem
    try:
        startup_files(directory)
    except RuntimeError as error:
        assert 'update_server.py' in str(error)
    else:
        raise AssertionError('incomplete launch must be blocked')
    log = directory / 'failure.log'
    log.write_text("ModuleNotFoundError: No module named 'update_server'\nsecret-not-for-output")
    diag = directory / 'safe.txt'
    report_failure(RuntimeError('early exit'), 'App 启动的独立服务', 'deepseek-v4-flash', log, diag)
    assert 'update_server.py' in diag.read_text() and 'secret-not-for-output' not in diag.read_text()
    (directory / 'update_server.py').write_text(
        "PENDING = '.pdf2zh-upgrade.json'\ndef recover_on_start(*args): raise AssertionError()\n")
    assert (launch('current') / 'update_server.py').is_file()
    print('PASS isolated server imports update_server on startup, detects missing file and redacts logs')


def publication_and_diagnostics():
    official = paper_sources.crossref_item({
        'title': ['Facial-R1: Aligning Reasoning and Recognition for Facial Emotion Analysis'],
        'type': 'journal-article', 'container-title': ['Proceedings of the AAAI Conference on Artificial Intelligence'],
        'published': {'date-parts': [[2026, 2]]}, 'DOI': '10.1609/aaai.v40i32.39906',
    })
    similar = paper_sources.record('Facial-R2 Analysis', venue='CVPR', year='2026', venue_source='test record')
    assert paper_sources.publication_tag(official) == 'AAAI2026'
    proceedings = paper_sources.crossref_item({
        'title': ['Test Proceedings Paper'], 'type': 'proceedings-article',
        'container-title': ['IEEE International Conference on Multimedia and Expo (ICME)'],
        'event': {'start': {'date-parts': [[None]]}}, 'published': {'date-parts': [[2026]]},
    })
    assert paper_sources.publication_tag(proceedings) == 'ICME2026'
    missing_date = paper_sources.crossref_item({'title': ['Undated Work'], 'issued': {'date-parts': [[None]]}})
    assert missing_date['year'] == ''
    assert paper_sources.publication_tag(paper_sources.record('Unpublished preprint', year='2025')) == ''
    assert paper_sources.ranking(official, official['title'], 'CVPR', '26') > paper_sources.ranking(similar, official['title'], 'CVPR', '26')
    assert '身份验证' in translator.error_reason('generic failure', 'openai.AuthenticationError: Error code 401')
    assert '文本段落' in translator.error_reason('generic failure', 'The document\n contains no paragraphs.')
    assert translator.error_reason('some generic message') == 'PDF2zh 没有返回具体失败原因。'
    print('PASS title-priority ranking, publisher-derived tags, no guessed preprint tag, and detailed failure classification')


def candidate_limit_and_connection():
    title = 'EmoSet: A Large-scale Visual Emotion Dataset with Rich Attributes'
    refs = [{'title': [f'{title} {i}']} for i in range(24)] + [{'title': [title]}]
    with patch.object(transport, 'fetch', return_value=(json.dumps({'message': {'items': refs}}).encode(), '')) as fetch:
        result = paper_sources.lookup(title, '', '')
        args = urllib.parse.parse_qs(urllib.parse.urlsplit(fetch.call_args.args[0]).query)
        assert int(args['rows'][0]) >= 20 and len(result) == 20 and result[0]['title'] == title
    assert zotero_local.zotero_endpoint('http://localhost:23121/api/') == 'http://127.0.0.1:23121'
    assert zotero_local.zotero_endpoint('http://[::1]') == 'http://[::1]:23119'
    for invalid in ('http://192.0.2.1', 'https://localhost', 'http://user@localhost', 'http://localhost:0',
                    'http://localhost:65536', 'http://localhost:bad', 'http://localhost/api/users/0'):
        try:
            zotero_local.zotero_endpoint(invalid)
        except ValueError:
            pass
        else:
            raise AssertionError(f'Accepted invalid endpoint {invalid}')
    probe = {'action': 'check_zotero', 'zoteroURL': 'http://127.0.0.1:23121'}
    with (patch.object(worker.json, 'load', return_value=probe), patch.object(worker, 'Zotero') as mock,
          patch.object(worker, 'emit') as emit):
        mock.return_value.collections.return_value = [{'id': 'TEST'}]
        mock.return_value.access.return_value = 'pending'
        worker.main()
        mock.assert_called_once_with(root=probe['zoteroURL'], allow_read_only=True)
        mock.return_value.authorize.assert_not_called()
        emit.assert_called_once_with('zotero_connection', count=1, access='pending')
    print('PASS 20 ranked results, endpoint validation, and read-only configured connection check')


def candidate_search_feedback():
    query = 'Unmatched fixture title'
    limited = urllib.error.HTTPError('https://api.openalex.org/works', 429, 'Too Many Requests', {}, None)
    with (patch.object(providers, 'arxiv_search', return_value=[]),
          patch.object(providers, 'openreview', return_value=[]),
          patch.object(providers, 'crossref', return_value=[])):
        assert paper_sources.lookup(query, '', '') == []
        warnings = []
        with patch.object(providers, 'openalex', side_effect=limited):
            assert paper_sources.lookup(query, '', '', 'auto', warn=warnings.append) == []
        assert len(warnings) == 1 and 'OpenAlex' in warnings[0] and '限流' in warnings[0]
        message = {'action': 'lookup', 'query': query}
        with patch.object(worker.json, 'load', return_value=message), patch.object(worker, 'emit') as emit:
            worker.main()
        emit.assert_called_once_with('papers', rows=[], warning='')
    with (patch.object(providers, 'arxiv_search', side_effect=ValueError()),
          patch.object(providers, 'openreview', side_effect=ValueError()),
          patch.object(providers, 'crossref', side_effect=urllib.error.URLError('offline')),
          patch.object(providers, 'openalex', side_effect=limited)):
        try:
            paper_sources.lookup(query, '', '', 'auto')
        except ValueError as error:
            assert 'Crossref 连接失败' in str(error) and 'OpenAlex 请求限流' in str(error)
        else:
            raise AssertionError('All sources failed but lookup reported an empty result')
    print('PASS empty lookup, partial-source warning and complete lookup failure')


def retry_after_upload_error(directory):
    source = directory / 'retry.pdf'
    source.write_bytes(sample_pdf('DOI: 10.1000/retry'))
    database = ZoteroDouble(directory)
    real_attach = database.attach
    job = {'paper': paper_sources.record('Retry Paper', doi='10.1000/retry'), 'venue': 'CVPR2026',
           'collection': 'COLLECTION1', 'mode': 'dual', 'localPDF': str(source)}

    def fail_translation_upload(parent, title, filename, data, marker=''):
        if marker:
            raise RuntimeError('mock interrupted upload')
        return real_attach(parent, title, filename, data, marker)

    with (patch.object(worker, 'Zotero', return_value=database),
          patch.object(worker, 'STATE', directory / 'state'),
          patch.object(worker, 'translate', return_value={'dual': TRANSLATED}) as translate,
          patch.object(worker, 'emit')):
        with patch.object(database, 'attach', side_effect=fail_translation_upload):
            try:
                worker.import_paper(job)
            except RuntimeError as error:
                assert '原文已入库' in str(error)
            else:
                raise AssertionError('Expected the simulated upload to fail')
        worker.import_paper(job)
        assert translate.call_count == 1 and database.upload_count == 2
        assert not list((directory / 'state').rglob('*.pdf'))
    print('PASS retrying a failed translation upload reuses the generated PDF')


def swapped_cache(directory):
    database = ZoteroDouble(directory)
    parent = database.create({'itemType': 'document', 'title': 'Test'})
    with (patch.object(worker, 'STATE', directory / 'state'),
          patch.object(worker, 'translate', return_value={'dual': TRANSLATED}) as translate,
          patch.object(worker, 'emit')):
        with patch.object(database, 'attach', side_effect=RuntimeError('Upload interrupted')):
            try:
                worker.translate_and_attach(database, parent, ORIGINAL, 'dual')
            except RuntimeError as error:
                assert str(error) == 'Upload interrupted'
        path, = (directory / 'state').rglob('*.pdf')
        path.write_bytes(sample_pdf('Wrong paper with the same page count'))
        worker.translate_and_attach(database, parent, ORIGINAL, 'dual')
        assert translate.call_count == 2
        assert database.attachment_pdf(database.children(parent)[0]['key']) == TRANSLATED
        assert not list((directory / 'state').rglob('*.sha256'))
    print('PASS rejected swapped translation cache and cleaned its checksum after attachment')


def replace_test_translation(directory):
    database = ZoteroDouble(directory)
    parent = database.create({'itemType': 'document', 'title': 'Previous test paper'})
    digest = hashlib.sha256(ORIGINAL).hexdigest()[:24]
    marker = f'{digest}-pdf2zh-next-deepseek-en-zhCN-dual'
    bad_pdf = sample_pdf('fixture placeholder')
    old_key = database.attach(parent, '中文译文（双语对照）', 'old-dual.pdf', bad_pdf, marker)
    with (patch.object(worker, 'STATE', directory / 'state'),
          patch.object(worker, 'has_test_translation', side_effect=lambda data: data == bad_pdf),
          patch.object(worker, 'translate', return_value={'dual': TRANSLATED}) as translate,
          patch.object(worker, 'emit')):
        worker.translate_and_attach(database, parent, ORIGINAL, 'dual')
        worker.translate_and_attach(database, parent, ORIGINAL, 'dual')
        assert translate.call_count == 1
    assert database.get_item(old_key)['data']['title'] == '中英对照PDF（旧版错译）'
    assert database.attachment_pdf(old_key) == bad_pdf
    assert [row['data']['title'] for row in database.children(parent)] == ['中英对照PDF（旧版错译）', '中英对照PDF']
    print('PASS preserved the old attachment and linked the verified replacement exactly once')


def batch_workflow(directory):
    database = ZoteroDouble(directory)
    local = directory / 'batch.pdf'
    local.write_bytes(sample_pdf())
    pause = directory / 'pause-requested'
    settings = [
        {'jobID': f'queue-{i}', 'paper': paper_sources.record(f'Test paper {i}', doi=f'10.1000/test{i}'),
         'mode': 'dual', 'collection': 'COLLECTION1', 'serverID': database.server_id, 'localPDF': str(local)}
        for i in range(1, 5)
    ]
    calls = []
    opened = []
    closed = []
    events = []
    real_emit = worker.emit

    @contextmanager
    def service(install, status, diagnostic, update):
        opened.append(install)
        try:
            yield 8890, {}, '复用已有服务', None, None
        finally:
            closed.append(install)

    def reply(port, data, mode, status, detail, *, output_dir, engine_directory, checkpoint):
        job_id = worker.current_job.get()
        calls.append(job_id)
        status('PDF2zh 正在处理…', progress=42)
        if job_id == 'queue-2' and calls.count(job_id) == 1:
            raise RuntimeError('Simulated translation failure')
        if job_id == 'queue-3':
            pause.touch()
        return {'dual': TRANSLATED}

    with (patch.object(worker, 'confirm_pdf', return_value=True),
          patch.object(worker, 'Zotero', return_value=database) as connect,
          patch.object(worker, 'STATE', directory / 'batch-state'),
          patch.object(translator, 'open_translation_server', side_effect=service),
          patch.object(translator, 'ensure_engine') as readiness,
          patch.object(translator, 'translate_on_server', side_effect=reply),
          patch('builtins.print', side_effect=lambda line, **kwargs: events.append(json.loads(line))),
          patch.object(worker, 'emit', wraps=real_emit)):
        worker.run_batch(settings, pause)
        assert connect.call_count == 1 and len(opened) == len(closed) == 1
        assert calls == ['queue-1', 'queue-2', 'queue-3']
        assert readiness.call_count == 2
        assert [(e['event'], e.get('jobID')) for e in events if e['event'] in ('error', 'complete', 'batch_paused')] == [
            ('complete', 'queue-1'), ('error', 'queue-2'), ('complete', 'queue-3'), ('batch_paused', None)]
        assert any(e['event'] == 'original_saved' and e.get('jobID') == 'queue-2' for e in events)
        local.unlink()
        worker.run_batch([{**settings[1], 'originalSaved': True}])
        assert calls[-1] == 'queue-2'
        assert events[-2]['event'] == 'complete'
        assert len(opened) == len(closed) == 2
        assert len([row for row in database.items.values() if row['data']['itemType'] != 'attachment']) == 3
    print('PASS serial batch, shared service, single failure isolation, pause between papers, and retry from saved original')


def source_adapters():
    title = 'EmoSet: A Large-scale Visual Emotion Dataset with Rich Attributes'
    doi = '10.1109/iccv51070.2023.01864'
    page = 'https://openaccess.thecvf.com/content/ICCV2023/html/Yang_EmoSet_ICCV_2023_paper.html'
    pdf = page.replace('/html/', '/papers/').replace('.html', '.pdf')
    index = 'https://openaccess.thecvf.com/ICCV2023?day=all'
    acm_doi = '10.1145/1000000.1000001'
    acm_page = 'https://dl.acm.org/doi/' + acm_doi
    acm_pdf = 'https://dl.acm.org/doi/pdf/' + acm_doi
    open_work = {'display_name': title, 'doi': f'https://doi.org/{doi}', 'publication_year': 2023,
                 'primary_location': {'landing_page_url': f'https://doi.org/{doi}', 'source': {'display_name': 'ICCV'}},
                 'best_oa_location': {'is_oa': True, 'pdf_url': pdf}}
    row = {'title': title + '.', 'p': 'https://dblp.org/rec/conf/iccv/YangHDLC023', 'doi': f'https://doi.org/{doi}',
           'year': '2023', 'page': f'https://doi.org/{doi}', 'author': 'Jingyuan Yang', 'ordinal': '1'}
    sparql = {'results': {'bindings': [{key: {'value': value} for key, value in row.items()}]}}
    attempted = []

    def fetch(url, **kwargs):
        attempted.append(url)
        host = urllib.parse.urlsplit(url).hostname
        if host == 'doi.org':
            raise urllib.error.HTTPError(url, 403, 'fixture denial', {}, None)
        if host == 'api.openalex.org':
            return json.dumps({'results': [open_work]}).encode(), url
        if host == 'sparql.dblp.org':
            return json.dumps(sparql).encode(), url
        if url == index:
            return f'<a href="{page}">Similar title</a><a href="{page}">{title}</a>'.encode(), url
        if url == page:
            return f'<meta name="citation_pdf_url" content="{pdf}">'.encode(), url
        if url == acm_page:
            return f'<meta name="citation_pdf_url" content="{acm_pdf}">'.encode(), url
        if url in (pdf, acm_pdf):
            kwargs['progress'](50)
            return ORIGINAL, url
        raise AssertionError(url)

    reports = []
    options = {'status': lambda *values: reports.append(values), 'found': lambda *values: reports.append(values)}
    direct_issues = []
    with (patch.object(transport, 'fetch', side_effect=fetch),
          patch.object(validation, 'pdf_identity', return_value='match') as checked):
        results = paper_sources.lookup(title, '', '', 'openalex')
        assert results[0]['source'] == 'OpenAlex' and results[0]['pdfs'] == [pdf]
        results = paper_sources.lookup(title, '', '', 'dblp')
        assert results[0]['source'] == 'DBLP' and results[0]['authors'] == ['Jingyuan Yang'] and results[0]['doi'] == doi
        assert paper_sources.publication_tag(results[0]) == 'ICCV2023'
        assert paper_sources.acquire_pdf(results[0], direct_issue=direct_issues.append, **options) == ORIGINAL
        assert attempted.index(f'https://doi.org/{doi}') < attempted.index(index)
        assert len(direct_issues) == 1 and '403' in direct_issues[0]
        assert reports[-1] == (pdf, 'CVF · 开放会议版') and reports[-2][1] == 50
        checked.assert_called_once_with(ORIGINAL, results[0])
        reports.clear()
        assert paper_sources.acquire_pdf(paper_sources.record('ACM article', doi=acm_doi), **options) == ORIGINAL
        assert reports[-1] == (acm_pdf, 'ACM Digital Library')
        assert acm_page not in attempted
    print('PASS explicit search adapters, CVF index title match, ACM PDF metadata and download progress')


def publisher_web_fallback():
    doi = '10.1145/3290605.3300834'
    acm = 'https://dl.acm.org/doi/' + doi
    cnki = 'https://kns.cnki.net/kcms2/article/abstract?v=fixture'
    for page in (acm, cnki):
        item = (paper_sources.record('Article', doi=doi, url=acm) if page == acm
                else paper_sources.record('论文', url=cnki, source='中国知网'))

        def fetch(url, **_):
            if url == cnki:
                return b'<html></html>', 'https://kns.cnki.net/verify/home'
            assert url == 'https://dl.acm.org/doi/pdf/' + doi
            raise urllib.error.HTTPError(url, 403, 'fixture access check', {}, None)

        with (patch.object(transport, 'fetch', side_effect=fetch) as fetched,
              patch.object(providers, 'openalex', return_value=[])):
            try:
                paper_sources.acquire_pdf(item)
            except paper_sources.PDFProblem as error:
                assert error.waiting and error.reason == 'access' and error.url == page
            else:
                raise AssertionError('Expected a handoff to the publisher web view')
            assert fetched.call_count == 1
    print('PASS CNKI verification and ACM 403 preserve the paper URL and avoid duplicate publisher requests')


def missing_fulltext_and_supplement(directory):
    database = ZoteroDouble(directory)
    job = {'paper': paper_sources.record('已核对的中文论文', source='中国知网', url='https://kns.cnki.net/example'),
           'collection': 'COLLECTION1', 'serverID': database.server_id, 'mode': 'none'}
    forbidden = urllib.error.HTTPError(job['paper']['url'], 403, 'test access denial', {}, None)
    with patch.object(worker, 'emit') as emit, patch.object(transport, 'fetch', side_effect=forbidden):
        worker.import_paper(job, database)
        outcome = emit.call_args.kwargs
        assert outcome['outcome'] == 'missing' and outcome['reason'] == 'access'
        key = next(iter(database.items))
        path = directory / 'downloaded-cnki.pdf'
        path.write_bytes(ORIGINAL)
        with patch.object(worker, 'confirm_pdf', return_value=True):
            worker.import_paper({**job, 'zoteroKey': key, 'localPDF': str(path)}, database)
        assert emit.call_args.kwargs['outcome'] == 'done'
        assert len(database.items) == 2 and len(database.children(key)) == 1
        assert database.original_pdf(key) == ORIGINAL
    acm = 'https://dl.acm.org/doi/pdf/10.1145/123.456'
    for status, reason, waiting in [(403, 'access', True), (429, 'rate_limit', False)]:
        error = urllib.error.HTTPError(acm, status, 'fixture failure', {}, None)
        with patch.object(transport, 'fetch', side_effect=error):
            try:
                paper_sources.acquire_pdf(paper_sources.record('ACM', pdfs=[acm]))
            except paper_sources.PDFProblem as problem:
                assert (problem.reason, problem.waiting) == (reason, waiting)
            else:
                raise AssertionError('Expected a categorized failure')
    print('PASS CNKI PDF supplement attaches to the same Zotero item and pending access differs from retryable failure')


def institution_direct():
    cnki = 'https://kns.cnki.net/kcms2/article/abstract?fixture'
    cnki_pdf = 'https://kns.cnki.net/download?fixture'
    ieee = 'https://ieeexplore.ieee.org/document/12345'
    stamp = 'https://ieeexplore.ieee.org/stamp/stamp.jsp?arnumber=12345'
    ieee_pdf = 'https://ieeexplore.ieee.org/stampPDF/getPDF.jsp?tp=&arnumber=12345'
    pages = {
        cnki: b'<a href="https://other.example/article.pdf">PDF</a><a href="/download?fixture">PDF &#19979;&#36733;</a>',
        ieee: (b'<meta name="citation_title" content="IEEE test paper">'
               b'<meta name="citation_doi" content="10.1109/test">'
               b'<meta name="citation_author" content="IEEE Test Author">'),
        stamp: b'<iframe src="/stampPDF/getPDF.jsp?tp=&amp;arnumber=12345"></iframe>',
        cnki_pdf: ORIGINAL,
        ieee_pdf: ORIGINAL,
    }
    visited = []

    def fetch(url, **options):
        visited.append(url)
        return pages[url], url

    sources = []
    records = []
    found = lambda url, label: sources.append((url, label))
    with patch.object(transport, 'fetch', side_effect=fetch), patch.object(validation, 'pdf_identity', return_value='match'):
        cnki_paper = paper_sources.record('期刊论文', source='中国知网', url=cnki)
        assert paper_sources.acquire_pdf(cnki_paper, found=found) == ORIGINAL
        ieee_paper = paper_sources.record('IEEE test paper', doi='10.1109/test', venue='ICCV', year='2023',
                                         url=ieee, pdfs=['https://arxiv.org/pdf/1234.5678'])
        assert paper_sources.acquire_pdf(ieee_paper, found=found, publisher_record=records.append) == ORIGINAL
    assert visited == [cnki, cnki_pdf, ieee, stamp, ieee_pdf]
    assert sources == [(cnki_pdf, '中国知网'), (ieee_pdf, 'IEEE Xplore')]
    assert records[0]['authors'] == ['IEEE Test Author'] and records[0]['doi'] == '10.1109/test'
    print('PASS campus network CNKI advertised PDF, IEEE PDF viewer, and direct IEEE citation metadata')


def ieee_wrong_open_copy():
    doi = '10.1109/example'
    ieee_url = 'https://ieeexplore.ieee.org/document/1111'
    repository = 'https://repository.example/example.pdf'
    item = paper_sources.record('IEEE test title', doi=doi, url=ieee_url)
    calls = []
    notes = []

    def fetch(url, **options):
        calls.append(url)
        if url == ieee_url:
            return b'<html><title>Just a moment</title><body>Verify you are human</body></html>', url
        if url == repository:
            return ORIGINAL, url
        raise AssertionError(url)

    indexed = {**item, 'open_locations': [{'pdf_url': repository, 'version': 'acceptedVersion'}]}
    with (patch.object(transport, 'fetch', side_effect=fetch),
          patch.object(providers, 'openalex', return_value=[indexed]),
          patch.object(validation, 'pdf_identity', return_value='conflict')):
        try:
            paper_sources.acquire_pdf(item, direct_issue=notes.append)
        except paper_sources.PDFProblem as problem:
            assert problem.waiting and '无法核对为同一篇论文' in str(problem)
        else:
            raise AssertionError('An unmatched PDF must not be filed')
    assert calls == [ieee_url, repository] and notes == ['站点返回人机验证页面。']
    print('PASS stop at IEEE verification, retain the direct failure and refuse an unmatched repository PDF')


def pdf_verification(directory):
    title = 'Identity Validation for Research Papers'
    item = paper_sources.record(title, doi='10.1000/sample')
    for data in (b'%PDF-1.7 fake %%EOF', sample_pdf(count=0), ORIGINAL[:-12]):
        assert paper_sources.pdf_identity(data, item) == 'invalid'
    assert paper_sources.pdf_identity(ORIGINAL, item) == 'match'
    assert paper_sources.pdf_identity(sample_pdf(title), item) == 'match'
    assert paper_sources.pdf_identity(sample_pdf('See ' + title + ' in related work'), item) == 'unknown'
    assert paper_sources.pdf_identity(sample_pdf('Survey'), {'title': 'Survey'}) == 'unknown'
    assert paper_sources.pdf_identity(sample_pdf('arXiv:2312.06925v1'), {'arxiv': '2312.06925'}) == 'match'
    path = directory / 'manual.pdf'
    decisions = []
    def confirm(data, paper):
        decisions.append(paper)
        return True
    path.write_bytes(sample_pdf('DOI: 10.1000/sample2'))
    try:
        paper_sources.acquire_pdf(item, path, confirm=confirm)
    except paper_sources.PDFProblem as error:
        assert error.reason == 'local_file' and not decisions
    else:
        raise AssertionError('Conflicting DOI should block import')
    path.write_bytes(sample_pdf())
    assert paper_sources.acquire_pdf(item, path, confirm=confirm) == path.read_bytes()
    assert decisions == [item]
    assert not paper_sources.valid_translation(ORIGINAL, ORIGINAL, 'dual')
    assert not paper_sources.valid_translation(sample_pdf(count=3), ORIGINAL, 'dual')
    assert not paper_sources.valid_translation(sample_pdf(count=2), ORIGINAL, 'mono')
    assert paper_sources.valid_translation(sample_pdf(count=2), ORIGINAL, 'dual')
    print('PASS PDF structure, DOI conflicts, heading, arXiv ID, manual confirmation and page counts')


def recover_translation(directory):
    stem = 'paper-inbox-' + 'a' * 32
    output = directory / 'translated'
    output.mkdir()
    saved = dict(port=8890, taskId='', state='submitting', outputDir=str(output), stem=stem,
                 digest=hashlib.sha256(ORIGINAL).hexdigest(), mode='dual')
    results = []
    filename = stem + '.zh-CN.dual.pdf'
    def request(port, endpoint, **options):
        assert port == 8890
        if endpoint == '/health':
            return {'outputDir': str(output)}
        if endpoint == '/api/tasks':
            return {'tasks': []}
        if endpoint == '/api/history':
            return {'history': [{'fileName': stem + '.pdf', 'taskId': 'prior'}]}
        assert endpoint == '/translatedFile/' + filename
        return TRANSLATED
    with (patch.object(translator, 'request', side_effect=request),
          patch.object(translator, 'submit_translation') as submit,
          patch.object(translator, 'finish_job') as finish,
          translator.TranslationSession(directory) as session):
        finish.return_value = {'status': 'success', 'fileList': [filename]}
        def retry(previous):
            return session.translate(ORIGINAL, 'dual', lambda *a, **kw: None, resume=previous, checkpoint=results.append)
        assert retry(saved) == {'dual': TRANSLATED}
        assert results[-1] == {**saved, 'taskId': 'prior', 'state': 'fetching'}
        assert retry(results[-1]) == {'dual': TRANSLATED}
        finish.return_value = {'status': 'success', 'fileList': ['another-task.dual.pdf']}
        for previous in (saved, {**saved, 'digest': 'different'}, {**saved, 'taskId': 'other'}):
            try:
                retry(previous)
            except translator.TranslationFailure:
                pass
            else:
                raise AssertionError('Wrong output/task was reused')
        submit.assert_not_called()
    print('PASS lost translation response, second recovery, task binding and no duplicate submissions')


def preprint_search():
    title = 'Attention Is All You Need'
    feed = f"""<feed xmlns="http://www.w3.org/2005/Atom"><entry>
        <id>http://arxiv.org/abs/1706.03762v7</id><title>{title}</title>
        <published>2017-06-12</published><author><name>A. Author</name></author>
        </entry></feed>""".encode()
    def note(key, venue):
        return {'id': key, 'forum': key, 'content': {'title': {'value': 'Other paper ' + key},
                'venue': {'value': venue}, 'pdf': {'value': '/pdf/abc.pdf'}}}
    notes = [note('ID1', 'ICLR 2024 Oral'), note('ID2', 'ICLR 2024 Submission'),
             note('ID3', 'Withdrawn ICLR 2024 Submission'), {**note('reply', ''), 'forum': 'ID2'}]
    def fetch(url, **options):
        if url.startswith('https://export.arxiv.org/api/query?'):
            return feed, url
        assert url.startswith('https://api2.openreview.net/notes')
        return json.dumps({'notes': notes}).encode(), url
    with (patch.object(transport, 'fetch', side_effect=fetch),
          patch.object(providers, 'crossref', return_value=[]),
          patch.object(providers, 'openalex', return_value=[])):
        rows = paper_sources.lookup(title, '', '', 'auto')
        assert len(rows) == 1 and rows[0]['title'] == title and rows[0]['source'] == 'arXiv'
        assert rows[0]['arxiv'] == '1706.03762' and rows[0]['pdfs'] == ['https://arxiv.org/pdf/1706.03762v7']
        for url in ('1706.03762', 'https://arxiv.org/pdf/1706.03762v7.pdf', 'arXiv:1706.03762v7'):
            assert paper_sources.lookup(url, '', '')[0]['title'] == title
        for path in ('forum', 'pdf'):
            record, = paper_sources.lookup('https://openreview.net/' + path + '?id=ID1', '', '')
            assert not paper_sources.publication_tag(record)
            assert not record['pdfs']
        records = paper_sources.lookup('Other paper', '', '', 'openreview')
        assert sorted(paper_sources.publication_tag(r) for r in records) == ['', '', '']
    print('PASS arXiv discovery and versioned links, explicit OpenReview metadata only')


def review_policy():
    from literature import policy
    title = 'An isolated reference with a withdrawn and an accepted version'
    def note(key, venue):
        return {'id': key, 'forum': key, 'content': {
            'title': title, 'authors': ['A. Author'], 'venue': venue,
            'doi': '10.1000/shared', 'pdf': 'https://arxiv.org/pdf/1706.03762v1'}}
    notes = [note('OLD', 'ICLR 2024 Withdrawn Submission'), note('NEW', 'ICLR 2024 Oral')]
    for order in (notes, notes[::-1]):
        with patch.object(transport, 'fetch', return_value=(json.dumps({'notes': order}).encode(), '')) as fetch:
            items = paper_sources.lookup(title, '', '', 'openreview')
            assert len(items) == 2 and all(not p['pdfs'] and not paper_sources.publication_tag(p) for p in items)
            assert fetch.call_count == 1 and fetch.call_args.kwargs['metadata']
    merged = paper_sources.record(title, source='Crossref / OpenReview',
                                  pdfs=['https://arxiv.org/pdf/1706.03762v1'])
    with (patch.object(transport, 'fetch') as fetch, patch.object(worker, 'Zotero') as db,
          patch.object(worker, 'emit') as emit):
        for item in items + [merged]:
            try:
                worker.import_paper({'paper': item, 'mode': 'none', 'localPDF': '/never/read'})
            except ValueError as e:
                assert 'OpenReview' in str(e)
            else:
                raise AssertionError('Old record was eligible for upload')
        worker.run_batch([dict(jobID='test', paper=merged)])
        assert any(c.args[0] == 'error' and 'OpenReview' in c.kwargs['message'] for c in emit.call_args_list)
        fetch.assert_not_called()
        db.assert_not_called()
    for url in ('https://openreview.net/pdf?id=OLD', 'https://API2.OPENREVIEW.NET./attachment?id=x'):
        with patch.object(transport, 'request_once', return_value=(None, url)) as request:
            for start in (url, 'https://example.org/'):
                try:
                    transport.fetch(start)
                except ValueError as error:
                    assert 'OpenReview' in str(error)
                else:
                    raise AssertionError('Unexpected OpenReview request')
            assert request.call_count == 1 and request.call_args.args[0] == 'https://example.org/'
    with (patch.object(providers, 'openreview', side_effect=AssertionError('automatic OpenReview call')),
          patch.object(providers, 'openalex', return_value=[]), patch.object(providers, 'arxiv_search', return_value=[]),
          patch.object(providers, 'crossref', return_value=[paper_sources.record(
                title, source='Crossref', pdfs=['https://openreview.net/pdf?id=OLD', 'https://example.org/article.pdf'])])):
        result, = paper_sources.lookup(title, '', '', 'auto')
        assert result['pdfs'] == ['https://example.org/article.pdf']
    print('PASS OpenReview forum isolation, automatic exclusion, old queue, external links and redirects')


def architecture_contracts():
    import ast
    import contextlib
    root = Path(worker.__file__).parent
    forbidden = {'worker', 'translator', 'zotero_local', 'paper_sources', 'local_storage', 'translation'}
    for path in (root / 'literature').glob('*.py'):
        for node in ast.walk(ast.parse(path.read_text())):
            if isinstance(node, ast.ImportFrom):
                assert (node.module or '').split('.')[0] not in forbidden, path
            if isinstance(node, ast.Import):
                assert not any(n.name.split('.')[0] in forbidden for n in node.names), path
    with patch.object(worker.json, 'load', return_value=dict(protocolVersion=999, action='collections')), patch.object(worker, 'Zotero') as db:
        try:
            worker.main()
        except ValueError as error:
            assert '协议版本' in str(error)
        else:
            raise AssertionError('Unsupported protocol did not fail')
        db.assert_not_called()
    out = io.StringIO()
    with contextlib.redirect_stdout(out):
        worker.emit('status', message='versioned')
    assert json.loads(out.getvalue())['protocolVersion'] == 1
    print('PASS literature dependency boundary and Worker protocol version')


if __name__ == '__main__':
    import regression
    import stability
    import responsiveness
    import zotero_contract
    import release123
    import release124
    import release125
    release125.run(sys.modules[__name__])
    release125.recovery_boundaries(sys.modules[__name__])
    release124.run()
    release123.run(sys.modules[__name__])
    zotero_contract.run(ORIGINAL)
    responsiveness.run(sys.modules[__name__])
    stability.run(sys.modules[__name__])
    regression.run(sys.modules[__name__])
    review_policy()
    architecture_contracts()
    preprint_search()
    with tempfile.TemporaryDirectory() as temporary:
        pdf_verification(Path(temporary))
        recover_translation(Path(temporary))
    with tempfile.TemporaryDirectory() as temporary:
        workflow(Path(temporary))
    with tempfile.TemporaryDirectory() as temporary:
        retry_after_upload_error(Path(temporary))
    with tempfile.TemporaryDirectory() as temporary:
        swapped_cache(Path(temporary))
    with tempfile.TemporaryDirectory() as temporary:
        replace_test_translation(Path(temporary))
    with tempfile.TemporaryDirectory() as temporary:
        batch_workflow(Path(temporary))
    with tempfile.TemporaryDirectory() as temporary:
        with patch.object(worker, 'STATE', Path(temporary) / 'state'):
            missing_fulltext_and_supplement(Path(temporary))
    institution_direct()
    ieee_wrong_open_copy()
    source_adapters()
    translation_progress()
    publisher_web_fallback()
    with tempfile.TemporaryDirectory() as temporary:
        translation_server_cleanup(Path(temporary))
    with tempfile.TemporaryDirectory() as temporary:
        translation_update(Path(temporary))
    with tempfile.TemporaryDirectory() as temporary:
        isolated_server_layout(Path(temporary))
    publication_and_diagnostics()
    candidate_limit_and_connection()
    candidate_search_feedback()
