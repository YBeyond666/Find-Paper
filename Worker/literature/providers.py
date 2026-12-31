"""Metadata adapters. No queue state or attachment writes."""

import json
import re
import unicodedata
import urllib.parse
import xml.etree.ElementTree as ET

from .records import CANDIDATE_LIMIT, VENUES, arxiv_id, clean_doi, conference_label, looks_like_conference, normalized_title, publication_tag, record, venue_from_metadata
from .policy import WITHDRAWN, host_of
from .editions import arxiv_link
from . import transport
from .websites import from_page


def crossref_item(data):
    title = next(iter(data.get('title') or []), '')
    event = data.get('event') or {}
    venue_name = event.get('name') or next(iter(data.get('container-title') or []), '')
    is_conference = bool(event.get('name')) or data.get('type') == 'proceedings-article' or looks_like_conference(venue_name)
    venue, venue_year = venue_from_metadata(venue_name) if is_conference else ('', '')
    year = venue_year
    if not year:
        for date in (event.get('start'), data.get('published'), data.get('issued')):
            parts = (date or {}).get('date-parts') or []
            candidate = str(parts[0][0]) if parts and parts[0] else ''
            if re.fullmatch(r'(?:19|20)\d{2}', candidate):
                year = candidate
                break
    authors = [
        ' '.join(filter(None, (author.get('given'), author.get('family')))) or author.get('name', '')
        for author in data.get('author', [])
    ]
    item = record(title, authors=[a for a in authors if a], venue=venue or venue_name, year=year,
                  doi=clean_doi(data.get('DOI')), url=(data.get('resource') or {}).get('primary', {}).get('URL') or data.get('URL', ''),
                  venue_source='Crossref 发表记录' if venue else '', source='Crossref',
                  pdfs=[link.get('URL') for link in data.get('link', []) if link.get('content-type') == 'application/pdf'])

    raw, subtype = data.get('type') or '', data.get('subtype') or ''
    kind = {'proceedings-article': 'conferencePaper', 'journal-article': 'journalArticle',
            'book-chapter': 'bookSection', 'dataset': 'dataset', 'preprint': 'preprint'}.get(raw)
    if subtype == 'preprint':
        kind = 'preprint'
    elif raw == 'posted-content':
        kind = 'document'
    elif is_conference and kind in (None, 'journalArticle'):
        kind = 'conferencePaper'
    return typed_record(item, kind, raw, subtype)


def typed_record(item, kind, raw, subtype=''):
    item.update(publication_type=kind or 'document', source_type=raw, source_subtype=subtype)
    if kind != 'conferencePaper':
        item['venue_source'] = ''
    return item


def crossref(query=None, doi=None):
    url = 'https://api.crossref.org/works'
    if doi:
        url += '/' + urllib.parse.quote(doi, safe='/')
    else:
        url += '?' + urllib.parse.urlencode({'rows': CANDIDATE_LIMIT + 5, 'query.bibliographic': query})
    message = json.loads(transport.fetch(url)[0])['message']
    return [crossref_item(message)] if doi else [crossref_item(row) for row in message.get('items', [])]


def openalex_item(row):
    primary = row.get('primary_location') or {}
    source = primary.get('source') or {}
    name = source.get('display_name') or ''
    is_conference = source.get('type') == 'conference' or row.get('type') == 'proceedings-article' or looks_like_conference(name)
    venue, venue_year = venue_from_metadata(name) if is_conference else (name, '')
    doi = clean_doi(row.get('doi'))
    locations = [row.get('best_oa_location'), primary, *(row.get('locations') or [])]
    pdfs = [loc.get('pdf_url') for loc in locations if loc and loc.get('is_oa')]
    for loc in locations:
        if loc and loc.get('is_oa') and (identifier := arxiv_id(loc.get('landing_page_url') if host_of(loc.get('landing_page_url')) == 'arxiv.org' else '')):
            pdfs.append('https://arxiv.org/pdf/' + identifier)
    item = record(row.get('display_name') or row.get('title') or '',
                  authors=[(a.get('author') or {}).get('display_name') for a in row.get('authorships', [])
                           if (a.get('author') or {}).get('display_name')],
                  venue=venue, year=venue_year or str(row.get('publication_year') or ''), doi=doi,
                  url=primary.get('landing_page_url') or row.get('doi') or row.get('id') or '',
                  pdfs=pdfs, venue_source='OpenAlex 发表记录' if is_conference and venue else '', source='OpenAlex')
    item['open_locations'] = [loc for loc in locations if loc and loc.get('is_oa')]
    raw = row.get('type') or ''
    kind = {'preprint': 'preprint', 'dataset': 'dataset', 'book-chapter': 'bookSection'}.get(raw)
    if not kind and is_conference:
        kind = 'conferencePaper'
    if not kind and source.get('type') == 'journal' and raw in ('article', 'journal-article', 'review'):
        kind = 'journalArticle'
    return typed_record(item, kind, raw)


def openalex(query=None, doi=None, token=''):
    base = 'https://api.openalex.org/works'
    fields = 'id,doi,display_name,type,publication_year,authorships,primary_location,best_oa_location,locations'
    if doi:
        url = base + '/https://doi.org/' + urllib.parse.quote(doi, safe='/') + '?' + urllib.parse.urlencode({'select': fields})
    else:
        url = base + '?' + urllib.parse.urlencode({'search': query, 'per_page': CANDIDATE_LIMIT + 5, 'select': fields})
    data = json.loads(transport.fetch(url, timeout=10, token=token)[0])
    return [openalex_item(data)] if doi else [openalex_item(row) for row in data.get('results', [])]


def dblp(query=None, doi=None):
    # The DBLP Knowledge Graph is a public structured alternative to its web search.
    if doi:
        urls = dict.fromkeys(urllib.parse.quote(d, safe='/') for d in (doi, doi.upper()))
        identifiers = ' '.join(f'<https://doi.org/{d}>' for d in urls)
        match = f'VALUES ?id {{ {identifiers} }} ?p dblp:doi ?id .'
        fallback = ''
    else:
        words = list(dict.fromkeys(re.findall(r'[^\W_]+', unicodedata.normalize('NFKC', query))))
        if not words:
            return []
        keywords = [w for w in words if len(w) > 2 and w.lower() not in {'the', 'and', 'for', 'with', 'from'}]
        prefix = words[0][:3]
        variants = dict.fromkeys((prefix, prefix.capitalize(), prefix.lower(), prefix.upper()))
        branches = [f'{{ ?p dblp:title ?title . FILTER(REGEX(?title, "^{variant}")) }}' for variant in variants]
        terms = '.*'.join((keywords or words)[:8])
        keyword_filter = f'FILTER(REGEX(?title, {json.dumps(terms, ensure_ascii=False)}, "i"))'
        match = '{ ' + ' UNION '.join(branches) + ' } ' + keyword_filter
        fallback = keyword_filter

    def request(constraint):
        statement = f"""
            PREFIX dblp: <https://dblp.org/rdf/schema#>
            SELECT ?p ?title ?year ?venue ?page ?doi ?ordinal ?author WHERE {{
              {{ SELECT DISTINCT ?p ?title ?year WHERE {{
                ?p dblp:title ?title; dblp:yearOfPublication ?year .
                {constraint}
              }} LIMIT {CANDIDATE_LIMIT + 5} }}
              OPTIONAL {{ ?p dblp:publishedInStream/dblp:primaryStreamTitle ?venue }}
              OPTIONAL {{ ?p dblp:primaryDocumentPage ?page }}
              OPTIONAL {{ ?p dblp:doi ?doi }}
              OPTIONAL {{
                ?p dblp:hasSignature ?signature .
                ?signature dblp:signatureDblpName ?author; dblp:signatureOrdinal ?ordinal .
              }}
            }} LIMIT 800
        """
        url = 'https://sparql.dblp.org/sparql?' + urllib.parse.urlencode({'query': statement})
        data = json.loads(transport.fetch(url, timeout=14, accept='application/sparql-results+json')[0])
        return data['results']['bindings']

    bindings = request(match)
    if not bindings and fallback:
        bindings = request(fallback)
    items = {}
    for binding in bindings:
        row = {key: field['value'] for key, field in binding.items()}
        key = row['p']
        conference = '/rec/conf/' in key
        slug = key.split('/rec/conf/', 1)[-1].split('/')[0] if conference else ''
        venue, _ = venue_from_metadata(row.get('venue') or slug.upper())
        published = row.get('page') or key
        identifier = clean_doi(row.get('doi') or published)
        preprint = arxiv_id(identifier) if identifier.startswith('10.48550/arxiv.') else ''
        paper, authors = items.setdefault(key, (record(
            row['title'], venue=venue, year=row['year'], doi=identifier, arxiv=preprint, url=published,
            pdfs=[published] if urllib.parse.urlsplit(published).path.endswith('.pdf') else [],
            venue_source='DBLP 会议记录' if conference and venue else '', source='DBLP'), {}))
        if conference:
            paper['publication_type'] = 'conferencePaper'
        elif '/rec/journals/' in key and '/rec/journals/corr/' not in key:
            paper['publication_type'] = 'journalArticle'
        if row.get('author') and row.get('ordinal', '').isdigit():
            authors[int(row['ordinal'])] = re.sub(r' \d{4}$', '', row['author'])
    for paper, authors in items.values():
        paper['authors'] = [authors[index] for index in sorted(authors)]
    return [paper for paper, _ in items.values() if not doi or doi == paper['doi']]


def withdrawn_entry(entry):
    comment = entry.findtext('{http://arxiv.org/schemas/atom}comment', '')
    return bool(re.search(r'(?i)(?:^\s*withdrawn\b|\b(?:is|been|was)\s+withdrawn\b|\bwithdrawn by the authors?\b)', comment))


def arxiv_search(query, doi=''):
    keywords = re.findall(r'[^\W_]+', query)
    if not keywords and not doi:
        return []
    terms = [word for word in keywords if word.lower() not in ('of', 'a', 'the', 'and', 'with', 'in', 'for', 'is', 'all', 'you', 'to', 'on', 'an')]
    expression = f'doi:"{doi}"' if doi else ' AND '.join('ti:' + word for word in (terms or keywords)[:12])
    if not doi and 4 <= len(keywords) <= 32:
        phrase = ' '.join(keywords)
        expression = f'ti:"{phrase}" OR ({expression})'
    url = 'https://export.arxiv.org/api/query?' + urllib.parse.urlencode(
        {'search_query': expression, 'max_results': CANDIDATE_LIMIT + 5})
    root = ET.fromstring(transport.fetch(url, timeout=10)[0])
    atom = '{http://www.w3.org/2005/Atom}'
    if root.tag != atom + 'feed':
        raise ValueError('Invalid Atom response')
    papers = []
    for entry in root.findall(atom + 'entry'):
        identifier = arxiv_id(entry.findtext(atom + 'id'))
        if not identifier:
            if entry.findtext(atom + 'title') == 'Error':
                raise ValueError('arXiv query failed')
            continue
        base = re.sub(r'v\d+$', '', identifier)
        published = clean_doi(entry.findtext('{http://arxiv.org/schemas/atom}doi'))
        if doi and published != doi:
            continue
        papers.append(dict(record(' '.join(entry.findtext(atom + 'title', '').split()),
                             authors=[a.findtext(atom + 'name', '') for a in entry.findall(atom + 'author')],
                             year=entry.findtext(atom + 'published', '')[:4], arxiv=base,
                             doi=published or '10.48550/arxiv.' + base.lower(),
                             url='https://arxiv.org/abs/' + identifier,
                             pdfs=['https://arxiv.org/pdf/' + identifier], source='arXiv'), published_doi=published, withdrawn=withdrawn_entry(entry)))
    return papers


def openreview(query='', doi='', identifier=''):
    if identifier:
        path = 'notes?' + urllib.parse.urlencode({'id': identifier})
    else:
        path = 'notes/search?' + urllib.parse.urlencode({
            'term': doi or query, 'content': 'all' if doi else 'title', 'source': 'forum',
            'limit': CANDIDATE_LIMIT + 5})
    rows = json.loads(transport.fetch('https://api2.openreview.net/' + path, timeout=10, metadata=True)[0])['notes']
    papers = []
    for note in rows:
        key = note.get('id', '')
        if not re.fullmatch(r'[\w-]+', key) or note.get('forum', key) != key or (identifier and key != identifier):
            continue
        fields = {k: v.get('value') if isinstance(v, dict) else v for k, v in note['content'].items()}
        title = fields.get('title')
        published = clean_doi(fields.get('doi'))
        if not title or (doi and published != doi):
            continue
        raw = fields.get('venue') or ''
        _, year = venue_from_metadata(raw)
        url = 'https://openreview.net/forum?id=' + key
        authors = fields.get('authors') or []
        papers.append(record(title, authors=[a for a in authors if isinstance(a, str) and a != 'Anonymous'],
                             venue=raw, year=year, doi=published, url=url, source='OpenReview'))
    return papers


def from_arxiv(identifier):
    ref = re.sub(r'v\d+$', '', identifier, flags=re.I)
    url = 'https://arxiv.org/abs/' + identifier
    try:
        data = transport.fetch('https://export.arxiv.org/api/query?' + urllib.parse.urlencode({'id_list': identifier}), timeout=8)[0]
        entry = ET.fromstring(data).find('{http://www.w3.org/2005/Atom}entry')
        if entry is not None:
            ns = '{http://www.w3.org/2005/Atom}'
            arxiv_ns = '{http://arxiv.org/schemas/atom}'
            title = ' '.join(entry.findtext(ns + 'title', '').split())
            year = entry.findtext(ns + 'published', '')[:4]
            returned = arxiv_id(entry.findtext(ns + 'id', ''))
            if re.search(r'v\d+$', identifier) and returned.casefold() != identifier.casefold():
                raise RuntimeError('arXiv 返回的版本与指定编号不一致，请核对版本后重试。')
            if title and re.sub(r'v\d+$', '', returned).lower() == ref.lower():
                paper = record(title, authors=[a.findtext(ns + 'name', '') for a in entry.findall(ns + 'author')],
                               year=year, arxiv=ref, doi=f'10.48550/arxiv.{ref.lower()}',
                               url='https://arxiv.org/abs/' + returned, pdfs=['https://arxiv.org/pdf/' + returned], source='arXiv')
                paper['withdrawn'] = withdrawn_entry(entry)
                published_doi = clean_doi(entry.findtext(arxiv_ns + 'doi', ''))
                if published_doi and published_doi != paper['doi']:
                    try:
                        published = crossref(doi=published_doi)[0]
                        if published['doi'] == published_doi and normalized_title(published['title']) == normalized_title(title):
                            paper['related'] = [published]
                    except (OSError, ValueError, IndexError):
                        pass
                journal_ref = entry.findtext(arxiv_ns + 'journal_ref', '')
                if looks_like_conference(journal_ref):
                    venue, published_year = conference_label(journal_ref)
                    if venue in VENUES.values() and published_year:
                        paper.update(venue=venue, year=published_year, venue_source='arXiv 正式发表说明')
                return paper
    except (OSError, ValueError, ET.ParseError):
        pass
    item = from_page(url, fallback=None, strict=True)
    if not item.get('title') or (item.get('arxiv') and item['arxiv'] != ref):
        raise ValueError('无法核对指定 arXiv 版本。')
    item.update(arxiv=ref, doi=f'10.48550/arxiv.{ref.lower()}', url=url, source='arXiv')
    item['pdfs'].insert(0, 'https://arxiv.org/pdf/' + identifier)
    return item


def verify_arxiv_status(paper):
    # Recheck old and unversioned repository records before any Zotero mutation.
    if (paper.get('edition') == 'arxiv' or paper.get('source') == 'arXiv'):
        identifier = arxiv_link(paper.get('url', '')) or paper.get('revision') or paper.get('arxiv')
        if identifier:
            try:
                latest = from_page('https://arxiv.org/abs/' + identifier, strict=True)
            except (OSError, ValueError, transport.PDFProblem) as error:
                raise ValueError('暂时无法核对 arXiv 版本状态，已暂停入库，请稍后重试。') from error
            if latest.get('withdrawn'):
                raise ValueError(WITHDRAWN)
            if not latest.get('has_citation'):
                raise ValueError('arXiv 页面缺少可核对的题录，请稍后重试。')
            actual = arxiv_link(latest.get('url', ''))
            if not actual or (actual.lower() != identifier.lower() and
                              re.sub(r'v\d+$', '', actual.lower()) != identifier.lower()):
                raise ValueError('arXiv 详情页未返回可核对的编号，已停止入库。')
