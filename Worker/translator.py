"""Translation orchestration, task recovery and output ownership."""

import hashlib
import http.client
import io
import re
import urllib.parse
import urllib.error
import uuid
from contextlib import suppress
from pathlib import Path
from literature.records import MAX_PDF
from literature.validation import valid_translation
from translation.diagnostics import DIAGNOSTIC, FailedTranslationJob, TranslationFailure, error_reason, report_failure
from translation.client import PDFBody, request
from translation.staged import read_regular
from translation.progress import finish_job
from translation.service import (SERVER, check_environment, ensure_engine, open_translation_server,
                                 service_port, start_server, stop_child, wait_for_server)


def has_test_translation(data):
    from pypdf import PdfReader
    from pypdf.errors import PdfReadError

    try:
        pages = PdfReader(io.BytesIO(data)).pages
        return any('这是一段供本地验证的翻译' in ''.join(page.extract_text().split()) for page in pages)
    except (PdfReadError, ValueError, LookupError):
        return False


def clean_output(output_dir, stem):
    if output_dir is None:
        return
    try:
        files = list(output_dir.iterdir())
    except OSError:
        return
    for file in files:
        if file.name.startswith((stem + '.', stem + '-', stem + '_')) and file.suffix.lower() == '.pdf':
            try:
                file.unlink(missing_ok=True)
            except OSError:
                pass


def find_previous_task(saved):
    port = saved['port']
    if (not isinstance(port, int) or not 1 <= port <= 65535
            or not re.fullmatch(r'paper-inbox-[0-9a-f]{32}', saved['stem'])
            or not Path(saved['outputDir']).is_absolute()):
        return None
    try:
        health = request(port, '/health', timeout=2)
        if Path(health['outputDir']).resolve() != Path(saved['outputDir']).resolve():
            return None
        for endpoint, field in (('/api/tasks', 'tasks'), ('/api/history', 'history')):
            for job in request(port, endpoint, timeout=4).get(field, []):
                task_id = job.get('taskId')
                if saved['taskId'] and task_id != saved['taskId']:
                    continue
                if job.get('fileName') != saved['stem'] + '.pdf' and not (
                        saved['taskId'] and not job.get('fileName')):
                    continue
                if task_id:
                    return task_id
    except (OSError, ValueError, KeyError, TypeError, http.client.HTTPException):
        return None
    return None


class TranslationOutputs(dict):
    """Keep the server copy until the batch has persisted all local copies."""
    def __init__(self, files, output_dir, stem):
        super().__init__(files)
        self.output_dir = output_dir
        self.stem = stem

    def release(self):
        clean_output(self.output_dir, self.stem)


def translate_on_server(port, data, mode, status, detail, *, output_dir=None, engine_directory=None,
                        checkpoint=None, resume=None):
    stem = resume['stem'] if resume else 'paper-inbox-' + uuid.uuid4().hex
    state = dict(taskId='', port=port, stem=stem, outputDir=resume['outputDir'] if resume else str(output_dir), mode=resume['mode'] if resume else mode,
                 digest=hashlib.sha256(data).hexdigest())

    def record(stage):
        if checkpoint:
            checkpoint({**state, 'state': stage})

    if resume:
        result = {'status': 'accepted', 'taskId': resume['taskId']}
    else:
        status('正在提交 PDF 给 PDF2zh…')
        record('submitting')
        result = submit_translation(port, data, mode, detail, stem)
    if result.get('status') == 'accepted' and result.get('taskId'):
        task_id = result['taskId']
        state['taskId'] = task_id
        record('accepted')
        try:
            result = finish_job(port, task_id, status, engine_directory=engine_directory)
        except FailedTranslationJob:
            record('failed')
            clean_output(output_dir, stem)
            raise
        except KeyboardInterrupt:
            with suppress(Exception):
                request(port, '/api/task/cancel', {'taskId': task_id}, timeout=1)
            raise
        finally:
            if engine_directory is not None and isinstance(task_id, str) and re.fullmatch(r'[A-Za-z0-9_-]{1,80}', task_id):
                with suppress(OSError):
                    (engine_directory / f'{task_id}.json').unlink(missing_ok=True)
    if result.get('status') != 'success':
        if result.get('status') in ('failed', 'error'):
            record('failed')
            clean_output(output_dir, stem)
        raise TranslationFailure(result.get('message') or 'PDF2zh 没有返回已完成的译文。')
    capture = getattr(checkpoint, 'capture', None)
    expected = {'mono', 'dual'} if mode == 'both' else {mode}
    names = {}
    for name in result.get('fileList', []):
        if (not isinstance(name, str) or Path(name).name != name or not name.lower().endswith('.pdf')
                or not name.startswith((stem + '.', stem + '-', stem + '_'))):
            continue
        kind = 'dual' if 'dual' in name.lower() else 'mono' if 'mono' in name.lower() else None
        if kind in expected:
            if kind in names and names[kind] != name:
                raise TranslationFailure('PDF2zh 返回多份同类型译文，无法确认目标文件。')
            names[kind] = name

    outputs = {}
    # Preserve managed files before any blocking acknowledgement or network
    # read. A successfully staged file never needs a second HTTP transfer.
    if capture and engine_directory is not None and output_dir is not None:
        for kind, name in names.items():
            path = output_dir / name
            if path.is_symlink():
                raise TranslationFailure('译文文件类型或大小异常。')
            if path.is_file():
                outputs[kind] = capture(kind, read_regular(path), path)
    record('fetching')
    status('PDF2zh 已完成，正在核对译文…', progress=100)
    for kind, filename in names.items():
        if kind in outputs:
            continue
        pdf = request(port, '/translatedFile/' + urllib.parse.quote(filename), limit=MAX_PDF)
        if capture:
            outputs[kind] = capture(kind, pdf)
        elif valid_translation(pdf, data, kind):
            if has_test_translation(pdf):
                raise TranslationFailure('PDF2zh 返回了旧测试占位文本。请清理旧测试缓存后重试。')
            outputs[kind] = pdf
        del pdf
    if set(outputs) != expected:
        raise TranslationFailure('PDF2zh 返回的单语或双语译文不完整。')
    if checkpoint:
        return TranslationOutputs(outputs, output_dir, stem)
    clean_output(output_dir, stem)
    return outputs


def submit_translation(port, data, mode, detail, stem):
    payload = {
        'fileName': stem + '.pdf',
        'asyncJob': True, 'engine': 'pdf2zh_next', 'next_service': 'deepseek',
        'sourceLang': 'en', 'targetLang': 'zh-CN', 'dualMode': 'LR',
        'mono': mode in ('mono', 'both'), 'dual': mode in ('dual', 'both'),
        'noMono': mode == 'dual', 'noDual': mode == 'mono',
        'llm_api': {'extraData': {k: v for k, v in detail.items()
                                  if k.startswith('deepseek_') and 'api_key' not in k}},
    }
    return request(port, '/translate', PDFBody(payload, data), timeout=90)


class TranslationSession:
    def __init__(self, install=SERVER, update=None):
        self.install = install
        self.update = update
        self.context = None
        self.service = None

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.close()

    def close(self):
        if self.context is not None:
            context, self.context = self.context, None
            self.service = None
            context.__exit__(None, None, None)

    def translate(self, data, mode, status, diagnostic=DIAGNOSTIC, checkpoint=None, resume=None):
        if resume:
            if resume.get('state') not in ('submitting', 'accepted', 'fetching'):
                raise TranslationFailure('上次任务已失败或状态未知。请核对 PDF2zh 历史，再选择「重新翻译」，可能产生费用。')
            status('正在核对上次的 PDF2zh 任务…')
            compatible = resume.get('mode') == mode or (resume.get('mode') == 'both' and mode in ('mono', 'dual'))
            same_input = resume.get('digest') == hashlib.sha256(data).hexdigest() and compatible
            if not same_input:
                raise TranslationFailure('原文或所需译文与上次任务不同。已暂停自动提交，请核对后选择「重新翻译」。')
            task_id = find_previous_task(resume) if same_input else None
            output = self.install / 'translated' if self.install else None
            if not task_id:
                # Only inspect files owned by this request in the configured installation.
                if (resume['state'] == 'fetching' and output and output.is_dir() and not output.is_symlink()
                        and re.fullmatch(r'paper-inbox-[0-9a-f]{32}', resume['stem'])
                        and output.resolve() == Path(resume['outputDir']).resolve()):
                    files = {}
                    for kind in (('mono', 'dual') if mode == 'both' else (mode,)):
                        candidates = [f for f in output.glob(resume['stem'] + '*')
                                      if f.name.startswith(tuple(resume['stem'] + sep for sep in ('.', '-', '_')))
                                      and f.suffix.lower() == '.pdf' and kind in f.name.lower()
                                      and f.is_file() and not f.is_symlink() and f.stat().st_size <= MAX_PDF]
                        if len(candidates) != 1:
                            break
                        pdf = read_regular(candidates[0])
                        capture = getattr(checkpoint, 'capture', None)
                        if capture:
                            files[kind] = capture(kind, pdf)
                        elif valid_translation(pdf, data, kind) and not has_test_translation(pdf):
                            files[kind] = pdf
                        else:
                            break
                        del pdf
                    else:
                        return TranslationOutputs(files, output, resume['stem'])
                raise TranslationFailure('无法确认上次翻译结果，已停止自动提交。请检查 PDF2zh 历史，重新翻译可能产生费用。')
            return translate_on_server(resume['port'], data, mode, status, {}, checkpoint=checkpoint,
                                       output_dir=output if output and output.resolve() == Path(resume['outputDir']).resolve() else None,
                                       resume={**resume, 'taskId': task_id})
        if self.service is not None:
            process = self.service[4]
            if process is not None and process.poll() is not None:
                self.close()
        reuse = self.service is not None
        if self.service is None:
            context = open_translation_server(self.install, status, diagnostic, self.update)
            self.service = context.__enter__()
            self.context = context
        port, detail, launch_mode, log_path, _ = self.service
        start = log_path.stat().st_size if log_path else 0
        try:
            output_dir = (log_path.parent if log_path else self.install) / 'translated'
            if reuse:
                ensure_engine(port, output_dir)
            engine_directory = log_path.parent / 'engine-progress' if log_path else None
            return translate_on_server(port, data, mode, status, detail, output_dir=output_dir,
                                       engine_directory=engine_directory, checkpoint=checkpoint)
        except BrokenPipeError:
            raise
        except (OSError, ValueError, RuntimeError) as error:
            failure = report_failure(error, launch_mode, detail.get('deepseek_model', ''), log_path, diagnostic, start)
            if isinstance(error, urllib.error.URLError) and not isinstance(error, urllib.error.HTTPError):
                self.close()
            raise failure from error


def translate(data, mode, status, install=SERVER):
    with TranslationSession(install) as session:
        return session.translate(data, mode, status)
