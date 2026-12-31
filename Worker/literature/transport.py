"""HTTP transport for metadata, landing pages and PDFs."""

import http.client
import io
import ipaddress
import socket
import threading
import time
import urllib.parse
from contextlib import suppress
from contextvars import ContextVar
from functools import wraps
import urllib.error

from .policy import check_source, host_of, institution_site, public_web


_deadline = ContextVar('public_transfer_limit', default=None)


def bounded_acquisition(fn):
    @wraps(fn)
    def run(*args, **kwargs):
        token = _deadline.set(time.monotonic() + 90)
        try:
            return fn(*args, **kwargs)
        finally:
            _deadline.reset(token)
    return run


def remaining(deadline):
    value = deadline - time.monotonic()
    if value <= 0:
        raise TimeoutError('全文下载已超时。')
    return value


def routable(address):
    ip = ipaddress.ip_address(address)
    if ip.version == 6:
        if ip.ipv4_mapped:
            ip = ip.ipv4_mapped
        elif ip.sixtofour or ip.teredo or ip in ipaddress.ip_network('64:ff9b::/96'):
            return False
    return ip.is_global and not (ip.is_multicast or ip.is_reserved or ip.is_loopback
                                or ip.is_link_local or ip.is_unspecified)


def resolve(host, port, deadline):
    # DNS time is part of the same wall-clock budget as redirects and body reads.
    done, answers, errors = threading.Event(), [], []
    def query():
        try:
            answers.extend(socket.getaddrinfo(host, port, type=socket.SOCK_STREAM))
        except (OSError, ValueError) as error:
            errors.append(error)
        finally:
            done.set()
    remaining(deadline)
    threading.Thread(target=query, daemon=True).start()
    if not done.wait(remaining(deadline)):
        raise TimeoutError('域名解析超时。')
    if errors:
        raise errors[0]
    if not answers or not all(routable(addr[0]) for *_, addr in answers):
        raise ValueError('公开下载仅允许公网地址，已停止访问。')
    return answers


def read_body(response, limit, deadline, progress):
    length = response.getheader('Content-Length')
    if length is not None and (not length.isdecimal() or len(length) > 16):
        raise ValueError('文件大小声明异常。')
    total = int(length or 0)
    if total > limit:
        raise ValueError('文件超过此版本的大小上限。')
    buffer = io.BytesIO()
    percent = -10
    while True:
        remaining(deadline)
        chunk = response.read1(min(128 * 1024, limit + 1 - buffer.tell()))
        remaining(deadline)
        if not chunk:
            break
        buffer.write(chunk)
        if buffer.tell() > limit:
            raise ValueError('文件超过此版本的大小上限。')
        if total and progress:
            current = min(100, buffer.tell() * 100 // total)
            if current >= percent + 10 or current == 100:
                progress(current)
                percent = current
    if length is not None and buffer.tell() != total:
        raise ValueError('文件传输不完整。')
    return buffer.getvalue()


def request_once(url, headers, deadline, limit, progress):
    parts = urllib.parse.urlsplit(public_web(url))
    secure = parts.scheme == 'https'
    port = parts.port or (443 if secure else 80)
    answers = resolve(parts.hostname, port, deadline)
    factory = http.client.HTTPSConnection if secure else http.client.HTTPConnection
    connection = factory(parts.hostname, port, timeout=remaining(deadline))
    sockets = []

    def connect(*args, **kwargs):
        # Connect to the vetted sockaddr only. The original name stays on Host, SNI and TLS validation.
        for family, kind, proto, _, address in answers[:8]:
            sock = socket.socket(family, kind, proto)
            try:
                sock.settimeout(min(6, remaining(deadline)))
                sock.connect(address)
                sock.settimeout(remaining(deadline))
                sockets.append(sock)
                return sock
            except OSError:
                sock.close()
        raise OSError('无法连接全文来源。')

    def expire():
        for sock in sockets + [connection.sock]:
            if sock is not None:
                with suppress(OSError):
                    sock.shutdown(socket.SHUT_RDWR)

    connection._create_connection = connect
    timer = threading.Timer(remaining(deadline), expire)
    timer.daemon = True
    timer.start()
    try:
        connection.connect()
        sockets.append(connection.sock)
        remaining(deadline)
        target = urllib.parse.urlunsplit(('', '', parts.path or '/', parts.query, ''))
        connection.request('GET', urllib.parse.quote(target, safe="/?%=:@&+,;~!$()*'-._"), headers=headers)
        with connection.getresponse() as response:
            if response.status in (301, 302, 303, 307, 308) and response.getheader('Location'):
                return None, urllib.parse.urljoin(url, response.getheader('Location'))
            if response.status != 200:
                raise urllib.error.HTTPError(url, response.status, response.reason, response.headers, None)
            return read_body(response, limit, deadline, progress), url
    except http.client.HTTPException as error:
        raise OSError('全文响应不完整。') from error
    finally:
        timer.cancel()
        connection.close()


def fetch(url, limit=4 * 1024 * 1024, timeout=20, *, token='', progress=None, accept='', open_copy=False, metadata=False):
    deadline = time.monotonic() + timeout
    deadline = min(deadline, _deadline.get() or deadline)
    headers = {'User-Agent': 'PaperInbox/1.0 (macOS research paper organizer)',
               'Accept': accept or 'application/pdf, text/html, application/json, application/atom+xml, */*'}
    seen = set()
    for hop in range(6):
        check_source(url, metadata=metadata and not hop)
        public_web(url)
        if open_copy and institution_site(url) == 'ieee':
            raise PDFProblem('access', '开放全文链接跳转回 IEEE 出版页。')
        if url in seen:
            raise ValueError('下载地址循环跳转。')
        seen.add(url)
        if not hop and token and url.startswith('https://api.openalex.org/'):
            headers['Authorization'] = 'Bearer ' + token
        data, target = request_once(url, headers.copy(), deadline, limit, progress)
        if data is not None:
            return data, target
        headers.pop('Authorization', None)
        if url.lower().startswith('https:') and not target.lower().startswith('https:'):
            raise ValueError('已阻止不安全的下载跳转。')
        url = target
    raise ValueError('下载地址超过 5 次跳转。')


class PDFProblem(RuntimeError):
    def __init__(self, reason, message, *, waiting=False, url=''):
        super().__init__(message)
        self.reason = reason
        self.waiting = waiting
        self.url = url


def pdf_request_problem(url, error):
    if isinstance(error, urllib.error.HTTPError):
        url = error.geturl() or url
        domain = host_of(url) or '全文来源'
        if error.code in (401, 403):
            return PDFProblem('access', f'{domain} 拒绝直接访问（HTTP {error.code}）。可在浏览器核对权限并补传 PDF。', waiting=True, url=url)
        if error.code == 429:
            return PDFProblem('rate_limit', f'{domain} 暂时限流（HTTP 429），请稍后重试。')
        if error.code in (404, 410):
            return PDFProblem('unavailable', f'{domain} 的全文链接已失效（HTTP {error.code}）。', waiting=True, url=url)
        return PDFProblem('network', f'{domain} 返回 HTTP {error.code}。', url=url)
    if isinstance(error, ValueError):
        return PDFProblem('invalid_pdf', str(error))
    return PDFProblem('network', f'连接 {host_of(url) or "全文来源"} 失败或超时，请检查网络后重试。')
