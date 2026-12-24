import json
import re
from datetime import datetime
from typing import Optional
from fastapi import APIRouter, File, Form, HTTPException, UploadFile
from pydantic import BaseModel, Field
from ..database import db_session
from ..models import FormulaExtractRequest, RagDeepAnalyzeRequest, RagSearchRequest
from ..services.json_utils import parse_json_robust
from ..services.llm_service import chat_completion
from ..services.rag_service import (
    AVAILABLE_TAGS,
    SEARCH_DIMENSIONS,
    cancel_job,
    deep_analyze_book,
    get_chunk_context,
    get_job_status,
    ingest_novel,
    invalidate_rag_cache,
    macro_analyze_book,
    search_chunks,
    start_deep_analyze_all_job,
    start_ingest_job,
)

router = APIRouter(prefix="/api/rag", tags=["rag"])


@router.get("/tags")
def list_available_tags():
    return {"tags": AVAILABLE_TAGS}


@router.get("/dimensions")
def list_search_dimensions():
    return {"dimensions": SEARCH_DIMENSIONS}


@router.get("/books")
def list_books():
    with db_session() as conn:
        rows = conn.execute("SELECT * FROM rag_books ORDER BY created_at DESC").fetchall()
    return [dict(r) for r in rows]


@router.get("/books/{book_id}/chunks")
def list_book_chunks(book_id: int, limit: int = 50, offset: int = 0):
    with db_session() as conn:
        rows = conn.execute(
            """
            SELECT id, book_id, volume_title, chapter_title, chunk_index, content,
                   summary, tags, narrative_role, dialogue_ratio, avg_sentence_len,
                   action_density, char_count, dimensions_json
            FROM rag_chunks
            WHERE book_id = ?
            ORDER BY chunk_index ASC
            LIMIT ? OFFSET ?
            """,
            (book_id, limit, offset),
        ).fetchall()
    result = []
    for r in rows:
        item = dict(r)
        item["tags"] = json.loads(item["tags"] or "[]")
        try:
            item["dimensions"] = json.loads(item.pop("dimensions_json", "{}") or "{}")
        except Exception:
            item["dimensions"] = {}
        result.append(item)
    return result


@router.get("/chunks/{chunk_id}/context")
def fetch_chunk_context(chunk_id: int, window: int = 1):
    items = get_chunk_context(chunk_id, window=max(1, min(window, 3)))
    if not items:
        raise HTTPException(status_code=404, detail="切片不存在")
    return {"chunks": items}


@router.post("/import")
async def import_novel(
    file: UploadFile = File(...),
    title: str = Form(""),
    author: str = Form(""),
    auto_tag: bool = Form(False),
    overwrite: bool = Form(False),
    async_job: bool = Form(False),
):
    raw_bytes = await file.read()
    if not raw_bytes:
        raise HTTPException(status_code=400, detail="上传文件为空")
    file_name = file.filename or "novel.txt"
    book_title = title.strip() or file_name.rsplit(".", 1)[0]

    if async_job:
        job_id = start_ingest_job(
            title=book_title,
            author=author.strip(),
            file_name=file_name,
            raw_bytes=raw_bytes,
            auto_tag=auto_tag,
            overwrite=overwrite,
        )
        return {"job_id": job_id, "async": True}

    try:
        return await ingest_novel(
            title=book_title,
            author=author.strip(),
            file_name=file_name,
            raw_bytes=raw_bytes,
            auto_tag=auto_tag,
            overwrite=overwrite,
        )
    except Exception as exc:
        raise HTTPException(status_code=400, detail=f"导入失败: {exc}")


@router.get("/jobs/{job_id}")
def get_import_job(job_id: str):
    job = get_job_status(job_id)
    if not job:
        raise HTTPException(status_code=404, detail="任务不存在")
    return job


@router.post("/jobs/{job_id}/cancel")
def cancel_rag_job(job_id: str):
    ok = cancel_job(job_id)
    if not ok:
        raise HTTPException(status_code=404, detail="任务不存在")
    return {"ok": True}


@router.post("/books/{book_id}/deep-analyze")
async def trigger_deep_analyze(book_id: int, payload: RagDeepAnalyzeRequest):
    try:
        return await deep_analyze_book(book_id, max_chunks=payload.max_chunks)
    except Exception as exc:
        raise HTTPException(status_code=400, detail=f"拆书分析失败: {exc}")


@router.post("/books/{book_id}/deep-analyze-all")
async def trigger_deep_analyze_all(book_id: int):
    try:
        job_id = start_deep_analyze_all_job(book_id)
        return {"job_id": job_id, "async": True}
    except Exception as exc:
        raise HTTPException(status_code=400, detail=f"启动全本拆书失败: {exc}")


@router.post("/books/{book_id}/macro-analyze")
async def trigger_macro_analyze(book_id: int):
    try:
        return await macro_analyze_book(book_id)
    except Exception as exc:
        raise HTTPException(status_code=400, detail=f"全书拆书报告生成失败: {exc}")


class PromoteRagBenchmarkRequest(BaseModel):
    project_id: Optional[int] = None


@router.post("/books/{book_id}/promote-benchmark")
def promote_rag_book_benchmark(book_id: int, payload: Optional[PromoteRagBenchmarkRequest] = None):
    from ..services.trend_deconstruct_service import promote_rag_book_to_benchmark

    try:
        return promote_rag_book_to_benchmark(
            book_id,
            project_id=payload.project_id if payload else None,
        )
    except ValueError as exc:
        raise HTTPException(status_code=404, detail=str(exc))
    except Exception as exc:
        raise HTTPException(status_code=400, detail=f"同步为对标模板失败: {exc}")


@router.delete("/books/{book_id}")
def delete_book(book_id: int):
    from ..services.cloud_sync_service import record_sync_tombstone

    with db_session() as conn:
        brow = conn.execute("SELECT title FROM rag_books WHERE id = ?", (book_id,)).fetchone()
        if not brow:
            raise HTTPException(status_code=404, detail="书目不存在")
        conn.execute("DELETE FROM rag_books WHERE id = ?", (book_id,))
        conn.execute("DELETE FROM rag_chunks_fts WHERE book_id = ?", (book_id,))
        record_sync_tombstone(conn, "rag_book", str(brow["title"] or ""))
    invalidate_rag_cache()
    return {"ok": True}


@router.post("/search")
async def search_rag(payload: RagSearchRequest):
    results = await search_chunks(
        query=payload.query,
        book_ids=payload.book_ids,
        tags=payload.tags,
        style_filter=payload.style_filter,
        dimension=payload.dimension,
        expand_query=payload.expand_query,
        use_ai_expand=payload.use_ai_expand,
        mmr_dedup=payload.mmr_dedup,
        top_k=payload.top_k,
    )
    return {"results": results}


# --- Trope Formula Extractor & Library ---

@router.get("/formulas")
def list_formulas():
    with db_session() as conn:
        rows = conn.execute("SELECT * FROM trope_formulas ORDER BY id DESC").fetchall()
    res = []
    for r in rows:
        item = dict(r)
        item["tags"] = json.loads(item["tags"] or "[]")
        res.append(item)
    return res


@router.post("/extract-formula")
async def extract_formula(payload: "FormulaExtractRequest"):
    import re
    from datetime import datetime
    from ..services.moshu_service import build_formula_extract_messages
    from ..services.llm_service import chat_completion

    placeholders = ",".join("?" for _ in payload.chunk_ids)
    with db_session() as conn:
        rows = conn.execute(
            f"""
            SELECT c.content, b.title AS book_title
            FROM rag_chunks c
            JOIN rag_books b ON c.book_id = b.id
            WHERE c.id IN ({placeholders})
            """,
            payload.chunk_ids,
        ).fetchall()
    if not rows:
        raise HTTPException(status_code=404, detail="未找到选中的切片")

    snippets_text = "\n\n---\n\n".join(r["content"] for r in rows)
    # P2-4: build_formula_extract_messages 内部会静默截到 4000 字。这里先做均匀抽样，
    # 让首尾与中段都有代表进入提示词，避免只有前几段被看见而用户毫不知情。
    if len(snippets_text) > 3600:
        head = snippets_text[:1800]
        tail = snippets_text[-1800:]
        snippets_text = f"{head}\n\n……[中间略去约 {len(snippets_text) - 3600} 字]……\n\n{tail}"
    source_books = ", ".join(sorted({r["book_title"] for r in rows}))
    messages = build_formula_extract_messages(snippets_text)
    raw = await chat_completion(
        messages,
        temperature=0.35,
        use_fast=True,
        json_mode=True,
        scene="rag.extract_formula",
        scene_detail=source_books[:80],
    )
    data = parse_json_robust(raw, expect_array=False)
    if not isinstance(data, dict):
        raise HTTPException(status_code=400, detail="未能解析出桥段公式")

    now = datetime.now().isoformat(timespec="seconds")
    title = payload.title.strip() or str(data.get("title", "通用桥段公式"))
    category = str(data.get("category", "爽点桥段"))
    steps_md = str(data.get("steps_md", "")).strip()
    # P2-4: 拒绝空骨架入库，避免公式库里堆积无效条目。
    if not steps_md:
        raise HTTPException(status_code=422, detail="AI 未能提炼出有效的桥段骨架（steps_md 为空），请重试或换一组切片")
    tags = data.get("tags", [])
    if not isinstance(tags, list):
        tags = []

    from ..services.cloud_sync_service import clear_sync_tombstone

    with db_session() as conn:
        cur = conn.execute(
            """
            INSERT INTO trope_formulas (title, category, source_book, steps_md, tags, created_at)
            VALUES (?, ?, ?, ?, ?, ?)
            """,
            (title, category, source_books, steps_md, json.dumps(tags, ensure_ascii=False), now),
        )
        clear_sync_tombstone(conn, "trope_formula", title)
        row = conn.execute("SELECT * FROM trope_formulas WHERE id = ?", (cur.lastrowid,)).fetchone()
    item = dict(row)
    item["tags"] = json.loads(item["tags"] or "[]")
    return item


@router.delete("/formulas/{formula_id}")
def delete_formula(formula_id: int):
    from ..services.cloud_sync_service import record_sync_tombstone

    with db_session() as conn:
        frow = conn.execute("SELECT title FROM trope_formulas WHERE id = ?", (formula_id,)).fetchone()
        if not frow:
            raise HTTPException(status_code=404, detail="公式不存在")
        conn.execute("DELETE FROM trope_formulas WHERE id = ?", (formula_id,))
        record_sync_tombstone(conn, "trope_formula", str(frow["title"] or ""))
    return {"ok": True}


class FuseBooksRequest(BaseModel):
    book_ids: list[int] = Field(default_factory=list, max_length=5)
    report_ids: list[int] = Field(default_factory=list, max_length=5)
    extra_focus: str = ""


@router.post("/fuse-books")
async def fuse_books(payload: FuseBooksRequest):
    from ..services.trend_deconstruct_service import _repair_and_parse_json_obj

    total_selected = len(payload.book_ids) + len(payload.report_ids)
    if total_selected < 2 or total_selected > 5:
        raise HTTPException(status_code=400, detail="请至少选择 2 本、最多 5 本参考书或榜单拆书作品进行融合")

    book_snippets: list[str] = []
    source_titles: list[str] = []

    with db_session() as conn:
        if payload.book_ids:
            placeholders = ",".join("?" for _ in payload.book_ids)
            books = conn.execute(
                f"SELECT id, title, author, book_report FROM rag_books WHERE id IN ({placeholders})",
                payload.book_ids,
            ).fetchall()
            book_map = {int(b["id"]): b for b in books}
            for bid in payload.book_ids:
                book = book_map.get(int(bid))
                if not book:
                    continue
                # Priority: pick opening + climax/thrill highlight chunks rather than blind first 3 chunks
                opening_chunks = conn.execute(
                    """
                    SELECT chapter_title, summary, content, tags
                    FROM rag_chunks
                    WHERE book_id = ?
                    ORDER BY chunk_index ASC
                    LIMIT 2
                    """,
                    (book["id"],),
                ).fetchall()
                peak_chunks = conn.execute(
                    """
                    SELECT chapter_title, summary, content, tags
                    FROM rag_chunks
                    WHERE book_id = ? AND chunk_index >= 2
                    ORDER BY CASE WHEN summary != '' THEN 0 ELSE 1 END ASC, action_density DESC, dialogue_ratio DESC
                    LIMIT 3
                    """,
                    (book["id"],),
                ).fetchall()
                chunks = list(opening_chunks) + list(peak_chunks)
                sample_text = "\n".join(
                    f"  - [{c['chapter_title']}] {c['summary'] or c['content'][:320]}"
                    for c in chunks
                )
                rep_extra = ""
                if book["book_report"]:
                    try:
                        br = json.loads(book["book_report"])
                        if isinstance(br, dict):
                            rep_parts = []
                            if br.get("story_overview"):
                                rep_parts.append(f"核心概述：{str(br['story_overview'])[:260]}")
                            if br.get("plot_and_pacing"):
                                rep_parts.append(f"节奏爽点：{str(br['plot_and_pacing'])[:260]}")
                            if br.get("world_bible"):
                                rep_parts.append(f"世界观机制：{str(br['world_bible'])[:260]}")
                            if rep_parts:
                                rep_extra = "\n  - 全书拆解精华：" + " | ".join(rep_parts)
                    except Exception:
                        rep_extra = f"\n  - 全书拆解摘要：{(book['book_report'] or '')[:450]}"
                book_snippets.append(
                    f"【参考书库·高置信度全文】《{book['title']}》（{book['author'] or '未知作者'}）:\n{sample_text}{rep_extra}"
                )
                source_titles.append(book["title"])

        if payload.report_ids:
            placeholders = ",".join("?" for _ in payload.report_ids)
            reports = conn.execute(
                f"SELECT * FROM book_deconstruct_reports WHERE id IN ({placeholders})",
                payload.report_ids,
            ).fetchall()
            rep_map = {int(r["id"]): r for r in reports}
            for rid in payload.report_ids:
                rec = rep_map.get(int(rid))
                if not rec:
                    continue
                plat_lbl = "起点" if rec["platform"] == "qidian" else "番茄" if rec["platform"] == "fanqie" else "榜单"
                parts = []
                if rec["synopsis"]:
                    parts.append(f"  - 简介：{rec['synopsis'][:220]}")
                if rec["report_json"]:
                    try:
                        rep = json.loads(rec["report_json"])
                        if rep.get("summary_verdict"):
                            parts.append(f"  - 核心商业判断：{rep['summary_verdict']}")
                        pkg = rep.get("commercial_packaging") or {}
                        if pkg.get("logline") or pkg.get("goldfinger_loop"):
                            parts.append(f"  - 卖点与金手指：{pkg.get('logline', '')} | {pkg.get('goldfinger_grade', '')} {pkg.get('goldfinger_loop', '')}")
                        wc = rep.get("world_and_characters") or {}
                        if wc.get("protagonist_profile") or wc.get("world_hook"):
                            parts.append(f"  - 人设与世界观：{wc.get('protagonist_profile', '')} | {wc.get('world_hook', '')}")
                        pacing = rep.get("pacing_and_expectation") or {}
                        if pacing.get("climax_cycle"):
                            parts.append(f"  - 节奏周期：{pacing.get('climax_cycle', '')}")
                        formulas = rep.get("reusable_formulas") or []
                        if formulas:
                            parts.append(f"  - 可复用公式：{'；'.join(str(x) for x in formulas[:2])}")
                    except Exception:
                        pass
                sample_text = "\n".join(parts) if parts else "  - （榜单热门作品）"
                s_mode = rec["source_mode"] or ""
                conf_tag = (
                    "高置信度·全文实拆"
                    if s_mode == "local_rag_fulltext"
                    else "中置信度·免费章实拆"
                    if s_mode == "online_free_chapters"
                    else "低置信度·元数据推演（仅参考题材与卖点切口，勿照搬推演细节）"
                )
                book_snippets.append(
                    f"【{plat_lbl}拆书·{conf_tag}·已拆前{rec['chapters_analyzed']}章】《{rec['title']}》（{rec['author'] or '未知作者'} · {rec['category'] or '未分类'}）:\n{sample_text}"
                )
                source_titles.append(rec["title"])

    if len(book_snippets) < 2:
        raise HTTPException(status_code=400, detail="有效样本不足 2 本，请重新勾选")

    joined = "\n\n".join(book_snippets)
    focus_line = f"\n作者额外融合偏好：{payload.extra_focus.strip()}" if payload.extra_focus.strip() else ""
    messages = [
        {
            "role": "system",
            "content": (
                "你是起点/番茄金牌策划编辑，擅长「七分八股三分创新」的多书杂交选题。\n"
                "请将用户选中的多本参考书/榜单拆书作品的核心爽点、世界观规则、金手指机制或人物张力进行化学杂交，输出 3 套差异化新书立项方案。\n"
                "注意：若样本同时包含「全文实拆」与「元数据推演」，请优先以全文实拆样本的真实节奏与金手指闭环为骨架，仅提取元数据推演样本的题材与卖点切口。\n"
                "严格输出合法 JSON：\n"
                '{"proposals":[{"title":"书名","genre":"题材流派","logline":"一句话核心卖点","goldfinger":"金手指/系统/外挂设计","conflict":"核心人物关系与前期矛盾","fusion_notes":"融合拆解（说明分别借用了哪本书的什么元素以及创新点）","viability_score":85,"risk_audit":"潜在题材冲突排雷与中后期崩盘预防建议"}]}'
            ),
        },
        {
            "role": "user",
            "content": f"请融合以下作品生成 3 套差异化新书选题：{focus_line}\n\n{joined}",
        },
    ]
    from ..services.task_manager import tracked_task_context

    async with tracked_task_context(
        task_type="fuse_books",
        title=f"多本融合选题：{' + '.join(source_titles)[:45]}",
        detail="正在杂交多本爆款基因生成 3 套差异化立项方案...",
        done_detail="多本融合方案已生成并存入融合历史",
    ):
        raw = await chat_completion(
            messages,
            temperature=0.75,
            tier="architect",
            scene="rag.fuse_books",
            scene_detail=" + ".join(source_titles)[:80],
        )
        if not raw or not raw.strip():
            raw = await chat_completion(
                messages,
                temperature=0.75,
                tier="writer",
                scene="rag.fuse_books",
                scene_detail=" + ".join(source_titles)[:80],
            )
    data = _repair_and_parse_json_obj(raw)
    if not isinstance(data, dict):
        raise HTTPException(status_code=400, detail="未能解析出融合选题方案，请重试")
    proposals = data.get("proposals", [])
    if not isinstance(proposals, list) or not proposals:
        raise HTTPException(status_code=400, detail="融合选题结果为空")
    final_props = proposals[:3]
    now = datetime.now().isoformat(timespec="seconds")
    with db_session() as conn:
        cur = conn.execute(
            """
            INSERT INTO fusion_history (source_books_json, extra_focus, note, proposals_json, created_at)
            VALUES (?, ?, ?, ?, ?)
            """,
            (
                json.dumps(source_titles, ensure_ascii=False),
                payload.extra_focus.strip(),
                f"初始融合（{len(final_props)} 套）",
                json.dumps(final_props, ensure_ascii=False),
                now,
            ),
        )
        history_id = int(cur.lastrowid)
    return {
        "history_id": history_id,
        "proposals": final_props,
        "source_books": source_titles,
    }


class FusionRefineRequest(BaseModel):
    proposals: list[dict] = Field(default_factory=list)
    selected_indices: list[int] = Field(default_factory=list)
    instruction: str
    source_books: list[str] = Field(default_factory=list)
    extra_focus: str = ""


@router.get("/fusion-history")
def list_fusion_history():
    with db_session() as conn:
        rows = conn.execute(
            "SELECT * FROM fusion_history ORDER BY id DESC LIMIT 40"
        ).fetchall()
    out = []
    for r in rows:
        d = dict(r)
        try:
            d["source_books"] = json.loads(d.get("source_books_json") or "[]")
        except Exception:
            d["source_books"] = []
        try:
            d["proposals"] = json.loads(d.get("proposals_json") or "[]")
        except Exception:
            d["proposals"] = []
        out.append(d)
    return out


@router.delete("/fusion-history/{history_id}")
def delete_fusion_history(history_id: int):
    with db_session() as conn:
        cur = conn.execute("DELETE FROM fusion_history WHERE id = ?", (history_id,))
    if cur.rowcount == 0:
        raise HTTPException(status_code=404, detail="融合记录不存在")
    return {"ok": True}


@router.post("/fusion-refine")
async def refine_fusion_proposals(payload: FusionRefineRequest):
    """Refine all or a selected subset of fusion proposals according to user's instruction, and save to fusion_history."""
    from ..services.trend_deconstruct_service import _repair_and_parse_json_obj

    if not payload.proposals:
        raise HTTPException(status_code=400, detail="没有可调整的融合方案")
    instruction = payload.instruction.strip()
    if not instruction:
        raise HTTPException(status_code=400, detail="请输入你的调整要求")

    indices = [i for i in payload.selected_indices if 0 <= i < len(payload.proposals)]
    if not indices:
        indices = list(range(len(payload.proposals)))
    targets = [payload.proposals[i] for i in indices]

    src_line = " + ".join(f"《{s}》" for s in payload.source_books) if payload.source_books else "多本参考样本"
    messages = [
        {
            "role": "system",
            "content": (
                "你是起点/番茄金牌策划编辑。现在需要在作者已有多本融合立项方案的基础上，严格按照作者的新要求进行**定向二次迭代优化**。\n"
                f"请返回与输入数量完全一致的 {len(targets)} 套调整后的方案，严格输出合法 JSON：\n"
                '{"proposals":[{"title":"书名","genre":"题材流派","logline":"一句话核心卖点","goldfinger":"金手指/系统/外挂设计","conflict":"核心人物关系与前期矛盾","fusion_notes":"融合拆解（保留并更新融合元素与本次微调亮点）"}]}'
            ),
        },
        {
            "role": "user",
            "content": (
                f"【融合样本来源】{src_line}\n"
                f"【当前待调整方案（共 {len(targets)} 套）】\n"
                f"{json.dumps(targets, ensure_ascii=False, indent=2)}\n\n"
                f"【作者二次调整要求】\n{instruction}\n\n"
                f"请保留原方案中未要求修改的核心亮点，重点落地上述调整要求，输出 {len(targets)} 套优化后的方案 JSON。"
            ),
        },
    ]

    from ..services.task_manager import tracked_task_context

    async with tracked_task_context(
        task_type="fusion_refine",
        title=f"融合方案二次迭代：{src_line[:40]}",
        detail=f"按指令微调：{instruction[:40]}",
        done_detail="融合方案二次迭代已完成",
    ):
        raw = await chat_completion(
            messages,
            temperature=0.7,
            tier="architect",
            scene="rag.fusion_refine",
            scene_detail=src_line[:80],
        )
        if not raw or not raw.strip():
            raw = await chat_completion(
                messages,
                temperature=0.7,
                tier="writer",
                scene="rag.fusion_refine",
                scene_detail=src_line[:80],
            )
    data = _repair_and_parse_json_obj(raw)
    if not isinstance(data, dict) or not isinstance(data.get("proposals"), list) or not data["proposals"]:
        raise HTTPException(status_code=400, detail="融合方案二次调整解析失败，请重试")

    refined_list = data["proposals"]
    merged = list(payload.proposals)
    for pos, orig_idx in enumerate(indices):
        if pos < len(refined_list) and isinstance(refined_list[pos], dict):
            merged[orig_idx] = refined_list[pos]

    now = datetime.now().isoformat(timespec="seconds")
    note = f"二次微调（{len(indices)}/{len(merged)} 套）：{instruction[:40]}"
    with db_session() as conn:
        cur = conn.execute(
            """
            INSERT INTO fusion_history (source_books_json, extra_focus, note, proposals_json, created_at)
            VALUES (?, ?, ?, ?, ?)
            """,
            (
                json.dumps(payload.source_books, ensure_ascii=False),
                payload.extra_focus.strip(),
                note,
                json.dumps(merged, ensure_ascii=False),
                now,
            ),
        )
        history_id = int(cur.lastrowid)

    return {
        "history_id": history_id,
        "proposals": merged,
        "source_books": payload.source_books,
    }


def _export_single_rag_book(book_id: int) -> dict:
    with db_session() as conn:
        book = conn.execute("SELECT * FROM rag_books WHERE id = ?", (book_id,)).fetchone()
        if not book:
            raise HTTPException(status_code=404, detail="参考书不存在")
        chunks = conn.execute(
            """
            SELECT volume_title, chapter_title, chunk_index, content, summary, tags,
                   narrative_role, dialogue_ratio, avg_sentence_len, action_density,
                   char_count, dimensions_json
            FROM rag_chunks
            WHERE book_id = ?
            ORDER BY chunk_index ASC
            """,
            (book_id,),
        ).fetchall()
    return {
        "book": {
            "title": book["title"],
            "author": book["author"],
            "file_name": book["file_name"],
            "file_hash": book["file_hash"],
            "total_chunks": book["total_chunks"],
            "total_chars": book["total_chars"],
            "deep_analyzed_chunks": book["deep_analyzed_chunks"],
            "book_report": book["book_report"],
            "created_at": book["created_at"],
        },
        "chunks": [dict(c) for c in chunks],
    }


def _import_rag_book_payload(entry: dict) -> dict:
    from ..services.cloud_sync_service import clear_sync_tombstone
    from ..services.rag_service import detect_structural_patterns, tokenize_zh

    book = entry.get("book") or entry
    chunks = entry.get("chunks") or []
    title = str(book.get("title") or "导入参考书").strip()
    now = datetime.now().isoformat(timespec="seconds")

    with db_session() as conn:
        existing = conn.execute("SELECT id FROM rag_books WHERE title = ?", (title,)).fetchone()
        if existing:
            conn.execute("DELETE FROM rag_chunks_fts WHERE book_id = ?", (existing["id"],))
            conn.execute("DELETE FROM rag_books WHERE id = ?", (existing["id"],))

        cur = conn.execute(
            """
            INSERT INTO rag_books (
                title, author, file_name, file_hash, total_chunks, total_chars,
                deep_analyzed_chunks, auto_tagged, book_report, created_at
            )
            VALUES (?, ?, ?, ?, ?, ?, ?, 1, ?, ?)
            """,
            (
                title,
                str(book.get("author") or ""),
                str(book.get("file_name") or f"{title}.json"),
                str(book.get("file_hash") or ""),
                len(chunks),
                int(book.get("total_chars") or sum(len(str(c.get("content", ""))) for c in chunks)),
                int(book.get("deep_analyzed_chunks") or 0),
                str(book.get("book_report") or ""),
                str(book.get("created_at") or now),
            ),
        )
        clear_sync_tombstone(conn, "rag_book", title)
        book_id = cur.lastrowid

        for idx, c in enumerate(chunks):
            content = str(c.get("content") or "")
            summary = str(c.get("summary") or "")
            raw_tags = c.get("tags", "[]")
            tags_str = json.dumps(raw_tags, ensure_ascii=False) if isinstance(raw_tags, list) else str(raw_tags)
            raw_dims = c.get("dimensions_json") if c.get("dimensions_json") is not None else c.get("dimensions", "{}")
            dims_str = json.dumps(raw_dims, ensure_ascii=False) if isinstance(raw_dims, dict) else str(raw_dims or "{}")
            ch_title = str(c.get("chapter_title") or "")
            vol_title = str(c.get("volume_title") or "")
            role = str(c.get("narrative_role") or "")
            patterns_str = " ".join(detect_structural_patterns(content))

            c_cur = conn.execute(
                """
                INSERT INTO rag_chunks (
                    book_id, volume_title, chapter_title, chunk_index, content, summary,
                    tags, narrative_role, dialogue_ratio, avg_sentence_len,
                    action_density, tokens, char_count, dimensions_json
                )
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    book_id,
                    vol_title,
                    ch_title,
                    int(c.get("chunk_index", idx)),
                    content,
                    summary,
                    tags_str,
                    role,
                    float(c.get("dialogue_ratio") or 0.0),
                    float(c.get("avg_sentence_len") or 0.0),
                    float(c.get("action_density") or 0.0),
                    tokenize_zh(content),
                    int(c.get("char_count") or len(content)),
                    dims_str,
                ),
            )
            meta_str = f"{vol_title} {ch_title} {summary} {tags_str} {role} {patterns_str} {dims_str}"
            conn.execute(
                "INSERT INTO rag_chunks_fts (chunk_id, book_id, tokens, meta_tokens) VALUES (?, ?, ?, ?)",
                (c_cur.lastrowid, book_id, tokenize_zh(content), tokenize_zh(meta_str)),
            )

    invalidate_rag_cache()
    return {"book_id": book_id, "title": title, "chunks": len(chunks)}


@router.get("/books/{book_id}/export-chunks")
def export_rag_book_chunks(book_id: int):
    from urllib.parse import quote
    from fastapi.responses import Response

    data = _export_single_rag_book(book_id)
    title = data["book"]["title"]
    safe = re.sub(r'[\\/:*?"<>|]', "_", title).strip() or f"book_{book_id}"
    raw = json.dumps(data, ensure_ascii=False, indent=2).encode("utf-8")
    encoded_name = quote(f"{safe}_rag_chunks.json")
    return Response(
        content=raw,
        media_type="application/json; charset=utf-8",
        headers={"Content-Disposition": f"attachment; filename*=UTF-8''{encoded_name}"},
    )


@router.post("/import-chunks")
async def import_rag_chunks_file(file: UploadFile = File(...)):
    raw = await file.read()
    if not raw:
        raise HTTPException(status_code=400, detail="上传文件为空")
    try:
        payload = json.loads(raw.decode("utf-8"))
    except Exception as exc:
        raise HTTPException(status_code=400, detail=f"JSON 解析失败: {exc}")

    entries = payload.get("books") if isinstance(payload, dict) and isinstance(payload.get("books"), list) else [payload]
    imported = [_import_rag_book_payload(e) for e in entries if isinstance(e, dict)]
    return {"ok": True, "imported": imported}


@router.post("/books/{book_id}/upload-object-storage")
async def upload_rag_book_object_storage(book_id: int):
    from ..services.llm_service import load_settings
    from ..services.object_storage_service import upload_object

    try:
        data = _export_single_rag_book(book_id)
        cfg = load_settings()
        safe = re.sub(r'[\\/:*?"<>|]', "_", data["book"]["title"]).strip() or f"book_{book_id}"
        raw = json.dumps(data, ensure_ascii=False).encode("utf-8")
        res = await upload_object(
            provider=cfg.get("obj_provider", "s3"),
            endpoint=cfg.get("obj_endpoint", ""),
            bucket=cfg.get("obj_bucket", ""),
            region=cfg.get("obj_region", "auto"),
            access_key=cfg.get("obj_access_key", ""),
            secret_key=cfg.get("obj_secret_key", ""),
            object_key=f"rag/{safe}_rag_chunks.json",
            data=raw,
            content_type="application/json; charset=utf-8",
        )
        return {"ok": True, "url": res["url"], "chunks": len(data["chunks"])}
    except HTTPException:
        raise
    except Exception as exc:
        raise HTTPException(status_code=400, detail=str(exc))


@router.post("/sync-push")
async def sync_push_rag_library():
    from ..services.llm_service import load_settings
    from ..services.object_storage_service import upload_object

    try:
        with db_session() as conn:
            ids = [r["id"] for r in conn.execute("SELECT id FROM rag_books ORDER BY id ASC").fetchall()]
        books_data = [_export_single_rag_book(bid) for bid in ids]
        cfg = load_settings()
        raw = json.dumps({"synced_at": datetime.now().isoformat(timespec="seconds"), "books": books_data}, ensure_ascii=False).encode("utf-8")
        res = await upload_object(
            provider=cfg.get("obj_provider", "s3"),
            endpoint=cfg.get("obj_endpoint", ""),
            bucket=cfg.get("obj_bucket", ""),
            region=cfg.get("obj_region", "auto"),
            access_key=cfg.get("obj_access_key", ""),
            secret_key=cfg.get("obj_secret_key", ""),
            object_key="rag/moshu_rag_library.json",
            data=raw,
            content_type="application/json; charset=utf-8",
        )
        return {"ok": True, "url": res["url"], "books_count": len(books_data)}
    except HTTPException:
        raise
    except Exception as exc:
        raise HTTPException(status_code=400, detail=str(exc))


@router.post("/sync-pull")
async def sync_pull_rag_library():
    from ..services.llm_service import load_settings
    from ..services.object_storage_service import download_object

    try:
        cfg = load_settings()
        raw = await download_object(
            provider=cfg.get("obj_provider", "s3"),
            endpoint=cfg.get("obj_endpoint", ""),
            bucket=cfg.get("obj_bucket", ""),
            region=cfg.get("obj_region", "auto"),
            access_key=cfg.get("obj_access_key", ""),
            secret_key=cfg.get("obj_secret_key", ""),
            object_key="rag/moshu_rag_library.json",
        )
        payload = json.loads(raw.decode("utf-8"))
        entries = payload.get("books", [])
        imported = [_import_rag_book_payload(e) for e in entries if isinstance(e, dict)]
        return {"ok": True, "books_count": len(imported), "imported": imported}
    except HTTPException:
        raise
    except Exception as exc:
        raise HTTPException(status_code=400, detail=str(exc))
