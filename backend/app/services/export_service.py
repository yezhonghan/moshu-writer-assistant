import re
from pathlib import Path
from .. import config as _app_config
from ..database import db_session


def _projects_dir() -> Path:
    """Resolve PROJECTS_DIR dynamically so test overrides on app.config take effect."""
    return Path(_app_config.PROJECTS_DIR)


def _safe_slug(name: str) -> str:
    cleaned = re.sub(r'[\\/:*?"<>|\s]+', "_", name.strip())
    return cleaned[:40] or "novel"


def sync_project_markdown(project_id: int) -> Path:
    with db_session() as conn:
        project = conn.execute("SELECT * FROM projects WHERE id = ?", (project_id,)).fetchone()
        if not project:
            raise ValueError(f"Project {project_id} not found")
        chapters = conn.execute(
            "SELECT * FROM chapters WHERE project_id = ? ORDER BY chapter_num ASC",
            (project_id,),
        ).fetchall()

    proj_dir = _projects_dir() / f"{project['id']}_{_safe_slug(project['title'])}"
    chapters_dir = proj_dir / "chapters"
    proj_dir.mkdir(parents=True, exist_ok=True)
    chapters_dir.mkdir(parents=True, exist_ok=True)

    meta_md = (
        f"# {project['title']}\n\n"
        f"- **题材**：{project['genre']}\n"
        f"- **大纲流派**：{project['outline_style']}\n"
        f"- **核心梗 / 立项简介**：{project['logline']}\n"
        f"- **更新时间**：{project['updated_at']}\n"
    )
    (proj_dir / "00_立项信息.md").write_text(meta_md, encoding="utf-8")
    (proj_dir / "01_世界观设定集.md").write_text(project["world_bible"] or "", encoding="utf-8")
    (proj_dir / "02_人物卡与关系网.md").write_text(project["character_matrix"] or "", encoding="utf-8")
    (proj_dir / "03_天地双线总纲.md").write_text(project["total_outline"] or "", encoding="utf-8")
    (proj_dir / "04_分卷故事卡与细纲.md").write_text(project["volume_outlines"] or "", encoding="utf-8")
    (proj_dir / "05_文风指纹与禁忌.md").write_text(project["style_fingerprint"] or "", encoding="utf-8")

    full_book_parts = [f"# {project['title']}\n\n{project['logline'] or ''}\n"]
    for ch in chapters:
        ch_title = _safe_slug(ch["title"] or f"第{ch['chapter_num']}章")
        ch_file = chapters_dir / f"第{ch['chapter_num']:04d}章_{ch_title}.md"
        ch_body = (
            f"# 第 {ch['chapter_num']} 章 {ch['title']}\n\n"
            f"## 剧情记忆摘要\n{ch['summary'] or '（暂无）'}\n\n"
            f"## 本章章纲\n{ch['outline'] or '（暂无）'}\n\n"
            f"## 正文\n{ch['content'] or ''}\n"
        )
        ch_file.write_text(ch_body, encoding="utf-8")
        if (ch["content"] or "").strip():
            full_book_parts.append(f"第 {ch['chapter_num']} 章 {ch['title']}\n\n{ch['content'].strip()}\n")

    (proj_dir / f"{_safe_slug(project['title'])}_全本合集.txt").write_text(
        "\n\n".join(full_book_parts), encoding="utf-8"
    )
    return proj_dir


def export_project_epub(project_id: int) -> Path:
    from ebooklib import epub

    with db_session() as conn:
        project = conn.execute("SELECT * FROM projects WHERE id = ?", (project_id,)).fetchone()
        if not project:
            raise ValueError(f"Project {project_id} not found")
        chapters = conn.execute(
            "SELECT * FROM chapters WHERE project_id = ? ORDER BY chapter_num ASC",
            (project_id,),
        ).fetchall()

    book = epub.EpubBook()
    book.set_identifier(f"moshu-project-{project['id']}")
    book.set_title(project["title"])
    book.set_language("zh-CN")
    book.add_author("墨枢作家助手")

    epub_chapters = []
    for ch in chapters:
        c = epub.EpubHtml(
            title=f"第 {ch['chapter_num']} 章 {ch['title']}",
            file_name=f"chap_{ch['chapter_num']:04d}.xhtml",
            lang="zh-CN",
        )
        paras = "".join(
            f"<p>{p.strip()}</p>" for p in (ch["content"] or "").splitlines() if p.strip()
        )
        c.content = f"<h1>第 {ch['chapter_num']} 章 {ch['title']}</h1>{paras or '<p>（待写）</p>'}"
        book.add_item(c)
        epub_chapters.append(c)

    book.toc = tuple(epub_chapters)
    book.add_item(epub.EpubNcx())
    book.add_item(epub.EpubNav())
    book.spine = ["nav"] + epub_chapters

    proj_dir = _projects_dir() / f"{project['id']}_{_safe_slug(project['title'])}"
    proj_dir.mkdir(parents=True, exist_ok=True)
    out_path = proj_dir / f"{_safe_slug(project['title'])}.epub"
    epub.write_epub(str(out_path), book, {})
    return out_path
