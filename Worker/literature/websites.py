"""Publisher landing pages, verification detection and CVF listings."""

import re
import urllib.parse
from html.parser import HTMLParser
from pathlib import Path

from .records import clean_doi, conference_label, looks_like_conference, normalized_title, record, venue_from_metadata
from .policy import host_of, institution_site
from . import transport
from .transport import PDFProblem
from .validation import venue_from_pdf


class PageMetadata(HTMLParser):
    def __init__(self):
        super().__init__()
        self.meta = {}
        self.title = ''
        self.in_title = False
        self.link = ''
        self.link_text = []
        self.links = []
        self.frames = []

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        if tag == 'meta':
            key = (attrs.get('name') or attrs.get('property') or '').lower()
            value = attrs.get('content')
            if key and value:
                self.meta.setdefault(key, []).append(value.strip())
        if tag == 'title':
            self.in_title = True
        elif tag == 'a':
            self.link = attrs.get('href') or ''
            self.link_text = [attrs.get('title') or '', attrs.get('aria-label') or '']
        elif tag in ('iframe', 'embed') and attrs.get('src'):
            self.frames.append(attrs['src'])

    def handle_endtag(self, tag):
        if tag == 'title':
            self.in_title = False
        elif tag == 'a':
            if self.link:
                self.links.append((self.link, ''.join(self.link_text)))
            self.link = ''

    def handle_data(self, data):
        if self.in_title:
            self.title += data
        if self.link:
            self.link_text.append(data)

    def first(self, *keys):
        return next((self.meta[name][0] for name in keys if name in self.meta), '')


def is_verification_page(data):
    return bool(re.search(rb'making sure you|verify you are human|verify (?:that )?you.re (?:a )?human|'
                          rb'complete the captcha|<title>just a moment|human verification|checking your browser',
                          data[:16000], re.I))


def needs_browser_verification(url, data):
    site = institution_site(url)
    if site == 'cnki' and urllib.parse.urlsplit(url).path.lower().startswith('/verify/'):
        return True
    return bool((site or host_of(url) == 'dl.acm.org') and is_verification_page(data))


def institution_pdf_links(page, base):
    site = institution_site(base)
    if not site:
        return []
    links = [urllib.parse.urljoin(base, pdf) for pdf in page.meta.get('citation_pdf_url', [])]
    for href, label in page.links:
        url = urllib.parse.urljoin(base, href)
        text = re.sub(r'\s+', '', label).casefold()
        if text in ('pdf', 'pdf下载', '下载pdf', 'pdf全文', 'downloadpdf', 'fulltextpdf'):
            links.append(url)
    if site == 'ieee':
        links += [urllib.parse.urljoin(base, src) for src in page.frames
                  if re.search(r'/stampPDF/|\.pdf(?:[?#]|$)', src, re.I)]
        article = re.search(r'/document/(\d+)/?$', urllib.parse.urlsplit(base).path)
        if article:
            links.append('https://ieeexplore.ieee.org/stamp/stamp.jsp?arnumber=' + article[1])
    return list(dict.fromkeys(url for url in links if institution_site(url) == site
                              and urllib.parse.urlsplit(url).scheme == 'https'))


class CVFIndex(HTMLParser):
    def __init__(self, title):
        super().__init__()
        self.title = normalized_title(title)
        self.match = ''
        self.link = ''
        self.parts = []

    def handle_starttag(self, tag, attrs):
        if tag == 'a':
            self.link = dict(attrs).get('href') or ''
            self.parts = []

    def handle_data(self, data):
        if self.link:
            self.parts.append(data)

    def handle_endtag(self, tag):
        if tag == 'a':
            if '/html/' in '/' + self.link.lstrip('/') and self.link.endswith('.html') and normalized_title(''.join(self.parts)) == self.title:
                self.match = self.link
            self.link = ''


def cvf_location(paper):
    venue, year = conference_label(paper.get('venue', ''), paper.get('year', ''))
    if venue not in ('CVPR', 'ICCV', 'WACV', 'ECCV') or not re.fullmatch(r'20\d{2}', year):
        return ''
    index_url = f'https://openaccess.thecvf.com/{venue}{year}'
    data, effective = transport.fetch(index_url + '?day=all', limit=8 * 1024 * 1024, timeout=12)
    index = CVFIndex(paper['title'])
    index.feed(data.decode(errors='replace'))
    url = urllib.parse.urljoin(effective, index.match) if index.match else ''
    return url if cvf_hint(url) == (venue, year) else ''


def cvf_hint(url):
    if urllib.parse.urlsplit(url).hostname != 'openaccess.thecvf.com':
        return '', ''
    match = re.search(r'/(CVPR|ICCV|WACV|ECCV)(20\d{2})/', url, re.I)
    return (match[1].upper(), match[2]) if match else ('', '')


def from_page(url, fallback='', strict=False, open_copy=False):
    host = urllib.parse.urlsplit(url).hostname or ''
    if host == 'ojs.aaai.org':
        article = re.search(r'/article/download/(\d+)(?:/\d+)?/?$', url)
        if article:
            entry = from_page(url[:article.start()] + '/article/view/' + article[1],
                              fallback=fallback, strict=strict, open_copy=open_copy)
            entry['pdfs'].insert(0, url)
            return entry
    if urllib.parse.urlsplit(url).path.lower().endswith('.pdf'):
        stem = urllib.parse.unquote(Path(urllib.parse.urlsplit(url).path).stem).replace('_', ' ')
        venue, year = cvf_hint(url)
        return record(fallback or stem or '未命名论文', venue=venue, year=year, url=url, pdfs=[url],
                      venue_source='CVF 官方论文地址' if venue else '')
    try:
        data, effective = transport.fetch(url, limit=8 * 1024 * 1024, timeout=14, open_copy=open_copy)
    except (OSError, ValueError):
        if strict:
            raise
        return record(fallback or host or '未命名论文', url=url)
    if data.startswith(b'%PDF-'):
        venue, year = venue_from_pdf(data)
        return record(fallback or host or '未命名论文', venue=venue, year=year, url=url, pdfs=[effective],
                      venue_source='PDF 首页会议标识' if venue else '')
    if strict and needs_browser_verification(effective, data):
        raise PDFProblem('access', '站点返回人机验证页面。', waiting=True, url=effective)
    page = PageMetadata()
    page.feed(data.decode('utf-8', errors='replace'))
    title = page.first('citation_title', 'dc.title', 'og:title') or fallback or page.title or host
    pdf = page.first('citation_pdf_url')
    venue, year = cvf_hint(effective)
    source = 'CVF 官方论文页' if venue else ''
    if not venue:
        conference = page.first('citation_conference_title')
        journal = page.first('citation_journal_title')
        if conference or looks_like_conference(journal):
            venue, year = venue_from_metadata(conference or journal)
            source = '出版方题录' if venue else ''
        elif journal:
            venue = journal
    date = page.first('citation_publication_date', 'citation_date', 'dc.date')
    match = re.search(r'(?:19|20)\d{2}', date)
    candidates = [urllib.parse.urljoin(effective, pdf)] if pdf else []
    if institution_site(effective):
        candidates = institution_pdf_links(page, effective)
    if cvf_hint(effective)[0] and '/html/' in effective and effective.endswith('.html'):
        candidates.append(effective.replace('/html/', '/papers/').removesuffix('.html') + '.pdf')
    item = record(title, authors=page.meta.get('citation_author', []), venue=venue,
                  year=year or (match[0] if match else ''),
                  doi=clean_doi(page.first('citation_doi', 'dc.identifier')), url=effective, pdfs=candidates,
                  venue_source=source, source='IEEE Xplore' if institution_site(effective) == 'ieee' and
                  page.first('citation_title', 'dc.title') else '')
    if source:
        item['publication_type'] = 'conferencePaper'
    elif page.first('citation_journal_title'):
        item['publication_type'] = 'journalArticle'
    if host_of(effective) in ('arxiv.org', 'www.arxiv.org'):
        item['has_citation'] = bool(page.first('citation_title', 'dc.title'))
        item['withdrawn'] = bool(re.search(rb'<span[^>]*class=["\x27]error["\x27][^>]*>\s*This paper has been withdrawn', data, re.I))
    return item
