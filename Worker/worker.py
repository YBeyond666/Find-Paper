import hashlib
import json
import re
import signal
import time
import sys
import urllib.error
from contextvars import ContextVar
from contextlib import nullcontext, suppress
from pathlib import Path
from uuid import UUID, uuid4

from literature.acquisition import acquire_pdf
from literature.discovery import lookup
from literature.providers import verify_arxiv_status
from literature.policy import REVIEW_ONLY, WITHDRAWN, institution_provider, review_record
from literature.records import MAX_PDF, conference_label, publication_tag
from literature.transport import PDFProblem
from literature.validation import venue_from_pdf, valid_translation
from pdf2zh_update import UpdatePrompt
from translation.batch import BatchTranslation
from translation.staged import StagedOutput, checksum as cache_checksum, read_regular
from translator import DIAGNOSTIC, SERVER, TranslationFailure, TranslationOutputs, TranslationSession, check_environment, has_test_translation, translate
from local_storage import STATE, private_write
from zotero_local import (AuthorizationDenied, LibraryChanged, UnconfirmedCreation, DEFAULT_ENDPOINT,
                          DUAL_TITLE, ORIGINAL_TITLE, Zotero, file_index, item_identity, lookup_original,
                          receipt, source_marker, verify_item)


PROTOCOL_VERSION = 1
current_job = ContextVar('current_job', default=None)
current_phase = ContextVar('current_phase', default='')


control_directory = None


def wait_for_reply(token, timeout):
    target = control_directory / token
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            value = target.read_text()
            target.unlink()
            return value
        except FileNotFoundError:
            time.sleep(0.03)
    raise BrokenPipeError('未收到应用确认，已停止处理。')


def confirm_pdf(data, paper):
    if not control_directory:
        return False
    token = str(uuid4())
    preview = control_directory / (token + '.pdf')
    private_write(preview, data)
    try:
        emit('confirm_pdf', token=token, title=paper['title'], doi=paper.get('doi', ''))
        return wait_for_reply(token, 900) == 'confirm'
    finally:
        preview.unlink(missing_ok=True)


def emit(event, **values):
    if current_job.get() is not None:
        values['jobID'] = current_job.get()
    # The submitting checkpoint is acknowledged before the first HTTP request.
    # Keep service startup and dependency probes outside that ambiguous window.
    if event == 'translation_checkpoint' and (values.get('checkpoint') or values.get('needsReview')):
        current_phase.set('translate')
        values['phase'] = 'translate'
    boundary = event == 'status' and values.get('phase') == 'file'
    durable = control_directory and current_job.get() and (boundary or event in {
        'started', 'filed', 'original_saved', 'translation_checkpoint', 'complete', 'error'})
    if durable:
        values['ack'] = str(uuid4())
    print(json.dumps({'protocolVersion': PROTOCOL_VERSION, 'event': event, **values}, ensure_ascii=False), flush=True)
    if durable and wait_for_reply(values['ack'], 15) != 'saved':
        raise BrokenPipeError('任务状态写入失败。')


def status(text, *, phase=None, progress=None):
    if phase:
        current_phase.set(phase)
    emit('status', message=text, phase=current_phase.get(), progress=progress)


def translate_and_attach(zotero, key, original, mode, translation=None, paper=None):
    batch = translation if isinstance(translation, BatchTranslation) else None
    with batch.prepare(zotero, key, original) if batch else nullcontext():
        try:
            _attach_outputs(zotero, key, original, mode, translation, paper, batch)
        finally:
            if batch:
                batch.capture = None  # Release the closure holding the input even after upload failure.


def _attach_outputs(zotero, key, original, mode, translation, paper, batch):
    ledger = batch.ledger if batch else None
    options = ('dual', 'mono') if mode == 'both' else (mode,)
    digest = hashlib.sha256(original).hexdigest()[:24]
    titles = {'mono': '中文译文（单语）', 'dual': DUAL_TITLE}

    def old_marker(kind):
        return f'{digest}-pdf2zh-next-deepseek-en-zhCN-{kind}'

    def marker(kind):
        return f'fp2-{ledger.library}-{ledger.digest}-{ledger.profile}-{kind}' if ledger else old_marker(kind)
    legacy_cache = STATE / '待挂载译文'
    cache = legacy_cache
    with suppress(ValueError):
        if job_id := current_job.get():
            cache = legacy_cache / str(UUID(job_id)).upper()

    def cache_paths(kind):
        name = f'{key}-{marker(kind)}.pdf'
        paths = [cache / name]
        if ledger:
            prev = ledger.get(kind)
            if prev and prev['state'] == 'pending' and not batch.restart:
                paths.append(legacy_cache / prev['owner'] / f"{prev['key']}-{marker(kind)}.pdf")
            if not batch.restart and not (batch.job.get('translation') or {}).get('profile'):
                paths.extend(base / f'{key}-{old_marker(kind)}.pdf' for base in (cache, legacy_cache))
        elif cache != legacy_cache:
            paths.append(legacy_cache / name)
        return list(dict.fromkeys(paths))

    def remove_cached(kind):
        for path in cache_paths(kind):
            with suppress(OSError):
                path.unlink(missing_ok=True)
                path.with_suffix('.sha256').unlink(missing_ok=True)
        if cache != legacy_cache:
            with suppress(OSError):
                cache.rmdir()

    def stage(kind, data, source=None):
        if kind not in options or not valid_translation(data, original, kind) or has_test_translation(data):
            raise TranslationFailure('译文结构或内容异常，已停止挂载。')
        target = cache_paths(kind)[0]
        stamp = cache_checksum(target, data)
        private_write(target.with_suffix('.sha256'), stamp)
        if source is not None and not target.exists():
            # A same-volume link survives the temporary service directory's removal.
            try:
                target.hardlink_to(source)
            except OSError:
                private_write(target, data)
        else:
            private_write(target, data)
        return StagedOutput(target, stamp)

    if batch:
        batch.capture = stage
    prior = zotero.children(key)
    missing = []
    for kind in options:
        previous_record = ledger.get(kind) if ledger else None
        markers = [marker(kind)]
        if ledger and not previous_record and not batch.restart:
            markers.append(old_marker(kind))
        candidates = [row for row in prior
                      if any(m in row['data'].get('note', '') for m in markers)
                      and (row['data'].get('md5') or row['data'].get('mtime'))
                      and not row['data'].get('title', '').endswith('（旧版错译）')]
        for row in candidates:
            previous = zotero.attachment_pdf(row['key'])
            expected_md5 = row['data'].get('md5')
            if previous is None or (expected_md5 and hashlib.md5(previous).hexdigest() != expected_md5):
                continue
            if not valid_translation(previous, original, kind):
                continue
            if has_test_translation(previous):
                zotero.rename_attachment(row, titles[kind] + '（旧版错译）')
                continue
            zotero.rename_attachment(row, titles[kind])
            remove_cached(kind)
            if ledger and marker(kind) in row['data'].get('note', ''):
                ledger.save(kind, key, 'attached')
            break
        else:
            missing.append(kind)
    previous = None
    files = {}
    for kind in missing:
        record = ledger.get(kind) if ledger else None
        if record and record['state'] == 'attached' and record['key'] != key and not batch.restart:
            for child in zotero.children(record['key']):
                if marker(kind) not in child['data'].get('note', ''):
                    continue
                prior_pdf = zotero.attachment_pdf(child['key'])
                if (prior_pdf and hashlib.md5(prior_pdf).hexdigest() == child['data'].get('md5')
                        and valid_translation(prior_pdf, original, kind) and not has_test_translation(prior_pdf)):
                    files[kind] = stage(kind, prior_pdf)
                    del prior_pdf
                    break
                del prior_pdf
            if kind in files:
                continue
        for path in cache_paths(kind):
            if not path.is_file() or path.is_symlink():
                continue
            data = read_regular(path)
            stamp = path.with_suffix('.sha256')
            intact = (stamp.is_file() and stamp.stat().st_size == 64
                      and stamp.read_bytes() == cache_checksum(path, data))
            if valid_translation(data, original, kind) and not has_test_translation(data):
                if not stamp.exists() and control_directory:
                    title = zotero.get_item(key)['data']['title']
                    intact = confirm_pdf(data, {'title': '请核对旧版缓存的译文 · ' + title})
                if intact:
                    files[kind] = StagedOutput(path, cache_checksum(path, data))
                    del data
                    break
            del data
            with suppress(OSError):
                path.unlink(missing_ok=True)
                stamp.unlink(missing_ok=True)
    required = [kind for kind in missing if kind not in files]
    if required:
        outputs = (translation or translate)(original, 'both' if len(required) > 1 else required[0], status)
        if set(outputs) != set(required):
            raise TranslationFailure('译文类型或数量与任务不符。')
        for kind, data in outputs.items():
            files[kind] = data if isinstance(data, StagedOutput) else stage(kind, data)
        if isinstance(outputs, TranslationOutputs):
            outputs.release()
    if not missing:
        status('已有相同译文，直接复用。')
    for kind in missing:
        status(f'正在把{titles[kind]}挂回 Zotero…', phase='attach_translation')
        if paper:
            verify_item(paper, zotero.get_item(key))
        zotero.attach(key, titles[kind], titles[kind] + '.pdf', files[kind].read(), marker(kind))
        remove_cached(kind)
        if ledger:
            ledger.save(kind, key, 'attached')
    if missing:
        emit('translation_checkpoint', checkpoint=None)


def confirm_link(paper, row, original):
    if not control_directory:
        return 'skip'
    token = str(uuid4())
    preview = control_directory / (token + '.pdf')
    info = row['data']
    try:
        if original:
            private_write(preview, original)
        emit('confirm_pdf', token=token, title=paper['title'], doi=paper.get('doi', ''),
             allowNew=not paper.get('_saved'), existingItem=' · '.join(str(v) for v in (info.get('title'), info.get('DOI'),
                                    info.get('date'), row['key']) if v), hasPreview=bool(original))
        return wait_for_reply(token, 900)
    finally:
        preview.unlink(missing_ok=True)


def import_paper(job, zotero=None, translation=None, diagnostic=DIAGNOSTIC, openalex_key=''):
    paper = job['paper']
    if paper.get('withdrawn'):
        raise ValueError(WITHDRAWN)
    if review_record(paper):
        raise ValueError(REVIEW_ONLY)
    if not job.get('originalSaved'):
        verify_arxiv_status(paper)
    if not paper.get('title', '').strip():
        raise ValueError('请确认论文标题。')
    paper = dict(paper)
    paper.pop('_receipt', None)
    if (paper.get('edition') == 'published' and not paper.get('publication_type')
            and not paper.get('venue_source') and paper.get('source') in ('OpenAlex', 'Crossref')
            and not job.get('zoteroKey')):
        raise ValueError('旧版任务缺少发表类型，请重新检索并确认论文版本后入库。')
    mode = job.get('mode', 'dual')
    if mode not in ('none', 'dual', 'mono', 'both'):
        raise ValueError('未知的翻译输出类型。')
    collection = job.get('collection', '')
    status('正在检查 Zotero 连接、分类和已有条目…', phase='prepare')
    if zotero is None:
        zotero = Zotero(status, root=job.get('zoteroURL', DEFAULT_ENDPOINT))
    if job.get('serverID') and job['serverID'] != zotero.server_id:
        raise ValueError('这条任务来自另一个 Zotero 文库。请编辑任务并重新选择分类。')
    if not zotero.has_collection(collection):
        raise ValueError('目标分类不可用，请刷新 Zotero 分类。')
    if 'publicationAlternatives' in job and paper.get('edition') == 'published' and paper.get('doi'):
        paper['pinned'] = True
        paper['alternatives'] = job['publicationAlternatives']
    existing = None
    original = None
    if job.get('localPDF') and not job.get('originalSaved'):
        status('正在校验本地 PDF 和原文指纹…', phase='download')
        original = acquire_pdf(paper, job['localPDF'], confirm=confirm_pdf,
                               found=lambda url, label: emit('pdf_source', url=url, label=job.get('localLabel') or label))
    key = job.get('zoteroKey', '')
    force_new = False
    if key:
        if not re.fullmatch(r'[A-Z0-9]{8}', key):
            raise ValueError('已保存的 Zotero 条目键无效。请重新编辑任务。')
        try:
            existing = zotero.get_item(key)
            if item_identity(paper, existing['data']) == 'weak':
                if original is None and job.get('originalSaved'):
                    original = zotero.original_pdf(key, paper, confirm_pdf)
                indexed = original and lookup_original(STATE, zotero, dict(paper), original)
                if (indexed and indexed['key'] == key) or (
                        original and not job.get('originalSaved') and zotero.has_original(key, original)):
                    paper['_receipt'] = receipt(existing)
                else:
                    paper['_saved'] = bool(job.get('originalSaved') or job.get('requireExistingItem'))
                    choice = confirm_link(paper, existing, original)
                    if choice == 'confirm':
                        paper['_receipt'] = receipt(existing)
                    elif choice == 'new' and not job.get('originalSaved'):
                        existing = None
                        force_new = True
                    else:
                        raise ValueError('无法确认原条目，已跳过写入。请核对题录和附件。')
            if existing:
                verify_item(paper, existing)
        except urllib.error.HTTPError as error:
            if error.code != 404:
                raise
    if not existing and not force_new:
        if original is not None:
            existing = lookup_original(STATE, zotero, paper, original)
        if not existing:
            existing = zotero.find_paper(paper, original)
    if job.get('requireExistingItem') and (not existing or (key and existing['key'] != key)):
        raise ValueError('无法确认上次写入的 Zotero 条目，已停止自动新建。请核对文库后重试。')
    if existing and original is None:
        original = zotero.original_pdf(existing['key'], paper, confirm_pdf)
    missing = None
    if original is None:
        if institution_provider(paper) == 'ieee' and not job.get('localPDF'):
            emit('ieee_direct_issue', detail=None)

        def update_metadata(entry):
            if paper.get('pinned'):
                return
            for name in ('title', 'authors', 'doi', 'year'):
                if entry[name]:
                    paper[name] = entry[name]
            if entry['venue_source'] or (entry['venue'] and not paper.get('venue_source')):
                paper.update(venue=entry['venue'], venue_source=entry['venue_source'])

        status('正在寻找原文 PDF…', phase='download')
        try:
            original = acquire_pdf(paper, job.get('localPDF', ''), token=openalex_key,
                                   status=lambda text, progress=None: status(text, progress=progress),
                                   found=lambda url, label: emit('pdf_source', url=url, label=job.get('localLabel') or label),
                                   direct_issue=lambda detail: emit('ieee_direct_issue', detail=detail),
                                   publisher_record=update_metadata, confirm=confirm_pdf)
        except PDFProblem as problem:
            if problem.reason == 'local_file':
                raise
            missing = problem
    pending_review = paper.get('source') == 'OpenReview' and not paper.get('venue_source')
    if original is not None and not pending_review and not paper.get('pinned') and paper.get('publication_type') not in ('preprint', 'dataset', 'bookSection', 'journalArticle'):
        pdf_venue, pdf_year = venue_from_pdf(original, paper['title'])
        if pdf_venue and pdf_year:
            paper.update(venue=pdf_venue, year=pdf_year, venue_source='PDF 首页会议标识')
    tag = publication_tag(paper)
    venue, year = conference_label(paper.get('venue', ''), paper.get('year', '')) if tag else ('', paper.get('year', ''))
    status('正在核对目标分类与条目…', phase='validate_collection')
    if not zotero.confirm_collection(collection):
        raise ValueError('下载期间目标分类已变化，请刷新 Zotero 分类。')
    if existing:
        existing = zotero.get_item(existing['key'])
        verify_item(paper, existing)
    # From this acknowledged boundary onward a lost reply could mask a successful write.
    status('正在保存 Zotero 条目、分类和会议标签…', phase='file')
    try:
        key = zotero.file_paper(paper, existing, collection, tag, venue, year)
    except urllib.error.HTTPError as error:
        if not existing and error.code >= 500:
            raise UnconfirmedCreation('Zotero 未确认创建结果，请核对文库后恢复。') from error
        raise
    except (OSError, ValueError) as error:
        if existing:
            raise
        raise UnconfirmedCreation('创建条目时连接中断或回执异常，恢复时仅核对已有条目。') from error
    emit('filed', key=key, tag=tag, access='verified' if getattr(zotero, 'verified_write', False) else None)
    if not existing:
        paper['_receipt'] = receipt(zotero.get_item(key))
    if missing:
        emit('complete', outcome='missing' if missing.waiting else 'failed',
             phase='download', reason=missing.reason, url=missing.url or paper['url'],
             message='题录已入库。' + str(missing))
        return
    try:
        status('正在挂载原文 PDF…', phase='attach_original')
        verify_item(paper, zotero.get_item(key))
        zotero.attach(key, ORIGINAL_TITLE, ORIGINAL_TITLE + '.pdf', original, source_marker(paper))
        if not paper.get('doi') and not paper.get('arxiv'):
            with suppress(OSError):
                private_write(file_index(STATE, zotero.server_id, original), key.encode())
        emit('original_saved', access='verified' if getattr(zotero, 'verified_write', False) else None)
    except BrokenPipeError:
        raise
    except (AuthorizationDenied, LibraryChanged):
        raise
    except (ValueError, RuntimeError, OSError) as error:
        detail = (error_message(error) if isinstance(error, urllib.error.HTTPError) or not isinstance(error, OSError)
                  else '请检查 Zotero 本地存储。')
        raise RuntimeError('条目和标签已保存，但原文附件未挂载。' + detail) from error
    if mode == 'none':
        message = '原文、分类和会议标签已保存。' if tag else '原文和分类已保存。此论文的会议信息待核实。'
        emit('complete', outcome='done', message=message)
        return
    try:
        # Only queued jobs with durable checkpoints can prove a pre-submission failure.
        reviewing = job.get('translation') or job.get('needsTranslationReview') or job.get('restartTranslation')
        fresh = isinstance(translation, BatchTranslation) and not reviewing
        status('正在准备 PDF2zh 翻译…', phase='prepare_translation' if fresh else 'translate')
        translate_and_attach(zotero, key, original, mode, translation, paper)
    except BrokenPipeError:
        raise
    except (AuthorizationDenied, LibraryChanged):
        raise
    except (ValueError, RuntimeError, OSError) as error:
        if isinstance(error, TranslationFailure) and diagnostic.is_file():
            emit('diagnostic', path=str(diagnostic))
        detail = (error_message(error) if isinstance(error, urllib.error.HTTPError) or not isinstance(error, OSError)
                  else '请检查 PDF2zh 服务及 Zotero 连接。')
        raise RuntimeError('原文已入库，译文处理未完成。' + detail) from error
    message = '原文、译文和会议标签均已保存。' if tag else '原文和译文已保存。此论文的会议信息待核实。'
    emit('complete', outcome='done', message=message)


def error_message(error):
    if isinstance(error, urllib.error.HTTPError):
        if error.code == 412:
            return 'Zotero 条目或附件版本冲突（HTTP 412），请刷新文库并核对已有内容。'
        if error.code == 428:
            return 'Zotero 缺少必要请求头（HTTP 428），请刷新连接并检查文库标识。'
        if error.code in (401, 403):
            return f'Zotero 拒绝访问（HTTP {error.code}）。请检查本地写入授权。'
        return f'Zotero 返回 HTTP {error.code}。请检查 Zotero 连接后重试。'
    if isinstance(error, urllib.error.URLError):
        return '连接 Zotero 本地接口失败。请确认 Zotero 正在运行。'
    if isinstance(error, KeyError):
        return '接口没有返回预期的字段。'
    return str(error)


def report_error(error):
    reason = error.reason if isinstance(error, PDFProblem) else 'network' if isinstance(error, OSError) else ''
    if isinstance(error, urllib.error.HTTPError) and error.code in (401, 403, 412, 428):
        reason = ''
    if isinstance(error, urllib.error.URLError) and current_job.get() is None and current_phase.get() == 'search':
        emit('error', reason='network', message='检索来源连接失败，请检查网络或更换来源。')
        return
    metadata = {'access': 'denied'} if isinstance(error, AuthorizationDenied) else {}
    if isinstance(error, UnconfirmedCreation):
        metadata['requireExistingItem'] = True
    emit('error', phase=current_phase.get(), reason=reason, message=error_message(error), **metadata)


def run_batch(jobs, pause_path=None, root=DEFAULT_ENDPOINT, openalex_key='', translation_install=SERVER, update=None):
    zotero = None
    with TranslationSession(install=translation_install, update=update) as session:
        for job in jobs:
            if pause_path is not None and pause_path.exists():
                emit('batch_paused')
                return
            job_id = str(job['jobID'])
            token = current_job.set(job_id)
            phase = current_phase.set('prepare')
            try:
                diagnostic = STATE / '任务诊断' / (hashlib.sha256(job_id.encode()).hexdigest() + '.txt')
                emit('started', message='正在准备入库…', phase='prepare')
                if job['paper'].get('withdrawn'):
                    raise ValueError(WITHDRAWN)
                if review_record(job['paper']):
                    raise ValueError(REVIEW_ONLY)
                if zotero is None:
                    zotero = Zotero(status, root=root)
                translate_job = BatchTranslation(session, job, diagnostic, STATE, emit)
                zotero.begin_item()
                import_paper(job, zotero, translate_job, diagnostic, openalex_key)
            except LibraryChanged as error:
                report_error(error)
                paused = current_job.set(None)
                try:
                    emit('batch_paused', message=str(error), access='changed')
                finally:
                    current_job.reset(paused)
                return
            except BrokenPipeError:
                raise
            except (OSError, ValueError, RuntimeError, KeyError) as error:
                if zotero is not None:
                    zotero.invalidate_collections()
                report_error(error)
            except KeyboardInterrupt:
                emit('cancelled', message='任务已中断，已保存的内容可以在 Zotero 中查看。')
                raise
            finally:
                current_job.reset(token)
                current_phase.reset(phase)
    emit('batch_complete')


def terminate(*_):
    raise KeyboardInterrupt


def main():
    signal.signal(signal.SIGTERM, terminate)
    global control_directory
    job = json.load(sys.stdin)
    if job.get('protocolVersion', PROTOCOL_VERSION) != PROTOCOL_VERSION:
        raise ValueError('不支持的应用通信协议版本，请检查安装包。')
    control_directory = Path(job['controlDirectory']) if job.get('controlDirectory') else None
    directory = job.get('pdf2zhDirectory', str(SERVER))
    translation_install = Path(directory).expanduser() if directory else None
    response = job.get('pdf2zhUpdateResponse')
    update = UpdatePrompt(Path(response), lambda current, remote: emit(
        'pdf2zh_update_available', currentVersion=current, latestVersion=remote)) if response else None
    if job['action'] in ('collections', 'check_zotero'):
        zotero = Zotero(root=job.get('zoteroURL', DEFAULT_ENDPOINT), allow_read_only=True)
        rows = zotero.collections()
        if job['action'] == 'collections':
            emit('collections', rows=rows, serverID=zotero.server_id, access=zotero.access())
        else:
            emit('zotero_connection', count=len(rows), access=zotero.access())
    elif job['action'] == 'library_status':
        from library_status import probe
        db = Zotero(root=job['zoteroURL'], allow_read_only=True)
        emit('library_status', serverID=db.server_id, rows=probe(db, job['serverID'], job['papers']))
    elif job['action'] == 'check_pdf2zh':
        ready, message = check_environment(translation_install)
        emit('pdf2zh_environment', ready=ready, message=message, warning='dependencies' if '警告 ·' in message else None)
    elif job['action'] == 'lookup':
        current_phase.set('search')
        warnings = []
        rows = lookup(job.get('query', ''), job.get('venue', ''), job.get('year', ''),
                      job.get('source', 'crossref'), job.get('openalexKey', ''), warnings.append,
                      partial=lambda items, label, done, total: emit('paper_preview', rows=items,
                              message=f'{label} 已返回 · {done}/{total} 个来源'))
        emit('papers', rows=[{**paper, 'conference_tag': publication_tag(paper)} for paper in rows],
             warning=' '.join(warnings))
    elif job['action'] == 'import':
        with TranslationSession(install=translation_install, update=update) as session:
            import_paper(job, translation=session.translate, openalex_key=job.get('openalexKey', ''))
    elif job['action'] == 'batch':
        run_batch(job['jobs'], Path(job['pausePath']) if job.get('pausePath') else None,
                  root=job.get('zoteroURL', DEFAULT_ENDPOINT), openalex_key=job.get('openalexKey', ''),
                  translation_install=translation_install, update=update)
    else:
        raise ValueError('未知任务。')


if __name__ == '__main__':
    try:
        main()
    except BrokenPipeError:
        sys.exit(1)
    except (OSError, ValueError, RuntimeError, KeyError) as error:
        report_error(error)
        sys.exit(1)
    except KeyboardInterrupt:
        emit('cancelled', message='任务已取消。已保存的条目可以在 Zotero 中查看。')
        sys.exit(1)
