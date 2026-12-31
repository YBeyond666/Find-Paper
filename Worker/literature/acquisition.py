"""Full-text selection and source fallback order."""

import re
import urllib.error
import urllib.parse
from pathlib import Path

from .records import MAX_PDF, arxiv_id, conference_label, normalized_title
from .policy import REVIEW_ONLY, WITHDRAWN, acm_link_doi, host_of, institution_provider, institution_site, review_record, review_url
from . import transport
from .transport import PDFProblem, pdf_request_problem
from . import validation
from .websites import PageMetadata, cvf_location, from_page, institution_pdf_links, needs_browser_verification
from . import providers


@transport.bounded_acquisition
def acquire_pdf(item, local_path='', *, status=None, token='', found=None,
                direct_issue=None, publisher_record=None, confirm=None):
    if item.get('withdrawn'):
        raise ValueError(WITHDRAWN)
    if review_record(item):
        raise PDFProblem('unavailable', REVIEW_ONLY)
    report = status or (lambda *_: None)
    success = found or (lambda *_: None)
    if local_path:
        path = Path(local_path)
        report('正在校验本地 PDF…')
        if not path.is_file():
            raise PDFProblem('local_file', '找不到本地文件，可能已移动或删除。请重新补传 PDF。')
        if path.stat().st_size > MAX_PDF:
            raise PDFProblem('local_file', '本地 PDF 大于 100 MB，请选择更小的文件。')
        data = path.read_bytes()
        identity = validation.pdf_identity(data, item)
        if identity == 'invalid':
            raise PDFProblem('local_file', '所选文件不是完整的 PDF。请下载 PDF 格式并重新补传。')
        if identity == 'conflict':
            raise PDFProblem('local_file', '文件中的论文编号与目标条目冲突，请重新选择。')
        if identity != 'match' and not (confirm and confirm(data, item)):
            raise PDFProblem('local_file', '未确认 PDF 身份，请检查论文题名后重新补传。')
        success('', '本地 PDF')
        return data
    options = list(item['pdfs'])
    if item['arxiv'] and not item.get('pinned'):
        options.append('https://arxiv.org/pdf/' + item['arxiv'])
    checked = set()
    checked_pages = set()
    problems = {}
    provider = institution_provider(item)
    denied_sites = set()

    def publisher_site(url):
        return institution_site(url) or ('acm' if host_of(url) == 'dl.acm.org' else '')

    def remember(url, problem):
        problems.setdefault(problem.reason, problem)
        if (site := publisher_site(url)) and problem.reason in ('access', 'rate_limit'):
            denied_sites.add(site)

    def try_url(url, label='', follow_viewer=True, verify=False):
        if not url or review_url(url) or url in checked or publisher_site(url) in denied_sites or (verify and institution_site(url) == 'ieee'):
            return None
        checked.add(url)
        label = label or host_of(url)
        report(f'正在获取 {label} 的 PDF…')
        try:
            data, effective = transport.fetch(url, limit=MAX_PDF, timeout=22, open_copy=verify,
                                    progress=lambda percent: report(f'正在下载 {label} 的 PDF', percent))
            identity = validation.pdf_identity(data, item) if data.startswith(b'%PDF-') else 'invalid'
            if identity != 'invalid':
                if verify and (institution_site(effective) == 'ieee' or publisher_site(effective) in denied_sites):
                    return None
                if identity != 'match' and not (identity == 'unknown' and confirm and confirm(data, item)):
                    remember(url, PDFProblem('invalid_pdf', f'{label} 的 PDF 无法核对为同一篇论文。'))
                    return None
                success(effective, label)
                return data
            if needs_browser_verification(effective, data):
                remember(effective, PDFProblem('access', '站点返回人机验证页面。', waiting=True, url=effective))
                return None
            if follow_viewer and not verify and institution_site(effective) == 'ieee' and data.lstrip().startswith(b'<'):
                viewer = PageMetadata()
                viewer.feed(data.decode(errors='replace'))
                for link in institution_pdf_links(viewer, effective)[:2]:
                    if result := try_url(link, label, follow_viewer=False):
                        return result
            if data.startswith(b'%PDF-'):
                problem = PDFProblem('invalid_pdf', f'{label} 返回的 PDF 不完整。可以重试或补传 PDF。')
            elif data.lstrip().startswith(b'<') and re.search(
                    rb'login|sign.in|paywall|access denied|verify you are human|captcha|just a moment', data[:12000], re.I):
                problem = PDFProblem('access', f'{label} 返回登录、订阅或验证页面。请在浏览器打开并补传 PDF。', waiting=True, url=url)
            else:
                problem = PDFProblem('invalid_pdf', f'{label} 返回了网页或其他格式，未取得有效 PDF。', url=url)
        except (OSError, ValueError, PDFProblem) as error:
            problem = error if isinstance(error, PDFProblem) else pdf_request_problem(url, error)
        remember(url, problem)
        return None

    def try_pdfs(urls, version='', verify=False):
        for url in urls:
            host = host_of(url)
            label = {'dl.acm.org': 'ACM Digital Library', 'openaccess.thecvf.com': 'CVF',
                     'arxiv.org': 'arXiv'}.get(host, host)
            site = institution_site(url)
            if site:
                label = '中国知网' if site == 'cnki' else 'IEEE Xplore'
            if version:
                label += ' · ' + version
            data = try_url(url, label, verify=verify)
            if data:
                return data
        return None

    def try_page(url, required_site='', version='', verify=False):
        if (review_url(url) or url in checked or (url, verify) in checked_pages or publisher_site(url) in denied_sites or
                (verify and institution_site(url) == 'ieee')):
            return None
        checked_pages.add((url, verify))
        try:
            entry = from_page(url, fallback=item['title'], strict=True, open_copy=verify)
            if entry['doi'] and item['doi'] and entry['doi'] != item['doi'] and not verify:
                return None
            if required_site == 'ieee' and entry['source'] == 'IEEE Xplore' and publisher_record:
                if ((entry['doi'] and entry['doi'] == item['doi'])
                        or normalized_title(entry['title']) == normalized_title(item['title'])):
                    publisher_record(entry)
            pdfs = entry['pdfs']
            if item.get('pinned') and item.get('edition') in ('preprint', 'submitted', 'accepted', 'repository'):
                if host_of(entry['url']) != host_of(url):
                    return None
                pdfs = [candidate for candidate in pdfs if host_of(candidate) == host_of(url)]
            if item.get('pinned') and item.get('edition') == 'published':
                pdfs = [candidate for candidate in pdfs if host_of(candidate) not in ('arxiv.org', 'www.arxiv.org')]
            if required_site:
                pdfs = [candidate for candidate in pdfs if institution_site(candidate) == required_site]
            return try_pdfs(pdfs[:3], version=version, verify=verify)
        except (OSError, ValueError, PDFProblem) as error:
            problem = error if isinstance(error, PDFProblem) else pdf_request_problem(url, error)
            remember(problem.url or url, problem)
            return None

    primary = item['url']
    if item.get('pinned'):
        # Never substitute an unselected repository, or convert a vN URL to latest.
        if data := try_pdfs(options[:4]):
            return data
        if item.get('edition') != 'arxiv':
            if primary and (data := try_page(primary)):
                return data
            if item.get('edition') == 'published' and item['doi'].startswith('10.1145/'):
                if data := try_url('https://dl.acm.org/doi/pdf/' + item['doi'], 'ACM Digital Library'):
                    return data
            if item.get('edition') == 'published' and item.get('conference_tag'):
                try:
                    official = cvf_location(item)
                    if official and (data := try_page(official, version='正式会议版')):
                        return data
                except (OSError, ValueError) as error:
                    remember('https://openaccess.thecvf.com/', pdf_request_problem('https://openaccess.thecvf.com/', error))
        if item.get('edition') == 'published' and item.get('doi') and 'alternatives' in item:
            # Manual selections never supply this list. Keep all attempts in one transfer budget.
            def try_publication(row):
                if (not isinstance(row, dict) or row.get('doi', '').lower() != item['doi'].lower()
                        or row.get('edition') != 'published' or row.get('withdrawn') or review_record(row)
                        or row.get('publication_type') == 'preprint' or row.get('revision') != item.get('revision')):
                    return None
                report('正在尝试同一出版版本的其他全文来源…')
                urls = [u for u in row.get('pdfs', []) if host_of(u) not in
                        ('arxiv.org', 'www.arxiv.org', 'export.arxiv.org') and not review_url(u)]
                if data := try_pdfs(urls[:3], version='同版全文', verify=True):
                    return data
                page = row.get('url')
                if page and host_of(page) not in ('arxiv.org', 'www.arxiv.org', 'export.arxiv.org'):
                    return try_page(page, version='同版全文')
                return None

            for row in item['alternatives'][:5]:
                if data := try_publication(row):
                    return data
            if 'OpenAlex' != item.get('source') and not any(
                    r.get('source') == 'OpenAlex' for r in item['alternatives'] if isinstance(r, dict)):
                try:
                    for hit in providers.openalex(doi=item['doi'], token=token):
                        if hit.get('doi') != item['doi'] or hit.get('publication_type') == 'preprint':
                            continue
                        pdfs = [loc['pdf_url'] for loc in hit.get('open_locations', [])
                                if loc.get('is_oa') and loc.get('version') == 'publishedVersion' and loc.get('pdf_url')]
                        if pdfs and (data := try_publication(dict(hit, edition='published', pdfs=pdfs, url=''))):
                            return data
                except (OSError, ValueError, KeyError, TypeError):
                    pass
        issue = next(iter(problems.values()), None)
        detail = str(issue) if issue else '未找到所选版本的 PDF。'
        if provider == 'ieee' and direct_issue:
            direct_issue(detail)
        if issue and issue.reason == 'rate_limit':
            raise issue
        raise PDFProblem(issue.reason if issue else 'unavailable', detail + ' 可补传此版本，或重新选择其他版本。',
                         waiting=True, url=primary)
    if host_of(primary) == 'arxiv.org' and options:
        if data := try_pdfs(options[:2]):
            return data
    if provider:
        name = '知网' if provider == 'cnki' else 'IEEE Xplore'
        report(f'正在用当前网络直连 {name}…')
        official = [url for url in options if institution_site(url) == provider]
        landing = primary if institution_site(primary) == provider else ''
        if not landing and item['doi']:
            landing = 'https://doi.org/' + urllib.parse.quote(item['doi'], safe='/')
        if provider == 'cnki' and (data := try_pdfs(official[:3])):
            return data
        if landing and (data := try_page(landing, required_site=provider)):
            return data
        if provider == 'cnki':
            if 'rate_limit' in problems:
                raise problems['rate_limit']
            issue = problems.get('access') or problems.get('network')
            detail = str(issue) if issue else '当前网络未取得此文的 PDF。'
            raise PDFProblem('access', detail + ' 可在应用内打开知网论文页继续。', waiting=True, url=landing)
        if not problems and (data := try_pdfs(official[:2])):
            return data
        detail = next((str(problems[key]) for key in ('access', 'rate_limit', 'network', 'invalid_pdf', 'unavailable')
                       if key in problems), '出版页面未返回可下载的 PDF。')
        detail = detail.removesuffix('可在浏览器核对权限并补传 PDF。').removesuffix('请在浏览器打开并补传 PDF。')
        if direct_issue:
            direct_issue(detail)
        report('IEEE 直连未取得全文，正在查找同一篇论文的开放版本…')
        problems.clear()

        try:
            cvf = cvf_location(item)
            if cvf and (data := try_page(cvf, version='开放会议版', verify=True)):
                return data
        except (OSError, ValueError) as error:
            problems.setdefault('cvf', pdf_request_problem('https://openaccess.thecvf.com/', error))

        if item['doi']:
            try:
                indexed = next(iter(providers.openalex(doi=item['doi'], token=token)), None)
                if indexed and indexed['doi'] == item['doi']:
                    versions = {'publishedVersion': '开放正式版', 'acceptedVersion': '录用稿', 'submittedVersion': '预印本'}
                    for location in indexed['open_locations'][:8]:
                        version = versions.get(location.get('version'), '开放版本')
                        pdf = location.get('pdf_url')
                        page = location.get('landing_page_url')
                        if pdf and host_of(pdf) and not institution_site(pdf) and (data := try_pdfs([pdf], version, verify=True)):
                            return data
                        if host_of(page) == 'arxiv.org' and (identifier := arxiv_id(page)):
                            if data := try_pdfs(['https://arxiv.org/pdf/' + identifier], '预印本', verify=True):
                                return data
                        if host_of(page) not in ('', 'doi.org', 'dx.doi.org') and not institution_site(page):
                            if data := try_page(page, version=version, verify=True):
                                return data
            except urllib.error.HTTPError as error:
                if error.code != 404:
                    problems.setdefault('openalex', pdf_request_problem('https://api.openalex.org/', error))
            except (OSError, ValueError, KeyError, TypeError) as error:
                problems.setdefault('openalex', pdf_request_problem('https://api.openalex.org/', error))
        if item.get('arxiv') and (data := try_pdfs(['https://arxiv.org/pdf/' + item['arxiv']], '预印本', verify=True)):
            return data
        message = '没有找到可核验为同一篇论文的开放 PDF。'
        if problems:
            message = '开放全文查询未成功。' + str(next(iter(problems.values())))
        raise PDFProblem('unavailable', message, waiting=True, url=landing)
    venue, _ = conference_label(item.get('venue', ''), item.get('year', ''))
    if venue in ('CVPR', 'ICCV', 'WACV', 'ECCV') and not any(host_of(url) == 'openaccess.thecvf.com' for url in options + [primary]):
        report('正在 CVF 官方会议录核对论文题名…')
        try:
            cvf = cvf_location(item)
            if cvf and (data := try_page(cvf)):
                return data
        except (OSError, ValueError) as error:
            problem = pdf_request_problem('https://openaccess.thecvf.com/', error)
            problems.setdefault(problem.reason, problem)

    doi = item['doi'] if item['doi'].startswith('10.1145/') else acm_link_doi(primary)
    acm = 'https://dl.acm.org/doi/' + urllib.parse.quote(doi, safe='/') if doi else ''
    if acm and (data := try_url(acm.replace('/doi/', '/doi/pdf/', 1), 'ACM Digital Library')):
        return data

    # Prefer published and proceedings PDFs, then try the indexed open copies.
    ordered = sorted(options, key=lambda url: host_of(url) == 'arxiv.org')
    published = [url for url in ordered if host_of(url) != 'arxiv.org']
    if data := try_pdfs(published[:4], verify=bool(acm)):
        return data
    if acm and (data := try_page(acm)):
        return data
    same_acm_page = acm and (acm_link_doi(primary) == doi or host_of(primary) in ('doi.org', 'dx.doi.org'))
    if primary and not same_acm_page and (data := try_page(primary, verify=bool(acm))):
        return data

    if item['doi'] and 'OpenAlex' not in item.get('source', ''):
        report('正在通过 OpenAlex 查找公开全文…')
        try:
            indexed = next(iter(providers.openalex(doi=item['doi'], token=token)), None)
            if indexed and indexed['doi'] == item['doi'] and (data := try_pdfs(indexed['pdfs'][:4], verify=bool(acm))):
                return data
        except urllib.error.HTTPError as error:
            if error.code != 404:
                problem = pdf_request_problem('https://api.openalex.org/', error)
                problems.setdefault(problem.reason, problem)
        except (OSError, ValueError, KeyError, TypeError):
            pass
    if data := try_pdfs([url for url in ordered if host_of(url) == 'arxiv.org'][:2], verify=bool(acm)):
        return data
    if acm and 'acm' in denied_sites and 'rate_limit' not in problems:
        raise PDFProblem('access', 'ACM 直接访问受限，暂未找到可核验的公开 PDF。可在应用中打开 ACM 论文页。',
                         waiting=True, url=acm)
    for reason in ('rate_limit', 'access', 'invalid_pdf', 'network', 'unavailable'):
        if reason in problems:
            problem = problems[reason]
            problem.url = primary or acm or problem.url
            if acm and reason != 'rate_limit':
                problem.waiting = True
            raise problem
    raise PDFProblem('unavailable', '已查过可用来源，暂未找到可下载的 PDF。可打开出版页或补传本地 PDF。',
                     waiting=True, url=primary or acm)
