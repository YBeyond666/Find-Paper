"""Group works for presentation. Each selectable record owns its metadata and file links."""
import re
from urllib.parse import urlsplit

from .policy import host_of, review_record, review_url
from .records import arxiv_id, clean_doi, normalized_title, publication_tag, record


def arxiv_link(link):
    if host_of(link) not in ('arxiv.org', 'www.arxiv.org', 'export.arxiv.org'):
        return ''
    return arxiv_id(urlsplit(link).path.removesuffix('.pdf'))


def preprint(item, identifier):
    base = re.sub(r'v\d+$', '', identifier)
    withdrawn = bool(item.get('withdrawn'))
    return dict(record(item['title'], authors=item['authors'], year=item['year'] if item['source'] == 'arXiv' else '',
                       arxiv=base, doi='10.48550/arxiv.' + base.lower(), source='arXiv',
                       url='https://arxiv.org/abs/' + identifier, pdfs=[] if withdrawn else ['https://arxiv.org/pdf/' + identifier]),
                edition='arxiv', revision=identifier, pinned=True, withdrawn=withdrawn)


def variants(item):
    if review_record(item):
        return
    data = dict(item)
    locations = data.pop('open_locations', [])
    related = data.pop('related', [])
    direct = arxiv_link(data['url'])
    if data['source'] == 'arXiv' or direct:
        identifier = direct or data['arxiv']
        if identifier:
            yield preprint(data, identifier)
        for other in related:
            yield from variants(other)
        return
    locations = [loc for loc in locations if loc.get('is_oa')][:12]
    all_urls = list(dict.fromkeys(link for link in data['pdfs'] if link and not review_url(link)))
    alternatives = []
    for loc in locations:
        page, pdf = loc.get('landing_page_url') or '', loc.get('pdf_url') or ''
        if review_url(page) or review_url(pdf):
            if pdf in all_urls:
                all_urls.remove(pdf)
            continue
        edition = {'acceptedVersion': 'accepted', 'submittedVersion': 'submitted'}.get(loc.get('version'))
        if (ref := arxiv_link(page) or arxiv_link(pdf)):
            alternatives.append(preprint(data, ref))
        elif not edition and (loc.get('source') or {}).get('type') == 'repository' and not loc.get('version') and (pdf or page):
            alternatives.append(dict(data, edition='repository', pinned=True, venue='', venue_source='',
                                     url=page or pdf, pdfs=[pdf] if pdf else []))
        elif edition and (pdf or page):
            alternatives.append(dict(data, edition=edition, pinned=True, venue='', venue_source='',
                                     url=page or pdf, pdfs=[pdf] if pdf else []))
        else:
            continue
        if pdf in all_urls:
            all_urls.remove(pdf)
    for link in all_urls:
        if ref := arxiv_link(link):
            alternatives.append(preprint(data, ref))
    data['pdfs'] = [link for link in all_urls if not arxiv_link(link)]
    if not data['doi'].startswith('10.48550/arxiv.') or not alternatives:
        kind = data.get('publication_type')
        if kind == 'preprint' or data['doi'].startswith('10.48550/arxiv.'):
            data.update(edition='preprint', pinned=True, venue_source='', publication_type='preprint')
        elif kind in ('conferencePaper', 'journalArticle', 'bookSection', 'dataset') or data['venue_source']:
            data['edition'] = 'published'
        else:
            data['edition'] = 'record'
        yield data
    yield from alternatives


def author_key(item):
    authors = item.get('authors') or []
    return normalized_title(authors[0]) if authors else ''


def edition_key(item):
    return (item['edition'], item['source'], item['url'], item['doi'], item.get('revision'), tuple(item['pdfs']))


def groups(items):
    # Do not use name similarity alone, or transitively join two unrelated publisher DOIs.
    groups = []
    items = list(items)
    # A deposited preprint DOI can also appear as a generic article in an index.
    preprints = {clean_doi(r['doi']) for r in items if r.get('publication_type') == 'preprint' and r['doi']}
    for raw in items:
        if raw['doi'] and clean_doi(raw['doi']) in preprints:
            raw = dict(raw, publication_type='preprint', venue_source='')
        if review_record(raw):
            continue
        title, author = normalized_title(raw['title']), author_key(raw)
        doi = clean_doi(raw.get('published_doi') or raw['doi'])
        published = doi if not doi.startswith('10.48550/arxiv.') else ''
        ref = raw['arxiv'] or arxiv_link(raw['url'])
        ref = re.sub(r'v\d+$', '', ref)
        versions = list(variants(raw))
        if not versions:
            continue
        match = None
        for g in groups:
            if published and g['doi'] and published != g['doi']:
                continue
            if ref and g['ref'] and ref != g['ref']:
                continue
            same_id = (published and g['doi'] == published) or (ref and g['ref'] == ref)
            if same_id or (title and author and (title, author) == g['identity']):
                match = g
                break
        if match is None:
            match = dict(doi='', ref='', identity=(title, author), editions={})
            groups.append(match)
        match['doi'] = match['doi'] or published
        match['ref'] = match['ref'] or ref
        for variant in versions:
            variant['conference_tag'] = publication_tag(variant)
            match['editions'].setdefault(edition_key(variant), variant)
    out = []
    for g in groups:
        def preference(row):
            ref = re.search(r'v(\d+)$', row.get('revision', ''))
            return (bool(row['conference_tag']), row['edition'] == 'published',
                    row['edition'] != 'record', bool(row['pdfs']), int(ref[1]) if ref else 0)
        withdrawn = {v['revision'] for v in g['editions'].values() if v.get('withdrawn') and v.get('revision')}
        eligible = [v for v in g['editions'].values() if v.get('revision') not in withdrawn or v.get('withdrawn')]
        options = sorted(eligible, key=lambda v: (not v.get('withdrawn'), *preference(v)), reverse=True)
        numbered = {v['arxiv'] for v in options if v['edition'] == 'arxiv' and re.search(r'v\d+$', v['revision'])}
        options = [v for v in options if not (v['edition'] == 'arxiv' and v['revision'] in numbered)]
        if len(options) > 1:
            options = [dict(option, pinned=True) for option in options]
            out.append(dict(options[0], versions=options))
        else:
            out.append(options[0])
    return out
