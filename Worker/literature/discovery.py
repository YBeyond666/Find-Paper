"""Query routing, parallel search, ranking and deduplication."""

import re
import urllib.error
import urllib.parse
import xml.etree.ElementTree as ET
from concurrent.futures import ThreadPoolExecutor, as_completed
from difflib import SequenceMatcher

from .records import ARXIV, CANDIDATE_LIMIT, arxiv_id, clean_doi, conference_label, normalized_title
from .policy import REVIEW_ONLY, acm_link_doi, host_of, institution_site, public_web, review_url
from .transport import PDFProblem, pdf_request_problem
from .websites import from_page
from . import providers, editions


SEARCH_SOURCES = {'crossref': 'Crossref', 'openalex': 'OpenAlex', 'dblp': 'DBLP', 'arxiv': 'arXiv', 'openreview': 'OpenReview'}


def ranking(item, title, venue_hint, year_hint):
    found = normalized_title(item['title'])
    requested = normalized_title(title)
    similarity = SequenceMatcher(None, requested, found).ratio()
    actual_venue = normalized_title(conference_label(item.get('venue', ''))[0])
    hinted_venue = normalized_title(conference_label(venue_hint)[0])
    venue_similarity = SequenceMatcher(None, hinted_venue, actual_venue).ratio() if hinted_venue and actual_venue else 0
    normalized_year = ''.join(c for c in year_hint if c.isdecimal())
    actual_year = item.get('year', '')
    year_score = 0
    if normalized_year and actual_year:
        if actual_year == normalized_year or (len(normalized_year) >= 2 and (actual_year.startswith(normalized_year) or actual_year.endswith(normalized_year))):
            year_score = 0.03
        elif len(normalized_year) == 4 and actual_year.isdecimal() and abs(int(normalized_year) - int(actual_year)) == 1:
            year_score = 0.01
    return found == requested, similarity + venue_similarity * 0.06 + year_score


def search_problem(source, error):
    name = SEARCH_SOURCES[source]
    if isinstance(error, urllib.error.HTTPError):
        if error.code in (401, 403):
            return f'{name} 拒绝访问（HTTP {error.code}），请检查接口权限。'
        if error.code == 429:
            return f'{name} 请求限流，请稍后再试。'
        return f'{name} 接口返回 HTTP {error.code}。'
    if isinstance(error, OSError):
        return f'{name} 连接失败或超时，请检查网络。'
    return f'{name} 返回的题录格式无法读取。'


def results(items, source, query, venue, year):
    if source == 'openreview':
        rows = list({item['url']: item for item in items}.values())
    else:
        rows = editions.groups(items)
    _, hint = conference_label(venue, year)
    rows.sort(key=lambda item: (*ranking(item, query, venue, hint), bool(item['venue_source'])), reverse=True)
    return rows[:CANDIDATE_LIMIT]


def direct_arxiv(identifier):
    raw = providers.from_arxiv(identifier)
    rows = editions.groups([raw])
    if rows and rows[0].get('versions'):
        choices = rows[0]['versions']
        # A direct arXiv link always starts on the requested preprint.
        rows[0] = dict(next(v for v in choices if v['edition'] == 'arxiv'), versions=choices)
    return rows


def lookup(query, venue, year, source='crossref', openalex_key='', warn=None, partial=None):
    query = query.strip()
    if not query:
        raise ValueError('请输入论文标题或链接。')
    is_url = query.startswith(('http://', 'https://'))
    hostname = urllib.parse.urlsplit(query).hostname if is_url else ''
    if source not in ('auto', *SEARCH_SOURCES):
        raise ValueError('请在浏览器使用该搜索来源。')
    if is_url:
        public_web(query)
    if is_url and review_url(query):
        parts = urllib.parse.urlsplit(query)
        key = urllib.parse.parse_qs(parts.query).get('id', [''])[0]
        if parts.path not in ('/forum', '/pdf') or not re.fullmatch(r'[\w-]+', key):
            raise ValueError(REVIEW_ONLY)
        return providers.openreview(identifier=key)
    identifier = arxiv_id(re.sub(r'\.pdf(?=$|[?#])', '', query)) if (ARXIV.fullmatch(query) or hostname in ('arxiv.org', 'www.arxiv.org', 'export.arxiv.org')
                                     or re.match(r'^arxiv:', query, re.I)) else ''
    if identifier:
        return direct_arxiv(identifier)
    doi = clean_doi(query) if hostname in ('doi.org', 'dx.doi.org') or query.startswith('10.') else acm_link_doi(query)
    if doi:
        if doi.startswith('10.48550/arxiv.'):
            return direct_arxiv(doi.split('arxiv.', 1)[1])
    elif is_url:
        if institution_site(query) == 'ieee':
            try:
                item = from_page(query, strict=True)
            except (OSError, ValueError, PDFProblem) as error:
                problem = error if isinstance(error, PDFProblem) else pdf_request_problem(query, error)
                raise ValueError(f'IEEE 网页题录不可用。{problem}可输入论文 DOI 或标题，从公开索引查询题录。') from error
            if not item['doi'] and not item['authors'] and not item.get('source'):
                raise ValueError('IEEE 页面未提供可核验的题录。请输入论文 DOI 或标题。')
        else:
            item = from_page(query)
        item['source'] = item.get('source') or '论文网页'
        if item['doi'] and not item['authors']:
            try:
                refined = providers.crossref(doi=item['doi'])[0]
                if normalized_title(refined['title']) == normalized_title(item['title']):
                    return editions.groups([item, refined])
            except (OSError, ValueError):
                pass
        return editions.groups([item])

    def run(name):
        provider = {'crossref': providers.crossref, 'openalex': providers.openalex, 'dblp': providers.dblp,
                    'arxiv': providers.arxiv_search, 'openreview': providers.openreview}[name]
        options = {'token': openalex_key} if name == 'openalex' else {}
        try:
            return provider(query=query, doi=doi, **options), ''
        except urllib.error.HTTPError as error:
            if doi and error.code == 404:
                return [], ''
            return [], search_problem(name, error)
        except (OSError, ValueError, TypeError, KeyError, AttributeError, ET.ParseError) as error:
            return [], search_problem(name, error)

    if source == 'auto':
        sources = ('crossref', 'openalex') if doi else ('crossref', 'openalex', 'arxiv')
        with ThreadPoolExecutor(max_workers=len(sources)) as pool:
            futures = {pool.submit(run, name): name for name in sources}
            ready = {}
            for future in as_completed(futures):
                name = futures[future]
                ready[name] = future.result()
                responses = [ready[key] for key in sources if key in ready]
                if partial and len(ready) < len(sources):
                    rows = [item for batch, _ in responses for item in batch if item.get('title')]
                    partial(results(rows, source, query, venue, year), SEARCH_SOURCES[name], len(ready), len(sources))
    else:
        responses = [run(source)]
    items = [item for rows, _ in responses for item in rows if item['title']]
    problems = [problem for _, problem in responses if problem]
    if not items and doi and source in ('auto', 'crossref') and not problems:
        item = from_page('https://doi.org/' + doi)
        if normalized_title(item['title']) not in ('doiorg', normalized_title(host_of(item['url']))):
            item.update(doi=doi, source='DOI 出版页')
            items = [item]
    if not items and len(problems) == len(responses):
        raise ValueError(' '.join(problems))
    if problems and warn:
        warn(' '.join(problems))
    return results(items, source, query, venue, year)
