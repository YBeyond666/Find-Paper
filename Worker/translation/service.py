"""Discover, check and run PDF2zh installations."""

import os
import shutil
import signal
import socket
import subprocess
import tempfile
import time
import tomllib
from contextlib import contextmanager
from pathlib import Path
from .diagnostics import report_failure
from .client import request
from .layout import startup_files
from .preflight import inspect, engine_state


SERVER = Path.home() / 'zotero-pdf2zh' / 'server'


def service_port():
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as listener:
        listener.bind(('127.0.0.1', 0))
        return listener.getsockname()[1]


def existing_service(install):
    port = 8890
    marker = install / 'launcher-port.txt'
    if marker.is_file():
        try:
            value = int(marker.read_text().strip())
            if 1 <= value <= 65535:
                port = value
        except (OSError, ValueError):
            pass
    try:
        health = request(port, '/health', timeout=1)
        if health.get('status') == 'ok' and Path(health.get('outputDir', '')).resolve() == (install / 'translated').resolve():
            return port
    except (OSError, ValueError, AttributeError, TypeError):
        pass
    return None


def translation_config(server):
    try:
        with (server / 'config' / 'config.toml').open('rb') as file:
            config = tomllib.load(file)
    except FileNotFoundError as error:
        raise RuntimeError('PDF2zh 目录中缺少 config/config.toml。请在「设置 → PDF2zh」检查路径。') from error
    except (OSError, ValueError) as error:
        raise RuntimeError('PDF2zh 配置无法读取，请检查 config/config.toml。') from error
    detail = config.get('deepseek_detail', {})
    if not isinstance(detail, dict) or not any(
        isinstance(value, str) and value.strip().lower() not in ('', 'null', 'none') and 'key' in name.casefold()
        for name, value in detail.items()
    ):
        raise RuntimeError('现有 PDF2zh 服务未保存 DeepSeek 凭据，请先检查原有翻译配置。')
    return detail


def check_environment(install):
    if install is None or not install.is_dir():
        return False, '请填写存在的 PDF2zh 服务目录。'

    issues = []
    try:
        translation_config(install)
    except RuntimeError as error:
        issues.append(str(error))
    port = existing_service(install)
    health = None
    if port:
        try:
            health = verified_health(port, install / 'translated')
        except (OSError, ValueError, RuntimeError):
            issues.append('运行中的服务无法复核，请重试。')
    errors, warnings, details = inspect(install, health)
    issues.extend(errors)
    lines = ['阻断 · ' + item for item in issues] + ['警告 · ' + item for item in warnings] + details
    return not issues, '\n'.join(lines)


def verified_health(port, expected):
    health = request(port, '/health', timeout=2)
    if (not isinstance(health, dict) or health.get('status') != 'ok'
            or not isinstance(health.get('outputDir'), str)
            or Path(health['outputDir']).resolve() != expected.resolve()):
        raise RuntimeError('PDF2zh 服务或输出目录未通过核对。')
    return health


def ensure_engine(port, expected, timeout=60):
    deadline = time.monotonic() + timeout
    while True:
        health = verified_health(port, expected)
        if engine_state(health) != 'checking':
            return
        if time.monotonic() >= deadline:
            raise RuntimeError('PDF2zh 引擎仍在自检，请稍后重试。尚未提交翻译。')
        time.sleep(0.5)


def stop_child(process):
    if process is None:
        return
    try:
        os.killpg(process.pid, signal.SIGTERM)
    except ProcessLookupError:
        pass
    deadline = time.monotonic() + 3
    while True:
        # Reap the server even if a translation subprocess is still in its group.
        process.poll()
        try:
            os.killpg(process.pid, 0)
        except ProcessLookupError:
            break
        if time.monotonic() >= deadline:
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            break
        time.sleep(0.05)
    process.wait(timeout=4)


def start_server(install, temporary, port, log):
    python = install / '.venv' / 'bin' / 'python'
    for file in (python, install / 'server.py'):
        if not file.is_file():
            raise RuntimeError('PDF2zh 目录中缺少 server.py 或可用的 .venv/bin/python。')
    for script in startup_files(install):
        shutil.copy2(script, temporary)
    shutil.copytree(install / 'utils', temporary / 'utils', ignore=shutil.ignore_patterns('__pycache__'))
    shutil.copytree(install / 'config', temporary / 'config')
    (temporary / 'translated').mkdir()
    (temporary / 'engine-progress').mkdir()
    (temporary / 'engine-hook').mkdir()
    progress_script = Path(__file__).resolve().parent.parent / 'pdf2zh_progress.py'
    shutil.copy2(progress_script, temporary / progress_script.name)
    shutil.copy2(progress_script, temporary / 'engine-hook' / 'sitecustomize.py')
    for item in ('zotero-pdf2zh-next-venv', 'zotero-pdf2zh-venv'):
        original = install / item
        if original.is_dir():
            (temporary / item).symlink_to(original, target_is_directory=True)
    paths = (python.parent, Path.home() / '.local' / 'bin', Path('/opt/homebrew/bin'), Path('/usr/local/bin'))
    env = {**os.environ, 'VIRTUAL_ENV': str(install / '.venv'),
           'PATH': os.pathsep.join([*(str(path) for path in paths), os.environ.get('PATH', '/usr/bin:/bin')]),
           'PYTHONDONTWRITEBYTECODE': '1', 'PYTHONUNBUFFERED': '1'}
    return subprocess.Popen([str(python), str(temporary / progress_script.name), '--host', '127.0.0.1',
                             '--port', str(port), '--check_update', 'false', '--skip_install', 'true'],
                            cwd=temporary, env=env, stdin=subprocess.DEVNULL, stdout=log,
                            stderr=subprocess.STDOUT, start_new_session=True)


def wait_for_server(port, process, expected):
    deadline = time.monotonic() + 60
    while time.monotonic() < deadline:
        if process.poll() is not None:
            raise RuntimeError('PDF2zh 服务在就绪前退出。请检查已有 .venv 和翻译运行环境。')
        try:
            health = request(port, '/health', timeout=2)
            if health.get('status') == 'ok' and Path(health.get('outputDir', '')).resolve() == expected:
                return
        except (OSError, ValueError, AttributeError, TypeError):
            pass
        time.sleep(0.4)
    raise RuntimeError('PDF2zh 服务 60 秒内未就绪。')


@contextmanager
def open_translation_server(install, status, diagnostic, update=None):
    if install is None:
        raise RuntimeError('请在「设置 → PDF2zh」选择翻译服务目录。')
    detail = translation_config(install)
    port = existing_service(install)
    if port:
        status('正在核对已有服务的翻译引擎…')
        ensure_engine(port, install / 'translated')
        yield port, detail, '复用已有服务', None, None
        return
    if not (install / 'zotero-pdf2zh-next-venv' / 'bin' / 'python').is_file():
        raise RuntimeError('找不到现有 pdf2zh_next 翻译环境。请先在原插件中完成一次环境初始化。')
    if update is not None:
        update(install, status)
        detail = translation_config(install)
    status('正在检查 PDF2zh 依赖与翻译引擎…')
    errors, warnings, _ = inspect(install)
    if errors:
        raise RuntimeError('PDF2zh 环境检查未通过。' + '。'.join(errors))
    if warnings:
        status('环境警告 · ' + '，'.join(warnings))
    status('正在启动独立的 PDF2zh 服务…')
    with tempfile.TemporaryDirectory(prefix='paper-inbox-') as name:
        temporary = Path(name).resolve()
        port = service_port()
        log_path = temporary / 'server.log'
        launch_mode = 'App 启动的独立服务'
        with log_path.open('wb') as log:
            process = None
            try:
                try:
                    process = start_server(install, temporary, port, log)
                    wait_for_server(port, process, temporary / 'translated')
                    ensure_engine(port, temporary / 'translated')
                except (OSError, ValueError, RuntimeError) as error:
                    raise report_failure(error, launch_mode, detail.get('deepseek_model', ''), log_path, diagnostic) from error
                yield port, detail, launch_mode, log_path, process
            finally:
                stop_child(process)
