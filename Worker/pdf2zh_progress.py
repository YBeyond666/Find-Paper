"""Forward BabelDOC's CLI progress from a Find Paper-owned PDF2zh service."""
import json
import os
import re
import runpy
import sys
from pathlib import Path


def start_server():
    from utils import execute

    root = Path(__file__).resolve().parent
    launch_pty = getattr(execute, '_execute_with_pty', None)
    if launch_pty is not None:
        def observe(cmd, env, task_id, cols, rows):
            if task_id and re.fullmatch(r'[A-Za-z0-9_-]{1,80}', task_id):
                env = dict(env)
                paths = [str(root / 'engine-hook')]
                if env.get('PYTHONPATH'):
                    paths.append(env['PYTHONPATH'])
                env['PYTHONPATH'] = os.pathsep.join(paths)
                env['FIND_PAPER_ENGINE_PROGRESS'] = str(root / 'engine-progress' / f'{task_id}.json')
            return launch_pty(cmd, env, task_id, cols, rows)

        execute._execute_with_pty = observe
    runpy.run_path(str(root / 'server.py'), run_name='__main__')


def observe_engine(path):
    try:
        from babeldoc import main as cli
        original = cli.create_progress_handler
    except (ImportError, AttributeError):
        return

    def handler(config, *args, **kwargs):
        context, report = original(config, *args, **kwargs)

        def publish(event):
            if event.get('type') in ('progress_start', 'progress_update', 'progress_end'):
                event_path = path.with_suffix('.tmp')
                try:
                    fields = ('overall_progress', 'stage', 'stage_current', 'stage_total', 'part_index', 'total_parts')
                    event_path.write_text(json.dumps({key: event.get(key) for key in fields}), encoding='utf-8')
                    event_path.replace(path)
                except (OSError, TypeError, ValueError):
                    pass
            report(event)

        return context, publish

    cli.create_progress_handler = handler


if __name__ == '__main__':
    start_server()
elif __name__ == 'sitecustomize' and sys.argv[0] != '-c':
    if destination := os.environ.get('FIND_PAPER_ENGINE_PROGRESS'):
        observe_engine(Path(destination))
