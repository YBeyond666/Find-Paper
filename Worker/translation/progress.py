"""Translate PDF2zh engine observations into UI progress."""

import http.client
import json
import re
import time
import urllib.parse
import urllib.error
from contextlib import closing
from .diagnostics import FailedTranslationJob
from .client import request, task_events


TRANSLATION_LIMIT = 3600
ANSI = re.compile(r'\x1b\[[0-?]*[ -/]*[@-~]')
RICH_BAR = r'[━─╸╺█▏▎▍▌▋▊▉]+'
ENGINE_TOTAL = re.compile(rf'^\s*translate\s+{RICH_BAR}\s+(\d+)/100\b', re.I)
ENGINE_STAGE = re.compile(
    rf'^\s*([a-z][a-z /-]{{1,55}})\s+\((\d+)/(\d+)\)\s+{RICH_BAR}\s+(\d+)/(\d+)\b', re.I
)


def engine_frame(lines):
    """Read the same whole-document and stage counters that BabelDOC prints."""
    total = None
    stage = ''
    for raw in lines:
        if not isinstance(raw, str):
            continue
        for line in ANSI.sub('', raw).splitlines():
            overall = ENGINE_TOTAL.match(line)
            if overall and 0 <= int(overall[1]) <= 100:
                total = int(overall[1])
                stage = ''
                continue
            match = ENGINE_STAGE.match(line)
            if total is not None and match:
                name, part, parts, completed, count = match.groups()
                if int(completed) <= int(count):
                    stage = f'{name} · {completed}/{count}'
                    if int(parts) > 1:
                        stage += f' · 第 {part}/{parts} 部分'
    return total, stage


def structured_engine_progress(directory, task_id):
    if directory is None or not re.fullmatch(r'[A-Za-z0-9_-]{1,80}', task_id):
        return None, ''
    try:
        observed = json.loads((directory / f'{task_id}.json').read_bytes())
        percent = observed['overall_progress']
        if not 0 <= percent <= 100:
            return None, ''
        stage = str(observed.get('stage') or '')[:64]
        current, count = observed.get('stage_current'), observed.get('stage_total')
        if type(current) is int and type(count) is int and 0 <= current <= count:
            stage += f' · {current}/{count}'
        part, total_parts = observed.get('part_index'), observed.get('total_parts')
        if type(part) is int and type(total_parts) is int and 0 < part <= total_parts and total_parts > 1:
            stage += f' · 第 {part}/{total_parts} 部分'
        return int(percent), stage
    except (OSError, ValueError, TypeError, KeyError):
        return None, ''


def finish_job(port, task_id, status, *, engine_directory=None):
    deadline = time.monotonic() + TRANSLATION_LIMIT
    previous = None
    last_frame = None
    observed_at = time.monotonic()
    has_task_log = True
    missing_since = None

    def handle(tasks):
        nonlocal previous, last_frame, observed_at, has_task_log, missing_since
        job = next((item for item in tasks if item.get('taskId') == task_id), None)
        if job is None:
            history = request(port, '/api/history', timeout=4).get('history', [])
            job = next((item for item in history if item.get('taskId') == task_id), None)
        if job is None:
            now = time.monotonic()
            if missing_since is None:
                missing_since = now
                status('正在核对 PDF2zh 任务与历史记录…')
            if now - missing_since >= 45:
                raise RuntimeError('服务和历史中暂未找到原任务。请检查历史后恢复，重新提交可能产生费用。')
            return None
        missing_since = None
        state = job.get('status')
        result = job.get('result') or {}
        if state in ('完成', 'success') or result.get('status') == 'success':
            return {**job, **result, 'status': 'success'}
        if job.get('finished') or state in ('失败', 'failed', 'error'):
            raise FailedTranslationJob(' '.join(str(item) for item in (
                job.get('error'), result.get('code'), result.get('category'),
                result.get('message'), job.get('message')
            ) if item) or 'PDF2zh 没有返回已完成的译文。')
        value = job.get('progress')
        if isinstance(value, str) and value.isdecimal():
            value = int(value)
        percent = int(value) if type(value) in (int, float) and 0 <= value <= 100 else None
        detail = ' '.join(str(job.get('message') or '').split())[:100]
        observed, stage = structured_engine_progress(engine_directory, task_id)
        if observed is None and has_task_log and state != 'queued':
            try:
                endpoint = '/api/task/' + urllib.parse.quote(task_id, safe='') + '/log'
                terminal = request(port, endpoint, timeout=0.8, limit=512 * 1024)
                observed, stage = engine_frame(terminal.get('lines', []))
            except urllib.error.HTTPError as error:
                has_task_log = error.code not in (404, 405, 501)
            except (OSError, ValueError, TypeError, AttributeError, http.client.HTTPException, RuntimeError):
                pass
        now = time.monotonic()
        if observed is not None and (observed, stage) != last_frame:
            last_frame, observed_at = (observed, stage), now
        # Logs include old frames. Never carry a missing sample across events.
        if now - observed_at >= 5 and percent is not None:
            observed, stage = None, ''
        if observed == 100:
            message = '翻译引擎已完成，PDF2zh 正在生成译文…'
        elif stage:
            message = f'PDF2zh · {stage}'
        elif count := re.fullmatch(r'translate (\d+/\d+)', detail, re.IGNORECASE):
            message = f'PDF2zh 正在翻译 · {count[1]}'
        else:
            message = f'PDF2zh · {detail}' if detail else 'PDF2zh 正在处理…'
        if observed is not None:
            percent = observed
        if (percent, message) != previous:
            status(message, progress=percent)
            previous = (percent, message)
        return None

    try:
        with closing(task_events(port, deadline)) as events:
            changed = time.monotonic()
            snapshot = None
            for tasks in events:
                now = time.monotonic()
                if now >= deadline:
                    break
                task = next((row for row in tasks if row.get('taskId') == task_id), None)
                if task is None:
                    break
                signature = (task.get('status'), task.get('progress'), task.get('message'))
                if signature != snapshot:
                    changed, snapshot = now, signature
                if result := handle(tasks):
                    return result
                if now - changed >= 5:
                    break
    except (OSError, ValueError, AttributeError, http.client.HTTPException):
        # Older services, or a disconnected stream, still expose task snapshots.
        pass
    consecutive_errors = 0
    while time.monotonic() < deadline:
        try:
            if result := handle(request(port, '/api/tasks', timeout=4).get('tasks', [])):
                return result
        except (OSError, ValueError, AttributeError, http.client.HTTPException):
            consecutive_errors += 1
            if consecutive_errors >= 8:
                raise RuntimeError('PDF2zh 暂时无法连接，原任务可能仍在运行。请恢复任务，避免重复提交。')
            delay = min(8, 0.75 * 2 ** (consecutive_errors - 1), max(0, deadline - time.monotonic()))
            status(f'正在重新连接 PDF2zh（{consecutive_errors}/8），不会重复提交…')
            time.sleep(delay)
            continue
        else:
            consecutive_errors = 0
        time.sleep(0.75)
    raise RuntimeError('PDF2zh 翻译超时，请重试或先用插件检查该 PDF。')
