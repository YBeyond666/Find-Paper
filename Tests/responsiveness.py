"""Queue-scale tests use local test doubles, never the user's Zotero library."""
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

from literature import acquisition, providers, records, transport
from regression import fails
import worker
import zotero_local


def run(f):
    paper = dict(records.record('Same publication', doi='10.1000/sample', source='Crossref'),
                 edition='published', pinned=True, publication_type='journalArticle')
    url = 'https://example.org/full.pdf'
    alternate = dict(paper, source='OpenAlex', pdfs=[url])
    unsafe = [dict(alternate, doi='10.1000/other'), dict(alternate, withdrawn=True),
              dict(alternate, source='OpenReview'), dict(alternate, edition='submitted'),
              dict(alternate, publication_type='preprint'), dict(alternate, edition='accepted')]
    with (patch.object(transport, 'fetch', return_value=(f.ORIGINAL, url)) as fetch,
          patch.object(providers, 'openalex', return_value=[]) as search):
        fails(lambda: acquisition.acquire_pdf(paper), transport.PDFProblem)
        search.assert_not_called()
        fails(lambda: acquisition.acquire_pdf(dict(paper, alternatives=unsafe)), transport.PDFProblem)
        fetch.assert_not_called()
        assert acquisition.acquire_pdf(dict(paper, alternatives=[alternate] + unsafe)) == f.ORIGINAL
        assert fetch.call_count == 1
    print('PASS automatic publication fallback honors explicit source, DOI, withdrawal and edition boundaries')
    with (patch.object(transport, 'fetch', return_value=(f.ORIGINAL, url)) as fetch,
          patch.object(providers, 'openalex', return_value=[dict(alternate, open_locations=[
              dict(is_oa=True, version='acceptedVersion', pdf_url='https://example.org/accepted.pdf'),
              dict(is_oa=False, version='publishedVersion', pdf_url='https://example.org/closed.pdf'),
              dict(is_oa=True, version='publishedVersion', pdf_url=url)])])):
        assert acquisition.acquire_pdf(dict(paper, alternatives=[])) == f.ORIGINAL
        assert [c.args[0] for c in fetch.call_args_list] == [url]
    print('PASS secondary metadata lookup accepts only open publishedVersion URLs')
    with TemporaryDirectory() as tmp:
        root = Path(tmp)
        db = f.ZoteroDouble(root)
        batches = [dict(jobID=str(i), collection='COLLECTION1', mode='none', paper=paper) for i in range(20)]
        with (patch.object(worker, 'Zotero', return_value=db), patch.object(worker, 'emit') as events,
              patch.object(worker, 'STATE', root), patch.object(worker, 'acquire_pdf', return_value=f.ORIGINAL),
              patch.object(db, 'collections', wraps=db.collections) as reads):
            worker.run_batch(batches)
            assert sum(c.args == ('complete',) for c in events.call_args_list) == 20
            assert reads.call_count == 1 and db.upload_count == 1
            assert not db.has_collection('missing') and reads.call_count == 2
            db.server_id = 'new-library'
            assert db.has_collection('COLLECTION1') and reads.call_count == 3
            db.invalidate_collections()
            assert db.has_collection('COLLECTION1') and reads.call_count == 4
        print('PASS 20 jobs share one classification read, with refresh on miss, library change or error')
        with patch.object(db, 'list_pages', wraps=db.list_pages) as pages:
            db.begin_item()
            db.children('ITEM0001')
            db.children('ITEM0001')
            assert pages.call_count == 1
            db.create(dict(title='New', itemType='document'))
            db.children('ITEM0001')
            assert pages.call_count == 2
        print('PASS repeat attachment reads are coalesced until the next write')
        previous = dict(paper, pinned=True)
        other = dict(alternate, pinned=True)
        for item in [previous, other]:
            db.attach('ITEM0001', zotero_local.ORIGINAL_TITLE, 'original.pdf', f.ORIGINAL, zotero_local.source_marker(item))
        assert db.original_pdf('ITEM0001', previous) == f.ORIGINAL
        assert db.original_pdf('ITEM0001', other) == f.ORIGINAL
        assert db.upload_count == 1
        print('PASS alternate source receipts reuse byte-identical uploads')
