"""Error classification and local diagnostic output."""

import os
import re
import urllib.error
from local_storage import STATE, private_write
from .layout import INVALID_ENTRY, MISSING_UPDATER


DIAGNOSTIC = STATE / '最近一次翻译诊断.txt'


class TranslationFailure(RuntimeError):
    pass


class FailedTranslationJob(TranslationFailure):
    """PDF2zh has stopped processing the task and its files can be removed."""


def error_reason(error, log_text=''):
    detail = re.sub(r'\s+', ' ', f'{error}\n{log_text}'.lower())
    if str(error) in (MISSING_UPDATER, INVALID_ENTRY):
        return str(error)
    if "no module named 'update_server'" in detail or 'no module named "update_server"' in detail:
        return 'PDF2zh 独立服务未加载 update_server.py，请核对 Server 文件和 Find Paper 版本。'
    clues = (
        (r'authenticationerror|invalid api key|\b401\b.{0,24}(?:unauthor|auth)|unauthorized.{0,24}\b401\b', 'DeepSeek 拒绝了本次翻译的身份验证。'),
        (r'insufficient.{0,15}balance|余额不足|insufficient.quota|\b402\b.{0,28}payment', 'DeepSeek 返回余额或额度不足。'),
        (r'ratelimiterror|rate limit exceeded|too many requests|\b429\b.{0,20}(?:rate|error|too many)', 'DeepSeek 返回限流，请稍后重试。'),
        (r'model.not.found|unknown model|model.{0,80}does not exist|unsupported model', 'DeepSeek 拒绝了已配置的模型名称。请核对 PDF2zh 当前使用的模型。'),
        (r'certificate.verify.failed|sslerror|tls handshake|certificate verify failed', '翻译引擎的 HTTPS 证书或 TLS 校验失败。'),
        (r'apiconnectionerror|connection error|readtimeout|connecttimeout|timed out|temporary failure in name resolution', '翻译引擎未能稳定连接 DeepSeek，请检查网络或代理。'),
        (r'no paragraphs|no text found|scannedfileerror|scanned file', 'PDF2zh 未找到可翻译的文本段落。请检查 PDF 是否为扫描件。'),
        (r'unrecognized arguments|no module named|pdf2zh_next 环境.*不可用|未找到可用的 pdf2zh_next 环境', 'PDF2zh 的翻译运行环境不兼容或缺少依赖。'),
    )
    for pattern, message in clues:
        if re.search(pattern, detail):
            return message
    for engine_message in (
        'PDF2zh 服务在就绪前退出', 'PDF2zh 服务 60 秒内未就绪', 'PDF2zh 翻译超时',
        'PDF2zh 返回的单语或双语译文不完整', 'PDF2zh 返回的文件超过大小上限',
        'PDF2zh 返回了旧测试占位文本', 'PDF2zh 引擎就绪状态异常', 'PDF2zh 返回多份同类型译文',
        '译文文件类型或大小异常', '译文文件已变化', '暂存译文校验失败', '译文结构或内容异常',
        'PDF2zh 目录中缺少', 'PDF2zh 配置无法读取', '现有 PDF2zh 服务未保存 DeepSeek 凭据',
        '找不到现有 pdf2zh_next', 'PDF2zh 引擎仍在自检', 'PDF2zh 翻译引擎环境异常',
        'BabelDOC 资源预热失败', '当前服务不支持 pdf2zh_next', 'PDF2zh 服务或输出目录未通过核对',
    ):
        if engine_message in str(error):
            return str(error)
    if isinstance(error, urllib.error.HTTPError):
        return f'PDF2zh 本地接口返回 HTTP {error.code}。'
    return 'PDF2zh 没有返回具体失败原因。'


def tail(path, limit=48000, start=0):
    if not path or not path.is_file():
        return ''
    with path.open('rb') as stream:
        stream.seek(0, os.SEEK_END)
        stream.seek(max(start, stream.tell() - limit))
        return stream.read().decode(errors='replace')


def report_failure(error, launch_mode, model='', log_path=None, diagnostic=DIAGNOSTIC, log_start=0):
    reason = error_reason(error, tail(log_path, start=log_start))
    safe_model = model if re.fullmatch(r'deepseek-[A-Za-z0-9_.-]{1,35}', model or '') else '未获取'
    notes = [f'服务方式 {launch_mode}', f'配置模型 {safe_model}', f'诊断 {reason}']
    if launch_mode == '复用已有服务':
        notes.append('可在运行 server.py 的终端查看该任务的详细日志。')
    if reason == 'PDF2zh 没有返回具体失败原因。':
        notes.append('服务未提供可安全显示的细节，无法据此判断是 DeepSeek 拒绝还是本地引擎失败。')
    try:
        private_write(diagnostic, ('\n'.join(notes) + '\n').encode())
    except OSError:
        pass
    return TranslationFailure(reason)
