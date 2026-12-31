"""Loopback requests and bounded event streaming."""

import base64
import json
import time
import urllib.request


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        raise RuntimeError('已阻止 PDF2zh 服务跳转，请检查本机端口。')


LOCAL_OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())
SSE_LIMIT = 4 * 1024 * 1024


class PDFBody:
    """A fixed-length JSON request. Multiples of three avoid mid-stream padding."""
    chunk = 3 * 65536

    def __init__(self, fields, pdf):
        if 'fileContent' in fields:
            raise ValueError('重复的 PDF 字段。')
        prefix = json.dumps(fields, separators=(',', ':')).encode()[:-1]
        self.start = prefix + (b',' if fields else b'') + b'"fileContent":"'
        self.end = b'"}'
        self.pdf = memoryview(pdf)
        self.length = len(self.start) + 4 * ((len(self.pdf) + 2) // 3) + len(self.end)

    def __iter__(self):
        yield self.start
        for offset in range(0, len(self.pdf), self.chunk):
            yield base64.b64encode(self.pdf[offset:offset + self.chunk])
        yield self.end


def request(port, endpoint, data=None, header=None, timeout=12, limit=4 * 1024 * 1024):
    headers = {'Accept': 'application/json', **(header or {})}
    if isinstance(data, PDFBody):
        payload = data
        headers['Content-Length'] = str(data.length)
    else:
        payload = json.dumps(data).encode() if data is not None else None
    if payload is not None:
        headers['Content-Type'] = 'application/json'
    req = urllib.request.Request(f'http://127.0.0.1:{port}{endpoint}', data=payload, headers=headers)
    with LOCAL_OPENER.open(req, timeout=timeout) as response:
        body = response.read(limit + 1)
        if len(body) > limit:
            raise RuntimeError('PDF2zh 返回的文件超过大小上限。')
        return json.loads(body) if response.headers.get_content_type() == 'application/json' else body


def task_events(port, deadline):
    req = urllib.request.Request(f'http://127.0.0.1:{port}/events', headers={'Accept': 'text/event-stream'})
    with LOCAL_OPENER.open(req, timeout=4) as response:
        if response.headers.get_content_type() != 'text/event-stream':
            return
        pending = b''
        # Comments and unrelated notifications are not task snapshots.
        idle = time.monotonic() + 5
        while time.monotonic() < min(deadline, idle):
            chunk = response.read1(8192)
            if not chunk:
                break
            lines = (pending + chunk).split(b'\n')
            pending = lines.pop()
            if len(pending) > SSE_LIMIT:
                raise ValueError('PDF2zh event exceeds the size limit')
            for line in lines:
                if line.startswith(b'data:'):
                    event = json.loads(line[5:])
                    if event.get('type') == 'tasks':
                        idle = time.monotonic() + 5
                        yield event.get('data', [])
