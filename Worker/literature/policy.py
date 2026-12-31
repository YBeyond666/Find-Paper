"""Source boundaries shared by discovery and full-text acquisition."""

import re
import urllib.parse

from .records import clean_doi


WITHDRAWN = '来源已标记撤回，已停止下载和入库。请核对独立出版记录。'
REVIEW_ONLY = 'OpenReview 仅供查看题录，不下载或入库。请从其他来源重新检索。'


def review_url(url):
    host = (urllib.parse.urlsplit(url or '').hostname or '').rstrip('.').lower()
    return host == 'openreview.net' or host.endswith('.openreview.net')


def review_record(paper):
    # Includes legacy v1.17 merged records, even when the old PDF points elsewhere.
    return (review_url(paper.get('url')) or
            any('openreview' in str(paper.get(field, '')).casefold()
                for field in ('source', 'venue_source')))


def check_source(url, *, metadata=False):
    if not review_url(url):
        return
    parts = urllib.parse.urlsplit(url)
    if (metadata and parts.scheme == 'https' and parts.netloc == 'api2.openreview.net'
            and parts.path in ('/notes', '/notes/search')):
        return
    raise ValueError(REVIEW_ONLY)


def public_web(url):
    parts = urllib.parse.urlsplit(url)
    if (len(url) > 8192 or '\\' in url or any(ord(c) < 32 or ord(c) == 127 for c in url)
            or parts.scheme not in ('https', 'http') or not parts.hostname or parts.username is not None
            or '%' in parts.netloc or not parts.netloc.isascii()
            or parts.port not in (None, 443 if parts.scheme == 'https' else 80)
            or parts.hostname.rstrip('.').endswith(('.local', '.localhost', '.internal'))
            or parts.hostname.rstrip('.') == 'localhost'):
        raise ValueError('请输入公开论文网页、PDF 链接、DOI 或 arXiv 链接。')
    return url


def host_of(url):
    return urllib.parse.urlsplit(url or '').hostname or ''


def institution_site(url):
    host = host_of(url)
    if host == 'cnki.net' or host.endswith('.cnki.net'):
        return 'cnki'
    if host == 'ieeexplore.ieee.org':
        return 'ieee'
    return ''


def institution_provider(item):
    if item.get('edition') in ('preprint', 'submitted', 'accepted', 'repository', 'arxiv'):
        return ''
    if item.get('source') == '中国知网' or '/j.cnki.' in item.get('doi', ''):
        return 'cnki'
    if item.get('doi', '').startswith('10.1109/'):
        return 'ieee'
    return institution_site(item.get('url'))


def acm_link_doi(url):
    if host_of(url) != 'dl.acm.org':
        return ''
    path = urllib.parse.unquote(urllib.parse.urlsplit(url).path)
    match = re.fullmatch(r'/doi/(?:(?:abs|full|pdf|epdf)/)?(10\.1145/[^/?#\s]+)/?', path, flags=re.I)
    return clean_doi(match[1]) if match else ''
