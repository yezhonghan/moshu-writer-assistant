"""Shared test isolation helpers for moshu-writer-assistant backend tests.

Ensures `MOSHU_DATA_DIR` points to an auto-cleaned temporary directory before
`app.config` is imported, and provides `IsolatedDbTestCase` so every DB test
gets an isolated temporary SQLite database, `DATA_DIR`, and `PROJECTS_DIR`
without ever touching `backend/data/`.
"""

import atexit
import os
from pathlib import Path
import shutil
import sys
import tempfile
import unittest

BACKEND_DIR = Path(__file__).resolve().parents[1]
if str(BACKEND_DIR) not in sys.path:
    sys.path.insert(0, str(BACKEND_DIR))

_SESSION_TMP_ROOT = Path(tempfile.mkdtemp(prefix="moshu_test_root_"))
os.environ.setdefault("MOSHU_DATA_DIR", str(_SESSION_TMP_ROOT))


def _cleanup_session_tmp_root() -> None:
    shutil.rmtree(_SESSION_TMP_ROOT, ignore_errors=True)


atexit.register(_cleanup_session_tmp_root)

from app import config, database  # noqa: E402


class IsolatedDbTestCase(unittest.TestCase):
    """Base TestCase isolating DB_PATH, DATA_DIR, PROJECTS_DIR, and runtime caches."""

    db_filename: str = "test_moshu.db"

    def setUp(self) -> None:
        from app.services.fanqie_font_decoder import clear_dynamic_font_cache
        from app.services.llm_service import invalidate_settings_cache

        invalidate_settings_cache()
        clear_dynamic_font_cache()
        self._tmpdir = tempfile.TemporaryDirectory()
        tmp_root = Path(self._tmpdir.name)
        self._orig_db_path = database.DB_PATH
        self._orig_cfg_db_path = config.DB_PATH
        self._orig_data_dir = config.DATA_DIR
        self._orig_projects_dir = config.PROJECTS_DIR

        tmp_data = tmp_root / "data"
        tmp_projects = tmp_data / "projects"
        tmp_data.mkdir(parents=True, exist_ok=True)
        tmp_projects.mkdir(parents=True, exist_ok=True)
        tmp_db = tmp_data / self.db_filename

        config.DATA_DIR = tmp_data
        config.PROJECTS_DIR = tmp_projects
        config.DB_PATH = tmp_db
        database.DB_PATH = tmp_db
        database.init_db()

    def tearDown(self) -> None:
        from app.services.fanqie_font_decoder import clear_dynamic_font_cache
        from app.services.llm_service import invalidate_settings_cache
        from app.services.trend_deconstruct_service import TREND_JOBS

        invalidate_settings_cache()
        clear_dynamic_font_cache()
        TREND_JOBS.clear()
        database.DB_PATH = self._orig_db_path
        config.DB_PATH = self._orig_cfg_db_path
        config.DATA_DIR = self._orig_data_dir
        config.PROJECTS_DIR = self._orig_projects_dir
        self._tmpdir.cleanup()
