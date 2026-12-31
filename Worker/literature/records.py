"""Paper identifiers, venue evidence and the data exchanged with the UI."""

import re
import unicodedata
import urllib.parse


MAX_PDF = 100 * 1024 * 1024
CANDIDATE_LIMIT = 20
DOI = re.compile(r'10\.\d{4,9}/[^\s?#]+', re.I)
ARXIV = re.compile(r'(?<![\w.])((?:\d{4}\.\d{4,5}|[a-z-]+/\d{7})(?:v\d+)?)(?![\w.])', re.I)


def clean_doi(value):
    match = DOI.search(urllib.parse.unquote(value or ''))
    return match[0].lower() if match else ''


def arxiv_id(value):
    match = ARXIV.search(value or '')
    return match[1] if match else ''


def normalized_title(value):
    return ''.join(c for c in unicodedata.normalize('NFKC', value).casefold() if c.isalnum())


VENUES = {
    'cvpr': 'CVPR', 'computervisionandpatternrecognition': 'CVPR',
    'iccv': 'ICCV', 'internationalconferenceoncomputervision': 'ICCV',
    'eccv': 'ECCV', 'europeanconferenceoncomputervision': 'ECCV',
    'wacv': 'WACV', 'winterconferenceonapplicationsofcomputervision': 'WACV',
    'neurips': 'NeurIPS', 'nips': 'NeurIPS', 'neuralinformationprocessingsystems': 'NeurIPS',
    'icml': 'ICML', 'internationalconferenceonmachinelearning': 'ICML',
    'iclr': 'ICLR', 'internationalconferenceonlearningrepresentations': 'ICLR',
    'emnlp': 'EMNLP', 'empiricalmethodsinnaturallanguageprocessing': 'EMNLP',
    'naacl': 'NAACL', 'eacl': 'EACL', 'acl': 'ACL', 'aaai': 'AAAI',
    'bigdata': 'BigData', 'ieeeinternationalconferenceonbigdata': 'BigData',
    'acmmm': 'ACMMM', 'acmmultimedia': 'ACMMM', 'uist': 'UIST', 'chi': 'CHI',
    'humanfactorsincomputingsystems': 'CHI', 'interspeech': 'Interspeech',
}


def conference_label(value, year=''):
    value = unicodedata.normalize('NFKC', value).strip()
    match = re.search(r'(?<!\d)(?:19|20)\d{2}(?!\d)', value)
    if match:
        year = year or match[0]
        value = (value[:match.start()] + ' ' + value[match.end():]).strip(' -_/()')
    norm = normalized_title(value)
    label = VENUES.get(norm, '')
    if not label:
        tokens = re.findall(r'[A-Za-z]+', value.casefold())
        label = next((VENUES[t] for t in tokens if t in VENUES), '')
    if not label:
        long_aliases = sorted((key for key in VENUES if len(key) >= 14), key=len, reverse=True)
        label = next((VENUES[key] for key in long_aliases if key in norm), '')
    if not label:
        acronym = re.search(r'\(([A-Z][A-Z0-9-]{1,11})\)', value)
        label = acronym[1] if acronym else ''.join(c for c in value if c.isalnum()).upper()
    return label, year


def venue_from_metadata(value):
    if not value or value.strip().casefold() in ('none', 'null', 'unknown'):
        return '', ''
    label, embedded_year = conference_label(value)
    return (label if label in VENUES.values() else value.strip(), embedded_year)


def looks_like_conference(value):
    label, _ = venue_from_metadata(value)
    return label in VENUES.values() or bool(re.search(r'\b(conference|symposium|workshop|congress)\b', value or '', re.I))


def publication_tag(item):
    if item.get('publication_type') == 'preprint' or item.get('edition') in ('submitted', 'accepted', 'arxiv', 'preprint', 'repository') or not item.get('venue_source'):
        return ''
    venue, year = conference_label(item.get('venue', ''), item.get('year', ''))
    return venue + year if 1 < len(venue) <= 24 and re.fullmatch(r'(?:19|20)\d{2}', year) else ''


def record(title, *, authors=None, venue='', year='', doi='', arxiv='', url='', pdfs=None, venue_source='', source=''):
    return {
        'title': title.strip(), 'authors': authors or [], 'venue': venue, 'year': year,
        'doi': doi, 'arxiv': arxiv, 'url': url, 'venue_source': venue_source, 'source': source,
        'pdfs': list(dict.fromkeys(url for url in (pdfs or []) if url)),
    }
