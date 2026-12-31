"""Parse and identify downloaded, cached and translated PDFs."""

import io
import re

from .records import ARXIV, MAX_PDF, VENUES, clean_doi, conference_label, normalized_title


def venue_from_pdf(data, expected_title=''):
    try:
        from pypdf import PdfReader
        page = PdfReader(io.BytesIO(data)).pages[0]
        top_fragments = []
        boundary = float(page.mediabox.bottom) + float(page.mediabox.height) * 0.74

        def record_top(text, matrix, transformation, *_):
            y = matrix[1] * transformation[4] + matrix[3] * transformation[5] + matrix[5]
            if y >= boundary:
                top_fragments.append(text)

        text = page.extract_text(visitor_text=record_top) or ''
    except Exception:
        return '', ''
    title = normalized_title(expected_title)
    if len(title) >= 24 and title not in normalized_title(text):
        return '', ''
    front = [' '.join(line.split()) for line in ''.join(top_fragments).splitlines() if line.strip()]
    headings = [line.strip() for line in text.splitlines() if re.match(r'^(?:The\s+\S+\s+|Proceedings\s+of\s+)', line.strip(), re.I)]
    for line in front[:14] + headings[:6]:
        if re.search(r'under review|submission|withdrawn|submitted to|rejected', line, re.I):
            continue
        if len(line) > 210 or not re.search(r'\b(conference|proceedings|symposium|workshop)\b', line, re.I):
            continue
        label, year = conference_label(line)
        if not year and label in VENUES.values():
            short_year = re.search(r'\b' + re.escape(label) + r'[-’\s]+(\d{2})\b', line, re.I)
            if short_year:
                year = '20' + short_year[1]
        if label in VENUES.values() and year:
            return label, year
    return '', ''


def pdf_document(data):
    from pypdf import PdfReader
    if not isinstance(data, bytes) or len(data) > MAX_PDF or not data.startswith(b'%PDF-') or b'%%EOF' not in data[-4096:]:
        return None
    try:
        document = PdfReader(io.BytesIO(data))
        count = len(document.pages)
        if not count or int(document.root_object['/Pages']['/Count']) != count:
            return None
        for page in document.pages:
            if page.get('/Type') != '/Page' or page.mediabox.width <= 0 or page.mediabox.height <= 0:
                return None
        return document
    except Exception:
        return None


def is_pdf(data):
    return pdf_document(data) is not None


def valid_translation(data, original, kind):
    if data == original:
        return False
    source = pdf_document(original)
    translated = pdf_document(data)
    if source is None or translated is None:
        return False
    count = len(source.pages)
    return len(translated.pages) in ((count, count * 2) if kind == 'dual' else (count,))


def pdf_identity(data, item):
    document = pdf_document(data)
    if document is None:
        return 'invalid'
    try:
        text = document.pages[0].extract_text() or ''
    except Exception:
        return 'unknown'
    front = re.split(r'(?im)^\s*(?:references|bibliography|参考文献)\s*$', text, maxsplit=1)[0][:3500]
    doi = clean_doi(item.get('doi'))
    metadata = re.split(r'(?im)^\s*(?:abstract|introduction|摘要)\b', front, maxsplit=1)[0]
    # Collect evidence before accepting any single match. Body citations are not identifiers.
    metadata = re.split(r'(?i)\b(?:abstract|introduction)\b|摘\s*要', metadata, maxsplit=1)[0]
    ids = {value.rstrip('.,;:').casefold() for value in
           re.findall(r'(?<!\w)10\.\d{4,9}/[-\w.()/:;+]+', metadata[:1400], re.I)}
    ref = (item.get('revision') or item.get('arxiv') or '').lower()
    if not ref and doi.startswith('10.48550/arxiv.'):
        ref = doi.split('arxiv.', 1)[1]
    refs = {value.lower() for value in re.findall(r'(?i)\barxiv:\s*' + ARXIV.pattern, metadata)}
    refs.update(value.lower() for value in re.findall(
        r'(?im)^\s*arxiv:\s*' + ARXIV.pattern + r'\s+\[[a-z.-]+\]\s+\d{1,2}\s+\w+\s+\d{4}', text[:30000]))
    refs.update(value.split('arxiv.', 1)[1] for value in ids if value.startswith('10.48550/arxiv.'))
    publisher_ids = {value for value in ids if not value.startswith('10.48550/arxiv.')}
    if doi and not doi.startswith('10.48550/arxiv.') and publisher_ids - {doi}:
        return 'conflict'
    if ref:
        base = re.sub(r'v\d+$', '', ref)
        if any(re.sub(r'v\d+$', '', value) != base for value in refs):
            return 'conflict'
        if base != ref:
            if refs - {base, ref}:
                return 'conflict'
            if ref not in refs:
                return 'unknown'
        if refs:
            return 'match'
    elif refs and item.get('pinned') and item.get('edition') == 'published':
        return 'unknown'
    if item.get('edition') in ('repository', 'submitted', 'accepted'):
        return 'unknown'
    if doi and doi in ids:
        return 'match'
    title = normalized_title(item.get('title', ''))
    if len(title) < 18 and not (len(title) >= 10 and re.search(r'[\u3400-\u9fff]', title)):
        return 'unknown'
    heading = metadata
    lines = [normalized_title(line) for line in heading[:1300].splitlines() if line.strip()][:18]
    for start in range(len(lines)):
        for end in range(start + 1, min(start + 6, len(lines)) + 1):
            if ''.join(lines[start:end]) == title:
                return 'match'
    return 'unknown'


def pdf_matches(data, item):
    return pdf_identity(data, item) == 'match'
