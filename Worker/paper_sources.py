"""Compatibility entry points for scripts using the original paper_sources module."""

from literature.acquisition import acquire_pdf
from literature.discovery import lookup, ranking
from literature.policy import institution_provider
from literature.providers import crossref_item
from literature.records import MAX_PDF, arxiv_id, clean_doi, conference_label, normalized_title, publication_tag, record
from literature.transport import PDFProblem
from literature.validation import is_pdf, pdf_document, pdf_identity, pdf_matches, valid_translation, venue_from_pdf
