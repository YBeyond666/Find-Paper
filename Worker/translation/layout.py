"""Server-side entry points needed by an isolated PDF2zh launch."""

import ast


MISSING_UPDATER = 'PDF2zh 服务目录缺少启动所需的 update_server.py。请重新解压同一版本的完整 Server 包。'
INVALID_ENTRY = '无法读取 PDF2zh 启动脚本，请核对服务目录和 Server 文件是否完整。'


def startup_files(root):
    """Inspect without importing server code or running its update/recovery logic."""
    entry = root / 'server.py'
    try:
        tree = ast.parse(entry.read_bytes())
    except (OSError, SyntaxError, ValueError) as error:
        raise RuntimeError(INVALID_ENTRY) from error

    # Newer servers import this sibling inside the __main__ guard. Do not
    # copy arbitrary .py files, update journals, launchers or recovery data.
    for node in ast.walk(tree):
        if ((isinstance(node, ast.ImportFrom) and node.module == 'update_server')
                or (isinstance(node, ast.Import) and any(n.name == 'update_server' for n in node.names))):
            updater = root / 'update_server.py'
            if not updater.is_file() or updater.is_symlink():
                raise RuntimeError(MISSING_UPDATER)
            return (entry, updater)
    return (entry,)
