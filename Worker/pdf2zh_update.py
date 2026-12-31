import json
import os
import re
import shutil
import subprocess
import tempfile
import time
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from translation.layout import startup_files


PROJECT = 'guaguastandup/zotero-pdf2zh'
RELEASES = {
    'github': f'https://api.github.com/repos/{PROJECT}/releases/latest',
    'gitee': f'https://gitee.com/api/v5/repos/{PROJECT}/releases/latest',
}
VERSION = r'\d{1,5}\.\d{1,5}\.\d{1,5}'


def installed_version(install):
    with (install / 'server.py').open(encoding='utf-8') as source:
        header = source.read(64 * 1024)
    match = re.search(rf'''^__version__\s*=\s*["']({VERSION})["']''', header, re.MULTILINE)
    return match[1] if match else ''


def release(source):
    req = urllib.request.Request(RELEASES[source], headers={
        'Accept': 'application/json', 'User-Agent': 'Find-Paper-PDF2zh-Updater',
    })
    try:
        with urllib.request.urlopen(req, timeout=4) as response:
            payload = json.loads(response.read(512 * 1024))
        if not isinstance(payload, dict) or payload.get('draft') or payload.get('prerelease'):
            return ''
        match = re.fullmatch(rf'v?({VERSION})', str(payload.get('tag_name', '')))
        return match[1] if match else ''
    except (OSError, ValueError):
        return ''


def version_key(version):
    return tuple(map(int, version.split('.')))


def available_update(install):
    current = installed_version(install)
    if not current or not (install / 'utils' / 'auto_update.py').is_file():
        return None
    with ThreadPoolExecutor(max_workers=2) as pool:
        updates = tuple(zip(RELEASES, pool.map(release, RELEASES)))
    valid = [(source, version) for source, version in updates
             if version and version_key(version) > version_key(current)]
    if valid:
        source, remote = max(valid, key=lambda item: version_key(item[1]))
        return current, remote, source
    return None


def install_update(install, current, remote, source):
    # Let the official updater verify the release in a staging directory.
    # A failed or cancelled download leaves the active installation intact.
    code = ('import sys; import utils.auto_update as updater; '
            'updater.get_xpi_info_from_repo = lambda *args, **kwargs: ([], None); '
            'updater.perform_update_optimized(sys.argv[1], sys.argv[2], '
            'expected_version=sys.argv[3], update_source=sys.argv[4])')
    install = install.resolve()
    with tempfile.TemporaryDirectory(prefix='find-paper-pdf2zh-release-') as directory:
        staging = Path(directory) / 'server'
        staging.mkdir()
        command = [str(install / '.venv/bin/python'), '-E', '-s', '-B', '-c', code,
                   str(staging), current, remote, source]
        with subprocess.Popen(command, cwd=install, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                              stderr=subprocess.DEVNULL, start_new_session=True) as process:
            try:
                exit_code = process.wait(timeout=180)
            except (subprocess.TimeoutExpired, KeyboardInterrupt):
                process.kill()
                raise
        if exit_code or installed_version(staging) != remote:
            raise RuntimeError('PDF2zh 更新失败，请检查网络和服务目录权限，或重新启动任务后选择暂用当前版本。')
        startup_files(staging)  # Reject incomplete upgrades before replacing any active files.
        replace_server_files(staging, install)
    if installed_version(install) != remote:
        raise RuntimeError('PDF2zh 更新失败，请检查网络和服务目录权限，或重新启动任务后选择暂用当前版本。')


def replace_server_files(staging, install):
    runtime_dirs = {'translated', 'logs', 'wenyi-runtime', 'wenyi-tasks'}
    with tempfile.TemporaryDirectory(prefix='.find-paper-update-', dir=install) as directory:
        backup = Path(directory)
        files = sorted(staging.rglob('*'), key=lambda path: path.name == 'server.py')
        changes = []
        try:
            for new_file in files:
                relative = new_file.relative_to(staging)
                top = relative.parts[0]
                if (not new_file.is_file() or top in runtime_dirs or top.startswith('.') or '-venv' in top
                        or (top == 'config' and new_file.suffix != '.example')):
                    continue
                target = install / relative
                if target.resolve() != target:
                    raise OSError('PDF2zh update target is a symbolic link')
                target.parent.mkdir(parents=True, exist_ok=True)
                previous = backup / relative
                if target.exists():
                    previous.parent.mkdir(parents=True, exist_ok=True)
                    shutil.copy2(target, previous)
                changes.append((target, previous))
                new_copy = backup / '.incoming'
                shutil.copy2(new_file, new_copy)
                os.replace(new_copy, target)
        except BaseException:
            for target, previous in reversed(changes):
                if previous.is_file():
                    os.replace(previous, target)
                else:
                    target.unlink(missing_ok=True)
            raise


class UpdatePrompt:
    def __init__(self, response_file, announce):
        self.response_file = response_file
        self.announce = announce
        self.checked = False
        self.error = None

    def __call__(self, install, status):
        if self.error:
            raise RuntimeError(self.error)
        if self.checked:
            return
        self.checked = True
        status('正在检查 PDF2zh Server 更新…')
        try:
            update = available_update(install)
        except (OSError, UnicodeError):
            return
        if not update:
            return
        current, remote, source = update
        status('等待选择是否更新 PDF2zh Server…')
        self.announce(current, remote)
        deadline = time.monotonic() + 900
        while time.monotonic() < deadline:
            try:
                decision = self.response_file.read_text(encoding='utf-8')
            except FileNotFoundError:
                time.sleep(0.2)
                continue
            if decision != 'update':
                return
            status(f'正在更新 PDF2zh Server 至 {remote}…')
            try:
                install_update(install, current, remote, source)
            except (OSError, RuntimeError, subprocess.TimeoutExpired) as error:
                self.error = str(error) if isinstance(error, RuntimeError) else '无法启动 PDF2zh 更新程序。'
                if isinstance(error, subprocess.TimeoutExpired):
                    self.error = 'PDF2zh 更新下载超时。可以重试或选择暂用当前版本。'
                raise RuntimeError(self.error) from error
            status(f'PDF2zh Server 已更新至 {remote}。')
            return
        self.error = '等待 PDF2zh 更新选择超时。请重试该任务。'
        raise RuntimeError(self.error)
