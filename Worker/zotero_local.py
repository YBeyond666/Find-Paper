import hashlib
import json
import re
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from pathlib import Path

from local_storage import STATE, private_write
from literature.records import MAX_PDF, arxiv_id, clean_doi, normalized_title
from literature.validation import is_pdf, pdf_identity


ORIGINAL_TITLE = '原文PDF'
DUAL_TITLE = '中英对照PDF'
DEFAULT_ENDPOINT = 'http://127.0.0.1:23119'


def file_index(state, server, data):
    library = hashlib.sha256(server.encode()).hexdigest()
    return state / '原文索引' / library / hashlib.sha256(data).hexdigest()


def lookup_original(state, zotero, paper, data):
    # A local index is a hint, never authorization to write to an arbitrary key.
    path = file_index(state, zotero.server_id, data)
    if not path.is_file() or path.stat().st_size != 8:
        return None
    key = path.read_text()
    if not re.fullmatch(r'[A-Z0-9]{8}', key):
        return None
    try:
        row = zotero.get_item(key)
    except urllib.error.HTTPError as error:
        if error.code == 404:
            return None
        raise
    if not zotero.has_original(key, data):
        return None
    if not any(paper.get(k) for k in ('doi', 'arxiv', 'year', 'authors', 'url')):
        paper['title'] = row['data'].get('title') or paper['title']
    if item_identity(paper, row['data']) == 'conflict':
        return None
    paper['_receipt'] = receipt(row)
    return row


def source_marker(paper):
    if not paper or not paper.get('pinned'):
        return ''
    fields = ('doi', 'arxiv', 'edition', 'revision', 'source', 'url', 'pdfs')
    identity = json.dumps([paper.get(key) for key in fields], ensure_ascii=False)
    return 'source-' + hashlib.sha256(identity.encode()).hexdigest()


def item_identity(paper, source):
    if source.get('itemType') in (None, 'attachment', 'annotation', 'note') or source.get('deleted'):
        return 'conflict'
    extra = re.search(r'(?im)^DOI:\s*(\S+)', source.get('extra') or '')
    expected = clean_doi(paper.get('doi'))
    actual = clean_doi(source.get('DOI') or (extra[1] if extra else ''))
    if expected and actual and expected != actual:
        return 'conflict'
    ref = paper.get('revision') or paper.get('arxiv') or ''
    values = ' '.join(str(source.get(field) or '') for field in ('url', 'archiveID', 'DOI'))
    identifier = arxiv_id(values) if 'arxiv' in values.lower() else ''
    if ref and identifier and re.sub(r'v\d+$', '', ref.lower()) != re.sub(r'v\d+$', '', identifier.lower()):
        return 'conflict'
    if paper.get('edition') == 'arxiv' and actual and not actual.startswith('10.48550/arxiv.'):
        return 'conflict'
    if paper.get('edition') == 'preprint' and source.get('itemType') != 'preprint':
        return 'conflict'
    if paper.get('edition') == 'published' and source.get('itemType') == 'preprint':
        return 'conflict'
    if expected and actual or ref and identifier:
        return 'id'
    if not paper.get('title') or normalized_title(source.get('title', '')) != normalized_title(paper['title']):
        return 'conflict'
    year = re.search(r'\b(?:19|20)\d{2}\b', source.get('date') or '')
    if year and paper.get('year') and year[0] != paper['year']:
        return 'conflict'
    creators = [row for row in source.get('creators', []) if row.get('creatorType', 'author') == 'author']
    if creators and paper.get('authors'):
        creator = creators[0]
        first, last = creator.get('firstName', ''), creator.get('lastName', '')
        names = [creator.get('name', ''), first + last, last + first]
        if normalized_title(paper['authors'][0]) not in {normalized_title(x) for x in names}:
            return 'conflict'
        if year and paper.get('year'):
            return 'title'
    if paper.get('url') and paper.get('url') == source.get('url'):
        return 'title'
    return 'weak'


def receipt(row):
    # Ignore collection/tag edits, but invalidate approval after bibliographic changes.
    return (row['key'], *(row['data'].get(k) for k in
                          ('title', 'DOI', 'archiveID', 'date', 'itemType', 'url', 'creators')))


def verify_item(paper, row):
    identity = item_identity(paper, row['data'])
    approved = paper.get('_receipt')
    if identity == 'conflict' or (identity == 'weak' and approved != receipt(row)):
        info = row['data']
        raise ValueError('已保存的 Zotero 条目与任务不一致，已停止写入。当前条目为 '
                         + str(info.get('title') or row['key'])[:120] + ' ' + str(info.get('DOI') or '')[:100]
                         + '。请核对条目后重试，或移除任务再重新检索。')


def zotero_endpoint(value):
    invalid = '请输入本机 Zotero 地址，例如 http://127.0.0.1:23119。'
    try:
        url = urllib.parse.urlsplit(value.strip())
        port = 23119 if url.port is None else url.port
    except ValueError as exc:
        raise ValueError(invalid) from exc
    if (url.scheme != 'http' or url.hostname not in ('127.0.0.1', 'localhost', '::1')
            or url.username is not None or url.password is not None or url.query or url.fragment
            or url.path not in ('', '/', '/api', '/api/') or not 1 <= port <= 65535):
        raise ValueError(invalid)
    host = '[::1]' if url.hostname == '::1' else '127.0.0.1'
    return f'http://{host}:{port}'


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


class UnconfirmedCreation(RuntimeError):
    """A POST may have succeeded even though its key was not returned."""


class AuthorizationDenied(RuntimeError):
    """Do not leave a previous successful authorization visible after rejection."""


class LibraryChanged(RuntimeError):
    """The job must not continue on a newly selected library."""


class Zotero:
    def __init__(self, status=lambda text: None, root=DEFAULT_ENDPOINT, *, allow_read_only=False):
        self.root = zotero_endpoint(root)
        self.status = status
        self.opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())
        try:
            _, response = self.request('/api/')
        except urllib.error.HTTPError as exc:
            if exc.code == 403:
                raise RuntimeError('请在 Zotero「设置 → 高级」允许此计算机上的其他应用与 Zotero 通信。') from exc
            raise
        except urllib.error.URLError as exc:
            raise RuntimeError(f'无法连接 Zotero（{self.root}）。请确认 Zotero 已打开，地址和端口正确。') from exc
        if response.get('Zotero-API-Version') != '3':
            raise RuntimeError('无法确认 Zotero 本地 API v3，请核对版本和端口。')
        self.server_id = (response.get('Zotero-Server-ID') or '').strip()
        self.verified_write = False
        if not self.server_id and allow_read_only:
            self.key = ''
            return
        if not self.server_id:
            raise RuntimeError('需要 Zotero 10 或以上的本地 API。')
        self.key_path = STATE / ('zotero-' + hashlib.sha256(self.server_id.encode()).hexdigest()[:24] + '.key')
        self.key = self.key_path.read_text().strip() if self.key_path.is_file() else ''

    def access(self):
        if not self.server_id:
            return 'readonly'
        if getattr(self, 'verified_write', False):
            return 'verified'
        return 'cached' if self.key else 'pending'

    def request(self, path, *, data=None, form=None, raw=None, method=None, headers=None, timeout=15):
        all_headers = {'Zotero-API-Version': '3', **(headers or {})}
        identity = getattr(self, 'server_id', '')
        if identity and path != '/api/':
            all_headers['Zotero-Server-ID'] = identity
        body = raw
        if data is not None:
            all_headers['Content-Type'] = 'application/json'
            body = json.dumps(data).encode()
        if form is not None:
            all_headers['Content-Type'] = 'application/x-www-form-urlencoded'
            body = urllib.parse.urlencode(form).encode()
        req = urllib.request.Request(self.root + path, data=body, headers=all_headers, method=method)
        try:
            response = self.opener.open(req, timeout=timeout)
        except urllib.error.HTTPError as exc:
            if exc.code == 428:
                raise RuntimeError('Zotero 缺少必要请求头（HTTP 428），请刷新连接并检查 API 版本与文库标识。') from exc
            if exc.code == 412 and path != '/api/':
                try:
                    _, info = self.request('/api/')
                except (OSError, RuntimeError, ValueError) as error:
                    raise LibraryChanged('HTTP 412 后无法重新确认文库，已暂停队列。') from error
                if not identity or info.get('Zotero-Server-ID') != identity or info.get('Zotero-API-Version') != '3':
                    raise LibraryChanged('Zotero 文库或接口已切换（HTTP 412），请刷新并核对目标库。') from exc
            raise
        with response:
            returned = response.headers.get('Zotero-Server-ID')
            if path != '/api/' and ((returned and returned != identity)
                                     or response.headers.get('Zotero-API-Version', '3') != '3'):
                raise LibraryChanged('Zotero 文库或接口已变化，请刷新后核对分类。')
            limit = 16 * 1024 * 1024
            result = response.read(limit + 1)
            if len(result) > limit:
                raise RuntimeError('Zotero 返回数据超过 16 MB。')
            return (json.loads(result) if result and response.headers.get_content_type() == 'application/json'
                    else result), response.headers

    def authorize(self):
        if not self.server_id:
            raise RuntimeError('当前 Zotero 仅支持读取，无法请求写入授权。')
        self.status('等待 Zotero 写入授权。请在 Zotero 弹窗中选择允许。')
        try:
            result, _ = self.request('/api/local/authorize', data={'appName': 'Find Paper'},
                                     headers={'Zotero-Server-ID': self.server_id}, timeout=150)
        except urllib.error.HTTPError as exc:
            if exc.code == 403:
                raise AuthorizationDenied('Zotero 未授予写入权限。') from exc
            raise
        self.key = result['key']
        if result.get('remember'):
            private_write(self.key_path, self.key.encode())

    def write(self, path, **kwargs):
        self.begin_item()
        if not self.key:
            self.authorize()
        headers = kwargs.pop('headers', {})
        for attempt in range(2):
            try:
                auth_headers = {**headers, 'Zotero-Server-ID': self.server_id, 'Zotero-API-Key': self.key}
                result = self.request(path, headers=auth_headers, **kwargs)[0]
                self.verified_write = True
                return result
            except urllib.error.HTTPError as exc:
                self.invalidate_collections()
                if exc.code in (401, 403):
                    self.verified_write = False
                    self.key = ''
                    self.key_path.unlink(missing_ok=True)
                    if attempt or exc.code == 403:
                        raise AuthorizationDenied('Zotero 写入授权失效或被拒绝。') from exc
                if exc.code != 401:
                    raise
                self.authorize()

    @staticmethod
    def path(suffix):
        return '/api/users/0' + suffix

    def begin_item(self):
        # Only cache read-only results within one job, before the next mutation.
        self._children = {}
        self._file_urls = {}

    def invalidate_collections(self):
        self._classification = None

    def has_collection(self, key):
        snapshot = getattr(self, '_classification', None)
        if (not snapshot or snapshot[0] != self.server_id or time.monotonic() >= snapshot[1]
                or key not in snapshot[2]):
            identifiers = {row['id'] for row in self.collections()}
            self._classification = self.server_id, time.monotonic() + 30, identifiers
        return key in self._classification[2]

    def confirm_collection(self, key):
        """Recheck just the destination after download, bypassing the batch snapshot."""
        try:
            row, _ = self.request(self.path('/collections/' + urllib.parse.quote(key, safe='')))
        except urllib.error.HTTPError as error:
            if error.code not in (404, 405, 501):
                raise
            # Some local API implementations expose only the collection list.
            # Never fall back to the pre-download snapshot.
            self.invalidate_collections()
            return self.has_collection(key)
        if not isinstance(row, dict) or row.get('key') != key:
            self.invalidate_collections()
            raise ValueError('未能核对 Zotero 目标分类，请刷新后重试。')
        return True

    def collections(self):
        items = self.list_pages('/collections')
        names = {row['key']: row['data'] for row in items}

        def full_name(key):
            pieces = []
            seen = set()
            while key in names and key not in seen:
                seen.add(key)
                pieces.append(names[key]['name'])
                key = names[key].get('parentCollection')
            return ' / '.join(reversed(pieces))

        return sorted(({'id': key, 'name': full_name(key)} for key in names), key=lambda row: row['name'])

    def list_pages(self, endpoint, query=None):
        output = []
        start = 0
        seen = set()
        deadline = time.monotonic() + 60
        while True:
            if start >= 50000 or time.monotonic() >= deadline:
                raise RuntimeError('Zotero 返回条目过多或响应超时，请缩小检索范围。')
            parameters = {'limit': 100, 'start': start, **(query or {})}
            rows, _ = self.request(self.path(endpoint + '?' + urllib.parse.urlencode(parameters)))
            if not isinstance(rows, list) or len(rows) > 100:
                raise RuntimeError('Zotero 分页格式异常。')
            keys = {row.get('key') for row in rows}
            if None in keys or seen.intersection(keys) or len(keys) != len(rows):
                raise RuntimeError('Zotero 分页重复或缺少条目键，请刷新后重试。')
            seen.update(keys)
            output.extend(rows)
            if len(rows) < 100:
                return output
            start += len(rows)

    def get_item(self, key):
        return self.request(self.path('/items/' + key))[0]

    def children(self, key):
        cache = getattr(self, '_children', None)
        if cache is None:
            return self.list_pages('/items/' + key + '/children')
        if key not in cache:
            cache[key] = self.list_pages('/items/' + key + '/children')
        return cache[key]

    def attachment_pdf(self, key):
        try:
            cache = getattr(self, '_file_urls', None)
            link = cache.get(key) if cache is not None else None
            if not link:
                link, _ = self.request(self.path('/items/' + key + '/file/view/url'))
                if cache is not None:
                    cache[key] = link
            if isinstance(link, bytes):
                link = link.decode().strip()
            url = urllib.parse.urlsplit(link)
            if url.scheme == 'file' and url.netloc in ('', 'localhost'):
                source = Path(urllib.parse.unquote(url.path))
                if source.is_file() and source.stat().st_size <= MAX_PDF:
                    data = source.read_bytes()
                    if is_pdf(data):
                        return data
        except urllib.error.HTTPError as exc:
            if exc.code != 404:
                raise
        except (OSError, ValueError, TypeError):
            pass
        return None

    def original_pdf(self, key, paper=None, confirm=None):
        original_titles = ('PDF', '原文 PDF', ORIGINAL_TITLE)
        pdfs = [row for row in self.children(key) if row['data'].get('contentType') == 'application/pdf']
        pdfs.sort(key=lambda row: row['data'].get('title', '') not in original_titles)
        for child in pdfs:
            info = child['data']
            marker = source_marker(paper)
            if marker and marker not in info.get('note', ''):
                continue
            label = ' '.join((info.get('title', ''), info.get('filename', '')))
            if (info.get('title') not in original_titles
                    and re.search(r'[-_.](?:mono|dual|translated)(?:[-_. ]|$)|译文|翻译|中英对照', label, re.I)):
                continue
            data = self.attachment_pdf(child['key'])
            if data is not None:
                identity = pdf_identity(data, paper) if paper else 'match'
                if identity == 'match' or (identity == 'unknown' and confirm and confirm(data, paper)):
                    return data
        return None

    def has_original(self, key, data):
        digest = hashlib.md5(data).hexdigest()
        for child in self.children(key):
            item = child['data']
            if (item.get('title') in ('PDF', '原文 PDF', ORIGINAL_TITLE)
                    and item.get('md5') in (None, digest)
                    and self.attachment_pdf(child['key']) == data):
                return True
        return False

    def find_paper(self, paper, original=None):
        queries = [paper['title'], paper['doi'], paper['arxiv']]
        candidates = {}
        for query in filter(None, dict.fromkeys(queries)):
            for row in self.list_pages('/items/top', {'q': query, 'qmode': 'everything'}):
                if row['data'].get('itemType') not in ('attachment', 'note', 'annotation'):
                    candidates[row['key']] = row
        title_matches = []
        for row in candidates.values():
            identity = item_identity(paper, row['data'])
            if identity == 'id':
                return row
            if identity in ('title', 'weak') and original is not None and self.has_original(row['key'], original):
                paper['_receipt'] = receipt(row)
                return row
            if identity == 'title':
                title_matches.append(row)
        if len(title_matches) > 1:
            raise RuntimeError('Zotero 里有多个同名条目。请用 DOI 或 arXiv 链接重新定位。')
        return title_matches[0] if title_matches else None

    def create(self, data):
        result = self.write(self.path('/items'), data=[data], headers={'Zotero-Write-Token': uuid.uuid4().hex})
        if result.get('failed'):
            details = next(iter(result['failed'].values()))
            raise RuntimeError('Zotero 无法创建条目。' + str(details.get('message', '')))
        record = (result.get('successful') or {}).get('0') or {}
        key = record.get('key') or (result.get('success') or {}).get('0')
        if not isinstance(key, str) or not re.fullmatch('[A-Z0-9]{8}', key):
            raise UnconfirmedCreation('Zotero 未返回有效条目键，请核对文库后恢复。')
        return key

    def file_paper(self, paper, existing, collection, tag, venue, year):
        if not existing:
            creators = []
            for name in paper['authors']:
                first, space, last = name.rpartition(' ')
                creator = {'creatorType': 'author'}
                creator.update({'firstName': first, 'lastName': last} if space else {'name': name})
                creators.append(creator)
            data = {'title': paper['title'], 'creators': creators, 'date': year, 'url': paper['url'],
                    'collections': [collection], 'tags': [{'tag': tag}] if tag else []}
            kind = paper.get('publication_type')
            if kind == 'preprint' or paper.get('edition') == 'preprint':
                data.update(itemType='preprint', DOI=paper['doi'])
            elif tag or kind == 'conferencePaper':
                data.update(itemType='conferencePaper', conferenceName=venue or paper.get('venue', ''), DOI=paper['doi'])
            elif paper['arxiv']:
                data.update(itemType='preprint', repository='arXiv', archiveID='arXiv:' + paper['arxiv'], DOI=paper['doi'])
            elif kind in ('bookSection', 'dataset'):
                data.update(itemType=kind)
                if paper['doi']:
                    data['extra'] = 'DOI: ' + paper['doi']
            elif kind == 'journalArticle':
                data.update(itemType='journalArticle', DOI=paper['doi'])
                if paper.get('venue'):
                    data['publicationTitle'] = paper['venue']
            else:
                data.update(itemType='document')
                if paper['doi']:
                    data['extra'] = 'DOI: ' + paper['doi']
            return self.create(data)
        key = existing['key']
        for attempt in range(3):
            verify_item(paper, existing)
            data = existing['data']
            collections = list(data.get('collections') or [])
            tags = list(data.get('tags') or [])
            if collection in collections and (not tag or any(row['tag'] == tag for row in tags)):
                return key
            if collection not in collections:
                collections.append(collection)
            if tag and all(row['tag'] != tag for row in tags):
                tags.append({'tag': tag})
            try:
                self.write(self.path('/items/' + key), method='PATCH', data={'collections': collections, 'tags': tags},
                           headers={'If-Unmodified-Since-Version': str(existing['version'])})
                return key
            except urllib.error.HTTPError as exc:
                if exc.code != 412 or attempt == 2:
                    raise
                existing = self.get_item(key)

    def rename_attachment(self, row, title):
        if row['data'].get('title') != title:
            self.write(self.path('/items/' + row['key']), method='PATCH', data={'title': title},
                       headers={'If-Unmodified-Since-Version': str(row['version'])})

    def attach(self, parent, title, filename, data, marker=''):
        digest = hashlib.md5(data).hexdigest()
        unfinished = None
        for row in self.children(parent):
            item = row['data']
            if item.get('itemType') != 'attachment':
                continue
            details = item.get('note', '')
            original_alias = title == ORIGINAL_TITLE and item.get('title') == '原文 PDF'
            matching = marker in details if marker else item.get('title') == title or original_alias
            if ((matching or not marker or marker.startswith('source-')) and item.get('md5') == digest
                    and self.attachment_pdf(row['key']) == data):
                if ('PaperInbox:' in details and not matching and title == ORIGINAL_TITLE
                        and re.fullmatch('source-[a-f0-9]{64}', marker)):
                    # Same bytes, independently verified via another location. Retain both receipts.
                    self.write(self.path('/items/' + row['key']), method='PATCH',
                               data={'title': title, 'note': details + f'<p>PaperInbox: {marker}</p>'},
                               headers={'If-Unmodified-Since-Version': str(row['version'])})
                elif 'PaperInbox:' in details:
                    self.rename_attachment(row, title)
                return row['key']
            if matching and not item.get('md5') and 'PaperInbox:' in details:
                unfinished = row['key']
        key = unfinished or self.create({'itemType': 'attachment', 'parentItem': parent, 'title': title,
                                         'linkMode': 'imported_file', 'contentType': 'application/pdf',
                                         'filename': filename, 'note': f'<p>PaperInbox: {marker or digest}</p>'})
        if unfinished:
            self.rename_attachment(self.get_item(key), title)
        endpoint = self.path(f'/items/{key}/file')
        match = {'If-None-Match': '*'}
        authorization = self.write(endpoint, form={'md5': digest, 'filename': filename,
                                                   'filesize': len(data), 'mtime': int(time.time() * 1000)}, headers=match)
        if not authorization.get('exists'):
            target = urllib.parse.urlsplit(urllib.parse.urljoin(self.root, authorization['url']))
            trusted = urllib.parse.urlsplit(self.root)
            if (target.scheme != 'http' or target.hostname not in ('127.0.0.1', 'localhost', '::1')
                    or target.port != trusted.port or not target.path.startswith('/api/local/uploads/')):
                raise RuntimeError('Zotero 返回了非本机上传地址。')
            payload = authorization.get('prefix', '').encode() + data + authorization.get('suffix', '').encode()
            self.request(target.path + ('?' + target.query if target.query else ''), raw=payload,
                         headers={'Content-Type': authorization.get('contentType', 'application/octet-stream')}, timeout=40)
            self.write(endpoint, form={'upload': authorization['uploadKey']}, headers=match)
        return key
