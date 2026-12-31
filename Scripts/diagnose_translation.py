import base64
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from unittest.mock import patch

import toml
import translator


HOOK = '''
import json
import os
import httpx

def substitute(request):
    if request.url.host != 'api.deepseek.com':
        return None
    with open(os.environ['PAPER_INBOX_FAKE_CALLS'], 'a', encoding='utf-8') as handle:
        handle.write('Reached originally configured provider with test interceptor\\n')
    return httpx.Response(200, request=request, json={
        'id': 'test', 'object': 'chat.completion', 'created': 1, 'model': 'deepseek-v4-flash',
        'choices': [{'index': 0, 'message': {'role': 'assistant', 'content': '这是一段供本地验证的翻译。'},
                     'finish_reason': 'stop'}],
        'usage': {'prompt_tokens': 10, 'completion_tokens': 8, 'total_tokens': 18},
    })

original_send = httpx.Client.send
original_async = httpx.AsyncClient.send
def send(self, request, *args, **kwargs):
    result = substitute(request)
    return result if result is not None else original_send(self, request, *args, **kwargs)
async def send_async(self, request, *args, **kwargs):
    result = substitute(request)
    return result if result is not None else await original_async(self, request, *args, **kwargs)
httpx.Client.send = send
httpx.AsyncClient.send = send_async
'''


def main():
    with tempfile.TemporaryDirectory(prefix='paper-inbox-failure-test-') as name:
        root = Path(name).resolve()
        test_home = root / 'mock-home'
        assets = test_home / '.cache' / 'babeldoc'
        assets.mkdir(parents=True)
        for folder in ('cmap', 'fonts', 'models', 'tiktoken'):
            source_assets = Path.home() / '.cache' / 'babeldoc' / folder
            if source_assets.is_dir():
                shutil.copytree(source_assets, assets / folder)
        install = root / 'fixture-install'
        install.mkdir()
        for name in ('server.py',): shutil.copy2(translator.SERVER / name, install)
        for name in ('config', 'utils'): shutil.copytree(translator.SERVER / name, install / name)
        for name in ('.venv', 'zotero-pdf2zh-next-venv'):
            (install / name).symlink_to(translator.SERVER / name, target_is_directory=True)
        config_path = install / 'config' / 'config.toml'
        doc = toml.load(str(config_path))
        detail = doc['deepseek_detail']
        detail['deepseek_api_key'] = 'local-fixture-no-real-provider-key'
        config_path.write_text(toml.dumps(doc))
        shim = root / 'test-interceptor'
        shim.mkdir()
        (shim / 'sitecustomize.py').write_text(HOOK)
        markers = root / 'provider-reached.txt'
        script = install / 'utils' / 'execute.py'
        source = script.read_text()
        needle = '    final_cmd = prepare_deepseek_runtime_command(final_cmd, final_env)'
        assert needle in source
        script.write_text(source.replace(needle, f"    final_env['PYTHONPATH'] = {str(shim)!r}\n"
                                                 f"    final_env['PAPER_INBOX_FAKE_CALLS'] = {str(markers)!r}\n" + needle))
        pdf = root / 'fixture.pdf'
        if len(sys.argv) > 1:
            from pypdf import PdfReader, PdfWriter
            source = PdfReader(sys.argv[1])
            writer = PdfWriter()
            for page in source.pages if '--full' in sys.argv else source.pages[:2]:
                writer.add_page(page)
            writer.write(pdf)
            print('Diagnostic pages:', len(writer.pages), '/', len(source.pages), flush=True)
        else:
            subprocess.run([str(install / 'zotero-pdf2zh-next-venv/bin/python'), '-B', '-c',
                        'import fitz,sys\nd=fitz.open()\np=d.new_page()\n'
                        'p.insert_textbox(fitz.Rect(90,100,500,400), "Research methods and measurements. " * 30, fontsize=12)\n'
                        'd.save(sys.argv[1])', str(pdf)], check=True)
        temporary = root / 'run'
        temporary.mkdir()
        port = translator.service_port()
        with (temporary / 'server.log').open('wb') as log:
            with patch.dict(os.environ, {'HOME': str(test_home)}):
                process = translator.start_server(install, temporary, port, log)
            try:
                translator.wait_for_server(port, process, temporary / 'translated')
                if '--app' in sys.argv:
                    try:
                        translator.translate_on_server(port, pdf.read_bytes(), 'dual', lambda *_, **__: None, detail)
                    except translator.TranslationFailure as error:
                        assert '旧测试占位文本' in str(error)
                    else:
                        raise AssertionError('An output containing test text was accepted')
                    assert markers.exists(), 'the local DeepSeek interceptor was not invoked'
                    assert (test_home / '.cache' / 'pdf2zh_next' / 'cache.v1.db').is_file()
                    print('App rejected test output and the simulated translator used only the test cache', flush=True)
                    return
                payload = {
                    'fileName': 'original.pdf', 'fileContent': base64.b64encode(pdf.read_bytes()).decode('ascii'),
                    'asyncJob': True, 'engine': 'pdf2zh_next', 'next_service': 'deepseek',
                    'sourceLang': 'en', 'targetLang': 'zh-CN', 'dualMode': 'LR',
                    'mono': False, 'dual': True, 'noMono': True, 'noDual': False, 'disableGlossary': True,
                    'llm_api': {'extraData': {k: v for k, v in detail.items() if k.startswith('deepseek_') and 'api_key' not in k}},
                }
                initial = translator.request(port, '/translate', payload)
                print('Accepted:', initial.get('status'), flush=True)
                deadline = time.monotonic() + 85
                while time.monotonic() < deadline:
                    history = translator.request(port, '/api/history')['history']
                    if history:
                        keys = ('status', 'error', 'fileList')
                        print(json.dumps({k:history[0].get(k) for k in keys}, ensure_ascii=False), flush=True)
                        break
                    time.sleep(1.3)
                print('Mocked provider reached:', markers.exists(), flush=True)
            finally:
                translator.stop_child(process)
                if '--app' not in sys.argv or sys.exc_info()[0]:
                    for line in (temporary / 'server.log').read_text(errors='replace').splitlines()[-98:]:
                        print(line.replace('local-fixture-no-real-provider-key', '[test token omitted]')[:420])


if __name__ == '__main__':
    main()
