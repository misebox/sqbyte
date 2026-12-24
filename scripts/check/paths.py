"""確認用のスクリプトが使う場所。SQBYTE で比べる sqbyte の CLI を替えられる"""
import os
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
HERE = os.path.join(ROOT, "scripts", "check")
WORK = os.path.join(ROOT, "tmp", "check")
SQLITE_DIRECTORY = os.path.join(WORK, "sqlite")
SQLITE = os.path.join(SQLITE_DIRECTORY, "sqlite3")
SQBYTE = os.environ.get("SQBYTE", os.path.join(ROOT, "zig-out", "bin", "sqbyte"))

os.makedirs(WORK, exist_ok=True)


def run_directory() -> str:
    """実行ごとの作業用ディレクトリーを WORK に作る。並行して動かしても作業用のファイルがぶつからない"""
    return tempfile.mkdtemp(prefix="run-", dir=WORK)
