from pathlib import Path
import sys
from ..database import db_session

if getattr(sys, "frozen", False) and hasattr(sys, "_MEIPASS"):
    INIT_SQL_PATH = Path(sys._MEIPASS) / "init_pg.sql"
else:
    INIT_SQL_PATH = Path(__file__).resolve().parents[3] / "init_pg.sql"


def get_init_sql() -> str:
    if INIT_SQL_PATH.exists():
        return INIT_SQL_PATH.read_text(encoding="utf-8")
    return ""


def init_pg_schema(dsn: str) -> dict:
    import psycopg

    sql = get_init_sql()
    if not sql.strip():
        raise RuntimeError("未找到 init_pg.sql 初始化脚本")
    with psycopg.connect(dsn.strip(), connect_timeout=10) as conn:
        with conn.cursor() as cur:
            cur.execute(sql)
        conn.commit()
    return {"ok": True, "detail": "远程 PostgreSQL 连接成功，已自动检查并初始化全部数据表"}


def push_sqlite_to_pg(dsn: str) -> dict:
    import psycopg

    init_pg_schema(dsn)
    with db_session() as sconn:
        projects = [dict(r) for r in sconn.execute("SELECT * FROM projects").fetchall()]
        chapters = [dict(r) for r in sconn.execute("SELECT * FROM chapters").fetchall()]

    synced_projects = 0
    synced_chapters = 0
    with psycopg.connect(dsn.strip(), connect_timeout=15) as pconn:
        with pconn.cursor() as cur:
            for p in projects:
                cur.execute("SELECT id FROM projects WHERE title = %s", (p["title"],))
                row = cur.fetchone()
                if row is None:
                    cur.execute(
                        """
                        INSERT INTO projects (
                            title, genre, logline, outline_style, world_bible,
                            character_matrix, total_outline, volume_outlines,
                            style_fingerprint, benchmark_report_id, created_at, updated_at
                        )
                        VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s)
                        RETURNING id
                        """,
                        (
                            p["title"],
                            p["genre"],
                            p["logline"],
                            p["outline_style"],
                            p["world_bible"],
                            p["character_matrix"],
                            p["total_outline"],
                            p["volume_outlines"],
                            p["style_fingerprint"],
                            int(p.get("benchmark_report_id") or 0),
                            p["created_at"],
                            p["updated_at"],
                        ),
                    )
                    remote_pid = cur.fetchone()[0]
                else:
                    remote_pid = row[0]
                    cur.execute(
                        """
                        UPDATE projects
                        SET genre=%s, logline=%s, outline_style=%s, world_bible=%s,
                            character_matrix=%s, total_outline=%s, volume_outlines=%s,
                            style_fingerprint=%s, benchmark_report_id=%s, updated_at=%s
                        WHERE id=%s
                        """,
                        (
                            p["genre"],
                            p["logline"],
                            p["outline_style"],
                            p["world_bible"],
                            p["character_matrix"],
                            p["total_outline"],
                            p["volume_outlines"],
                            p["style_fingerprint"],
                            int(p.get("benchmark_report_id") or 0),
                            p["updated_at"],
                            remote_pid,
                        ),
                    )
                synced_projects += 1

                proj_chapters = [c for c in chapters if c["project_id"] == p["id"]]
                for c in proj_chapters:
                    cur.execute(
                        "SELECT id FROM chapters WHERE project_id=%s AND chapter_num=%s",
                        (remote_pid, c["chapter_num"]),
                    )
                    crow = cur.fetchone()
                    if crow is None:
                        cur.execute(
                            """
                            INSERT INTO chapters (
                                project_id, chapter_num, title, outline, content,
                                summary, story_day, story_location, content_hash, word_count, updated_at
                            )
                            VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s)
                            """,
                            (
                                remote_pid,
                                c["chapter_num"],
                                c["title"],
                                c["outline"],
                                c["content"],
                                c["summary"],
                                c.get("story_day") or "",
                                c.get("story_location") or "",
                                c.get("content_hash") or "",
                                c["word_count"],
                                c["updated_at"],
                            ),
                        )
                    else:
                        cur.execute(
                            """
                            UPDATE chapters
                            SET title=%s, outline=%s, content=%s, summary=%s,
                                story_day=%s, story_location=%s, content_hash=%s, word_count=%s, updated_at=%s
                            WHERE id=%s
                            """,
                            (
                                c["title"],
                                c["outline"],
                                c["content"],
                                c["summary"],
                                c.get("story_day") or "",
                                c.get("story_location") or "",
                                c.get("content_hash") or "",
                                c["word_count"],
                                c["updated_at"],
                                crow[0],
                            ),
                        )
                    synced_chapters += 1
        pconn.commit()
    return {
        "ok": True,
        "synced_projects": synced_projects,
        "synced_chapters": synced_chapters,
    }
