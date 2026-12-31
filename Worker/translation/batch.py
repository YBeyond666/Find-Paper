"""Bind one persisted queue job to its translation receipts and service session."""
import re
from contextlib import nullcontext
from uuid import UUID

from .diagnostics import TranslationFailure
from .ledger import Ledger, fingerprint
from .service import translation_config


class BatchTranslation:
    def __init__(self, session, job, diagnostic, state, emit):
        self.state, self.emit = state, emit
        self.session, self.job, self.diagnostic = session, job, diagnostic
        self.ledger = None
        self.capture = None
        self.restart = bool(job.get('restartTranslation'))

    def prepare(self, zotero, key, original):
        self.key = key
        try:
            owner = str(UUID(self.job['jobID']))
        except ValueError:
            return nullcontext()  # Legacy command-line requests without an app queue ID.
        resume = self.job.get('translation') or {}
        try:
            model = translation_config(self.session.install).get('deepseek_model') if self.session.install else None
        except RuntimeError:
            model = None  # Offline recovery must work even if the installation has moved.
        profile = resume.get('profile') or fingerprint(str(model or 'default'))
        if not re.fullmatch('[a-f0-9]{24}', profile):
            raise TranslationFailure('无法核对翻译配置，请检查历史任务。')
        self.ledger = Ledger(self.state, zotero.server_id, original, profile, owner)
        return self.ledger.lock()

    def __call__(self, data, mode, status):
        resume = self.job.get('translation')
        kinds = ('dual', 'mono') if mode == 'both' else (mode,)
        ledger = self.ledger
        if ledger and not self.restart:
            for kind in kinds:
                record = ledger.get(kind)
                if not record:
                    continue
                prior = record.get('checkpoint')
                if prior and not resume:
                    resume = prior
                    self.emit('translation_checkpoint', checkpoint=resume)
                if not prior and not resume:
                    self.emit('translation_checkpoint', checkpoint=None, needsReview=True)
                    raise TranslationFailure('已记录译文，但无法读取该附件。请核对 Zotero 后恢复，或明确选择重新翻译。')

        if self.job.get('needsTranslationReview') and not self.restart and not resume:
            raise TranslationFailure('缺少可恢复的本机翻译回执，未再次提交。请核对历史后明确选择重新翻译。')

        def checkpoint(value):
            if ledger:
                value = dict(value, profile=ledger.profile)
                for kind in kinds:
                    ledger.save(kind, self.key, 'pending', value)
            self.emit('translation_checkpoint', checkpoint=value)
        checkpoint.capture = self.capture
        return self.session.translate(data, mode, status, diagnostic=self.diagnostic,
                                      resume=resume, checkpoint=checkpoint)
