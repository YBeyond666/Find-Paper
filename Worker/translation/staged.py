"""Only app-owned outputs can be passed to the upload loop by reference."""
from dataclasses import dataclass
import hashlib
import os
from pathlib import Path
import stat

from literature.records import MAX_PDF
from .diagnostics import TranslationFailure


def checksum(path, data):
    check = hashlib.sha256(path.name.encode())
    check.update(data)
    return check.hexdigest().encode()


def read_regular(path):
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), 'rb') as file:
        info = os.fstat(file.fileno())
        if not stat.S_ISREG(info.st_mode) or not 0 < info.st_size <= MAX_PDF:
            raise TranslationFailure('译文文件类型或大小异常。')
        data = file.read(info.st_size)
        if len(data) != info.st_size or file.read(1):
            raise TranslationFailure('译文文件已变化，请恢复任务。')
        return data


@dataclass(frozen=True)
class StagedOutput:
    path: Path
    stamp: bytes

    def read(self):
        data = read_regular(self.path)
        if checksum(self.path, data) != self.stamp:
            raise TranslationFailure('暂存译文校验失败，已停止挂载。请先核对译文。')
        return data
