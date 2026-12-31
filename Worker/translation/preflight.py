"""Local, non-billable runtime checks. Do not expose configuration or subprocess logs."""
from concurrent.futures import ThreadPoolExecutor
import json
import os
import subprocess
from pdf2zh_update import installed_version
from .layout import startup_files

# Run with the selected environment, not the embedded worker's module paths.
_PROBE = r"""
import importlib, importlib.metadata, json, sys
missing, warnings, versions = [], [], []
requirements = {}
try:
    from packaging.requirements import Requirement
    for line in sys.argv[1].splitlines():
        line = line.partition('#')[0].strip()
        if line and line[0].isalnum():
            req = Requirement(line)
            if not req.marker or req.marker.evaluate():
                requirements[req.name.lower()] = req.specifier
except (ImportError, ValueError):
    warnings.append('无法完整核对版本范围')
for dist, mod, optional in json.loads(sys.argv[2]):
    try:
        importlib.import_module(mod)
    except Exception:
        (warnings if optional else missing).append(dist + ' 无法导入')
        continue
    try:
        version = importlib.metadata.version(dist)
        versions.append(dist + ' ' + version)
        spec = requirements.get(dist.lower())
        if spec and not spec.contains(version):
            warnings.append(dist + ' ' + version + ' 超出清单范围 ' + str(spec))
    except (ValueError, importlib.metadata.PackageNotFoundError):
        warnings.append(dist + ' 版本未确认')
print(json.dumps([missing, warnings, versions]))
"""
SERVER_DEPS = [('flask', 'flask', False), ('toml', 'toml', False), ('pypdf', 'pypdf', False),
               ('PyMuPDF', 'fitz', False), ('packaging', 'packaging', False), ('psutil', 'psutil', True)]
ENGINE_DEPS = [('pdf2zh-next', 'pdf2zh_next', False), ('BabelDOC', 'babeldoc', False)]


def probe(executable, packages, requirements=''):
    if not executable.is_file() or not os.access(executable, os.X_OK):
        return ['未找到可执行的 Python'], [], []
    try:
        result = subprocess.run([str(executable), '-I', '-B', '-c', _PROBE, requirements, json.dumps(packages)],
                                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                text=True, check=True, timeout=25)
        return json.loads(result.stdout.strip().splitlines()[-1])
    except (OSError, subprocess.SubprocessError, ValueError, IndexError):
        return ['检测失败或超时，请检查环境和处理器架构'], [], []


def engine_state(health):
    runtime = health.get('nextRuntime')
    state = runtime.get('state') if isinstance(runtime, dict) else None
    engines = health.get('engines')
    if 'engines' in health and (not isinstance(engines, list) or 'pdf2zh_next' not in engines):
        raise RuntimeError('当前服务不支持 pdf2zh_next。')
    if state in ('environment-error', 'warmup-error', 'error', 'failed'):
        raise RuntimeError('PDF2zh 翻译引擎环境异常。' if state != 'warmup-error' else 'BabelDOC 资源预热失败，请检查模型资源。')
    if 'nextRuntime' not in health:
        return None  # Legacy services do not report readiness.
    if state in ('checking', 'starting', 'loading', 'warming', 'warming-up'):
        return 'checking'
    if state not in ('ready', 'external'):
        raise RuntimeError('PDF2zh 引擎就绪状态异常，尚未提交翻译。请检查服务版本和环境。')
    return state


def inspect(install, health=None):
    errors, warnings, details = [], [], []
    try:
        version = installed_version(install)
    except (OSError, ValueError):
        version = ''
    if health:
        active = str(health.get('version') or '未知')[:32]
        details.append('运行中 · PDF2zh ' + active)
        if version and active != version:
            warnings.append('目录版本为 ' + version + '，请核对运行中的服务')
        try:
            state = engine_state(health)
            label = {'ready': '已就绪', 'checking': '自检中', 'external': '外部环境'}.get(state, '未报告就绪状态')
            details.append('翻译引擎 · ' + label)
            if state != 'ready':
                warnings.append('运行中引擎尚未确认就绪')
        except RuntimeError as exc:
            errors.append(str(exc))
    else:
        details.append('未启动 · PDF2zh ' + (version or '版本未知'))
        try:
            startup_files(install)
        except RuntimeError as exc:
            errors.append(str(exc))
        if not (install / 'utils' / 'execute.py').is_file():
            errors.append('缺少 utils/execute.py')
    requirements = ''
    try:
        with (install / 'requirements.txt').open(encoding='utf-8') as source:
            requirements = source.read(16384)
    except (OSError, ValueError):
        warnings.append('缺少可读的依赖清单，仅检测模块和已装版本')
    with ThreadPoolExecutor(max_workers=2) as pool:
        checks = [('服务', pool.submit(probe, install / '.venv/bin/python', SERVER_DEPS, requirements)),
                  ('引擎', pool.submit(probe, install / 'zotero-pdf2zh-next-venv/bin/python', ENGINE_DEPS, ''))]
    for name, check in checks:
        missing, notes, versions = check.result()
        target = warnings if health else errors
        target.extend(name + ' · ' + item for item in missing)
        warnings.extend(name + ' · ' + item for item in notes)
        if versions:
            details.append(name + ' · ' + '、'.join(versions))
    return errors, warnings, details
