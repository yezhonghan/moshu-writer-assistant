# -*- coding: utf-8 -*-
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tests._test_helpers import IsolatedDbTestCase, database
from app.routers.writer import _compute_outline_gate_warning
class TestOutlineGateWarning(IsolatedDbTestCase):
    def test_warns_when_missing_volume_and_next_outline(self):
        now = "2026-12-31T00:00:00"
        with database.db_session() as c:
            pid = int(c.execute("INSERT INTO projects (title, genre, logline, total_outline, volume_outlines, created_at, updated_at) VALUES (?,?,?,?,?,?,?)", ("_ogw_t1", "悬疑", "t", "", "", now, now)).lastrowid)
            ch1 = int(c.execute("INSERT INTO chapters (project_id, chapter_num, title, outline, content, updated_at) VALUES (?,?,?,?,?,?)", (pid, 1, "ch1", "ok", "", now)).lastrowid)
            c.commit()
        w = _compute_outline_gate_warning(pid, ch1, "expand_outline")
        self.assertIsNotNone(w)
        self.assertIn("卷纲", w)
        self.assertIn("总纲", w)
        self.assertIn("第 2 章", w)
        self.assertIsNone(_compute_outline_gate_warning(pid, ch1, "beat_sheet"))
        self.assertIsNone(_compute_outline_gate_warning(None, None, "expand_outline"))
    def test_no_warning_when_complete(self):
        now = "2026-12-31T00:00:00"
        with database.db_session() as c:
            pid = int(c.execute("INSERT INTO projects (title, genre, logline, total_outline, volume_outlines, created_at, updated_at) VALUES (?,?,?,?,?,?,?)", ("_ogw_t2", "修仙", "t", "tot", "vol", now, now)).lastrowid)
            ch1 = int(c.execute("INSERT INTO chapters (project_id, chapter_num, title, outline, content, updated_at) VALUES (?,?,?,?,?,?)", (pid, 1, "ch1", "ok", "", now)).lastrowid)
            c.execute("INSERT INTO chapters (project_id, chapter_num, title, outline, content, updated_at) VALUES (?,?,?,?,?,?)", (pid, 2, "ch2", "ok2", "", now))
            c.commit()
        self.assertIsNone(_compute_outline_gate_warning(pid, ch1, "expand_outline"))
if __name__ == "__main__": unittest.main()
