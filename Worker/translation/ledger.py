"""Small per-library receipts. Never persist credentials or PDF bytes in this index."""
import fcntl
import hashlib
import json
import re
from contextlib import contextmanager
from uuid import UUID

from local_storage import private_write
from .diagnostics import TranslationFailure


def fingerprint(model):
    spec = ['pdf2zh_next', 'deepseek', model.strip(), 'en', 'zh-CN', 'LR']
    return hashlib.sha256(json.dumps(spec).encode()).hexdigest()[:24]


class Ledger:
    def __init__(self, state, server, original, profile, owner):
        self.owner = str(UUID(owner)).upper()
        self.profile = profile
        self.digest = hashlib.sha256(original).hexdigest()
        library = hashlib.sha256(server.encode()).hexdigest()
        self.root = state / '翻译记录' / library / self.digest
        self.library = library[:16]

    @contextmanager
    def lock(self):
        self.root.mkdir(mode=0o700, parents=True, exist_ok=True)
        with (self.root / 'lock').open('a') as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError as exc:
                raise TranslationFailure('同一原文正在翻译，请等原任务结束后恢复。') from exc
            yield

    def path(self, kind):
        return self.root / f'{self.profile}-{kind}.json'

    def get(self, kind):
        try:
            item = json.loads(self.path(kind).read_bytes())
            if (not isinstance(item, dict) or not re.fullmatch('[A-Z0-9]{8}', item['key'])
                    or str(UUID(item['owner'])).upper() != item['owner']
                    or item['state'] not in ('pending', 'attached')):
                raise ValueError()
            return item
        except FileNotFoundError:
            return None
        except (KeyError, ValueError, AttributeError, TypeError) as exc:
            raise TranslationFailure('翻译记录异常，已停止自动提交。请核对 PDF2zh 历史。') from exc

    def save(self, kind, key, state, checkpoint=None):
        record = dict(owner=self.owner, key=key, state=state, checkpoint=checkpoint)
        private_write(self.path(kind), json.dumps(record).encode())
