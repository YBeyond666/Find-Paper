"""Best-effort candidate hints. Never authorize, write, fetch files or decide imports."""
import re
import time
from urllib.parse import urlencode

from literature.records import arxiv_id, clean_doi
from zotero_local import DUAL_TITLE, ORIGINAL_TITLE, LibraryChanged, item_identity, source_marker


def _page(db, suffix, deadline, **params):
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        raise TimeoutError()
    rows, headers = db.request(db.path(suffix + '?' + urlencode(dict(params, limit=100))),
                               timeout=min(remaining, 2))
    if not isinstance(rows, list) or len(rows) >= 100 or int(headers.get('Total-Results', 0)) > len(rows):
        raise ValueError('incomplete result')
    return rows


def _one(db, paper, deadline):
    doi = clean_doi(paper.get('doi'))
    query = doi or paper.get('arxiv') or paper.get('title')
    if not query or len(query) > 512:
        return dict(state='unknown')
    rows = _page(db, '/items/top', deadline, q=query, qmode='everything')
    exact, uncertain = {}, False
    for row in rows:
        data = row['data']
        match = item_identity(paper, data)
        if match == 'id':
            if doi and not (data.get('DOI') or re.search(r'(?im)^DOI:\s*\S+', data.get('extra') or '')):
                uncertain = True
                continue
            exact[row['key']] = data
        elif match in ('title', 'weak'):
            uncertain = True
    if len(exact) != 1:
        return dict(state='review' if uncertain or exact else 'unmatched')
    key, item = next(iter(exact.items()))
    if not re.fullmatch('[A-Z0-9]{8}', key):
        return dict(state='unknown')
    attachments = []
    for row in _page(db, '/items/' + key + '/children', deadline):
        info = row['data']
        if (info.get('itemType') == 'attachment' and not info.get('deleted')
                and info.get('parentItem') == key and info.get('contentType') == 'application/pdf'
                and (info.get('md5') or info.get('mtime'))):
            attachments.append(info)
    originals = [a for a in attachments if a.get('title') in ('PDF', '原文 PDF', ORIGINAL_TITLE)]
    marker = source_marker(paper)
    ref = (paper.get('revision') or paper.get('arxiv') or '').lower()
    if marker:
        if not any(marker in (a.get('note') or '') for a in originals):
            return dict(state='review')
    elif re.search(r'v\d+$', ref):
        ids = {arxiv_id(item.get(k) or '').lower() for k in ('url', 'archiveID', 'DOI')}
        if {i for i in ids if re.search(r'v\d+$', i)} != {ref}:
            return dict(state='review')
    titles = {a.get('title') for a in attachments}
    if not originals:
        state = 'metadata'
    elif DUAL_TITLE in titles:
        state = 'dual'
    elif '中文译文（单语）' in titles:
        state = 'mono'
    else:
        state = 'original'
    return dict(state=state, key=key)


def probe(db, server_id, papers, budget=6):
    if not server_id or db.server_id != server_id:
        raise LibraryChanged('文库已切换。')
    if not isinstance(papers, list) or len(papers) > 20:
        raise ValueError('invalid probe size')
    deadline = time.monotonic() + budget
    hints = []
    for paper in papers:
        try:
            hints.append(_one(db, paper, deadline))
        except LibraryChanged:
            raise
        except (OSError, RuntimeError, ValueError, KeyError, TypeError, AttributeError):
            hints.append(dict(state='unknown'))
            if time.monotonic() >= deadline:
                break
    return hints + [dict(state='unknown') for _ in range(len(papers) - len(hints))]
