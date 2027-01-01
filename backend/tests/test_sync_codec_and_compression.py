import asyncio, gzip, json, sys, unittest
from pathlib import Path
from unittest.mock import patch
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tests._test_helpers import IsolatedDbTestCase
from app import database
from app.services import cloud_sync_service as css
from app.services import sync_codec as sc

class TestSyncCodecAndCompression(IsolatedDbTestCase):
    def test_lossless_columnar_and_magic_codecs(self):
        payload = {
            "schema_version": 4, "synced_at": "2026-12-31T10:00:00",
            "projects": [{"project": {"id": 9, "title": "青云问剑", "logline": "", "world_bible": "灵气复苏"}, "chapters": [{"id": 11, "project_id": 9, "chapter_num": 1, "title": "第一章", "content": "正文内容" * 40, "content_hash": "deadbeef", "versions": [{"id": 1, "chapter_id": 11, "label": "v1", "content": "相同草稿", "created_at": "2026-12-31T09:00:00"}, {"id": 2, "chapter_id": 11, "label": "v1_dup", "content": "相同草稿", "created_at": "2026-12-31T09:01:00"}, {"id": 3, "chapter_id": 11, "label": "v2", "content": "新草稿", "created_at": "2026-12-31T09:05:00"}]}]}],
            "llm_usage_logs": [{"id": 1, "model": "deepseek", "ok": 1, "error_msg": "", "prompt_tokens": 100}, {"id": 2, "model": "deepseek", "ok": 0, "error_msg": "timeout", "prompt_tokens": 200}, {"id": 3, "model": "deepseek", "ok": 1, "error_msg": "", "prompt_tokens": 300}],
            "chunks": [{"id": 1, "book_id": 5, "chunk_index": 0, "content": "剑气纵横", "tokens": "剑气 纵横", "char_count": 4}, {"id": 2, "book_id": 5, "chunk_index": 1, "content": "风云变色", "tokens": "风云 变色", "char_count": 4}],
        }
        for codec in ("xz", "bz2", "gzip", "none"):
            blob, digest, _ = sc.pack_payload(payload, codec=codec)
            self.assertEqual(sc.detect_codec(blob), "plain" if codec == "none" else codec)
            restored = sc.unpack_payload(blob)
            self.assertEqual(restored["projects"][0]["project"]["logline"], "")
            self.assertNotIn("id", restored["projects"][0]["project"])
            self.assertEqual(len(restored["projects"][0]["chapters"][0]["versions"]), 2)
            self.assertEqual(restored["llm_usage_logs"][1]["ok"], 0)
            self.assertEqual(restored["llm_usage_logs"][1]["error_msg"], "timeout")
            self.assertNotIn("tokens", restored["chunks"][0])
            self.assertEqual(digest, sc.compute_canonical_content_hash({**payload, "synced_at": "2026-12-31T23:59:59"}))

    def test_legacy_gzip_rag_fallback_pull(self):
        cfg = {"obj_provider": "s3", "obj_endpoint": "https://r2.test", "obj_bucket": "moshu", "obj_region": "auto", "obj_access_key": "ak", "obj_secret_key": "sk"}
        legacy_gz = gzip.compress(json.dumps({"rag_books": [{"book": {"title": "老版书库", "author": "旧作者"}, "chunks": [{"chunk_index": 0, "content": "老版正文"}]}]}, ensure_ascii=False).encode("utf-8"))
        async def _dl(**kw):
            if kw["object_key"] == css.RAG_OBJECT_KEY: return {"not_modified": False, "etag": '"old1"', "data": legacy_gz}
            raise RuntimeError("对象存储下载失败 (404): NoSuchKey")
        with patch.object(css, "download_object_conditional", side_effect=_dl):
            self.assertEqual(asyncio.run(css.pull_rag_from_object_storage(cfg))["rag_books_count"], 1)


    def test_etag_304_sha256_skip_and_rag_sharded_sync(self):
        with database.db_session() as conn:
            pid = conn.execute("INSERT INTO projects (title, genre, created_at, updated_at) VALUES ('飞剑录', '玄幻', '2026-12-30T10:00:00', '2026-12-30T10:00:00')").lastrowid
            conn.execute("INSERT INTO chapters (project_id, chapter_num, title, content, updated_at) VALUES (?, 1, '第一章', ?, '2026-12-30T10:05:00')", (pid, "剑修试炼" * 80))
            b1 = conn.execute("INSERT INTO rag_books (title, author, file_name, file_hash, total_chunks, total_chars, created_at) VALUES ('参考书甲', '作者甲', 'a.txt', 'fh1', 2, 200, '2026-12-30T10:00:00')").lastrowid
            conn.execute("INSERT INTO rag_chunks (book_id, chapter_title, chunk_index, content, tokens, char_count) VALUES (?, 'C1', 0, ?, 'tok1', 100)", (b1, "片段甲一" * 30))
            conn.execute("INSERT INTO rag_chunks (book_id, chapter_title, chunk_index, content, tokens, char_count) VALUES (?, 'C2', 1, ?, 'tok2', 100)", (b1, "片段甲二" * 30))
        cfg = {"obj_provider": "s3", "obj_endpoint": "https://r2.test", "obj_bucket": "moshu", "obj_region": "auto", "obj_access_key": "ak", "obj_secret_key": "sk"}
        store, puts = {}, []
        async def _up(**kw):
            k, d = kw["object_key"], kw["data"]
            et = f'"{sc.sha256_hex(d)[:16]}"'
            store[k] = (d, et); puts.append(k)
            return {"ok": True, "url": f"https://r2.test/moshu/{k}", "key": k, "size": len(d), "etag": et}
        async def _dl(**kw):
            k, inm = kw["object_key"], kw.get("if_none_match", "")
            if k not in store: raise RuntimeError("对象存储下载失败 (404): NoSuchKey")
            d, et = store[k]
            return {"not_modified": True, "etag": et, "data": b""} if (inm and inm == et) else {"not_modified": False, "etag": et, "data": d}
        with patch.object(css, "upload_object", side_effect=_up), patch.object(css, "download_object_conditional", side_effect=_dl):
            r1 = asyncio.run(css.push_all_to_object_storage(cfg))
            self.assertEqual(r1["codec"], "xz"); self.assertEqual(r1["rag_shards_uploaded"], 1)
            self.assertEqual(sc.detect_codec(store[css.CORE_OBJECT_KEY][0]), "xz")
            self.assertIn(css.RAG_MANIFEST_OBJECT_KEY, store); self.assertNotIn(css.RAG_LEGACY_JSON_KEY, store)
            puts.clear()
            r2 = asyncio.run(css.push_all_to_object_storage(cfg))
            self.assertTrue(r2["core_skipped"]); self.assertEqual(r2["rag_shards_uploaded"], 0); self.assertEqual(r2["rag_shards_skipped"], 1); self.assertEqual(puts, [])
            with database.db_session() as conn:
                b2 = conn.execute("INSERT INTO rag_books (title, author, file_name, file_hash, total_chunks, total_chars, created_at) VALUES ('参考书乙', '作者乙', 'b.txt', 'fh2', 1, 100, '2026-12-30T11:00:00')").lastrowid
                conn.execute("INSERT INTO rag_chunks (book_id, chapter_title, chunk_index, content, tokens, char_count) VALUES (?, 'C1', 0, ?, 'tok3', 100)", (b2, "片段乙一" * 30))
            puts.clear()
            r3 = asyncio.run(css.push_all_to_object_storage(cfg))
            self.assertEqual(r3["rag_shards_uploaded"], 1); self.assertEqual(r3["rag_shards_skipped"], 1); self.assertEqual(len(puts), 2)
            p1 = asyncio.run(css.pull_all_from_object_storage(cfg))
            self.assertTrue(p1["core_not_modified"] and p1["rag_not_modified"] and p1["dec_not_modified"] and p1["usage_not_modified"])
            with database.db_session() as conn:
                conn.execute("DELETE FROM projects"); conn.execute("DELETE FROM rag_books"); conn.execute("DELETE FROM cloud_sync_cache")
            p2 = asyncio.run(css.pull_all_from_object_storage(cfg))
            self.assertEqual(p2["projects_count"], 1); self.assertEqual(p2["rag_books_count"], 2); self.assertEqual(p2["rag_shards_downloaded"], 2)
            with database.db_session() as conn:
                toks = [r["tokens"] for r in conn.execute("SELECT tokens FROM rag_chunks").fetchall()]
                self.assertEqual(len(toks), 3); self.assertTrue(all(t.strip() for t in toks))

    def test_push_rag_aborts_on_non_404_manifest_error(self):
        with database.db_session() as conn:
            b1 = conn.execute("INSERT INTO rag_books (title, author, file_name, file_hash, total_chunks, total_chars, created_at) VALUES ('本地书', '作者', 'a.txt', 'fh1', 1, 50, '2026-12-30T10:00:00')").lastrowid
            conn.execute("INSERT INTO rag_chunks (book_id, chapter_title, chunk_index, content, tokens, char_count) VALUES (?, 'C1', 0, '正文', '正文', 2)", (b1,))
        cfg = {"obj_provider": "s3", "obj_endpoint": "https://r2.test", "obj_bucket": "moshu", "obj_region": "auto", "obj_access_key": "ak", "obj_secret_key": "sk"}
        puts = []
        async def _up(**kw): puts.append(kw["object_key"]); return {"ok": True, "url": "u", "size": len(kw["data"]), "etag": "e"}
        async def _dl(**kw): raise RuntimeError("对象存储下载失败 (500): InternalError")
        with patch.object(css, "upload_object", side_effect=_up), patch.object(css, "download_object_conditional", side_effect=_dl):
            with self.assertRaises(RuntimeError): asyncio.run(css.push_rag_to_object_storage(cfg))
        self.assertEqual(puts, [])

    def test_pull_rag_self_heals_after_mid_shard_failure(self):
        cfg = {"obj_provider": "s3", "obj_endpoint": "https://r2.test", "obj_bucket": "moshu", "obj_region": "auto", "obj_access_key": "ak", "obj_secret_key": "sk"}
        s1_id, s2_id = sc.rag_shard_id("自愈书甲"), sc.rag_shard_id("自愈书乙")
        s1_key, s2_key = f"{css.RAG_BOOK_SHARD_PREFIX}{s1_id}.xz", f"{css.RAG_BOOK_SHARD_PREFIX}{s2_id}.xz"
        s1_b, s1_sha, _ = sc.pack_payload({"schema_version": 2, "book": {"title": "自愈书甲", "author": "A"}, "chunks": [{"chunk_index": 0, "content": "内容甲"}]}, codec="xz")
        s2_b, s2_sha, _ = sc.pack_payload({"schema_version": 2, "book": {"title": "自愈书乙", "author": "B"}, "chunks": [{"chunk_index": 0, "content": "内容乙"}]}, codec="xz")
        m_b, _, _ = sc.pack_payload({"schema_version": 2, "books": {s1_id: {"title": "自愈书甲", "shard_key": s1_key, "shard_sha256": s1_sha}, s2_id: {"title": "自愈书乙", "shard_key": s2_key, "shard_sha256": s2_sha}}, "tombstones": []}, codec="xz")
        store = {css.RAG_MANIFEST_OBJECT_KEY: (m_b, "m1"), s1_key: (s1_b, "e1"), s2_key: (s2_b, "e2")}
        fail_s2 = [True]
        async def _dl(**kw):
            k, inm = kw["object_key"], kw.get("if_none_match", "")
            if k == s2_key and fail_s2[0]: raise RuntimeError("对象存储下载失败 (503): transient")
            d, et = store[k]
            return {"not_modified": True, "etag": et, "data": b""} if (inm and inm == et) else {"not_modified": False, "etag": et, "data": d}
        with patch.object(css, "download_object_conditional", side_effect=_dl):
            with self.assertRaises(RuntimeError): asyncio.run(css.pull_rag_from_object_storage(cfg))
            self.assertIsNone(css._get_sync_cache(css._sync_scope_key(cfg), css.RAG_MANIFEST_OBJECT_KEY))
            fail_s2[0] = False
            r2 = asyncio.run(css.pull_rag_from_object_storage(cfg))
            self.assertEqual(r2["rag_shards_skipped"], 1); self.assertEqual(r2["rag_shards_downloaded"], 1); self.assertEqual(r2["rag_books_count"], 1)
            r3 = asyncio.run(css.pull_rag_from_object_storage(cfg))
            self.assertTrue(r3["rag_not_modified"])

    def test_hot_cold_market_split_and_drought_304(self):
        from app.services import book_drought_service as bds
        with database.db_session() as conn:
            pid = conn.execute("INSERT INTO projects (title, genre, created_at, updated_at) VALUES ('热包测试', '玄幻', '2026-12-30T10:00:00', '2026-12-30T10:00:00')").lastrowid
            conn.execute("INSERT INTO chapters (project_id, chapter_num, title, content, updated_at) VALUES (?, 1, 'C1', '正文初稿', '2026-12-30T10:01:00')", (pid,))
            lid = conn.execute("INSERT INTO rank_lists (source_name, url, platform, top_n, status_code, created_at) VALUES ('起点月票榜', 'https://q', 'qidian', 1, 200, '2026-12-30T10:00:00')").lastrowid
            conn.execute("INSERT INTO rank_items (list_id, rank_num, title, author) VALUES (?, 1, '榜一书', '大神')", (lid,))
            conn.execute("INSERT INTO fanqie_drought_topics (topic_id, title, description, post_count, post_count_text, saved_count, saved_count_text, heat_score, heat_text, topic_url, extra_metrics_json, seen_count, first_seen_at, last_seen_at) VALUES ('t1', '书荒测试', '描述', 10, '10篇', 100, '100人', 500, '500', '', '{}', 1, '2026-12-30T10:00:00', '2026-12-30T10:00:00')")
        cfg = {"obj_provider": "s3", "obj_endpoint": "https://r2.test", "obj_bucket": "moshu", "obj_region": "auto", "obj_access_key": "ak", "obj_secret_key": "sk"}
        store, puts = {}, []
        async def _up(**kw):
            k, d = kw["object_key"], kw["data"]; et = f'"{sc.sha256_hex(d)[:16]}"'
            store[k] = (d, et); puts.append(k)
            return {"ok": True, "url": f"u/{k}", "key": k, "size": len(d), "etag": et}
        async def _dl(**kw):
            k, inm = kw["object_key"], kw.get("if_none_match", "")
            if k not in store: raise RuntimeError("对象存储下载失败 (404): NoSuchKey")
            d, et = store[k]
            return {"not_modified": True, "etag": et, "data": b""} if (inm and inm == et) else {"not_modified": False, "etag": et, "data": d}
        with patch.object(css, "upload_object", side_effect=_up), patch.object(css, "download_object_conditional", side_effect=_dl):
            r1 = asyncio.run(css.push_all_to_object_storage(cfg))
            self.assertTrue(r1["market_split"]); self.assertIn(css.MARKET_OBJECT_KEY, store)
            hot_obj = sc.unpack_payload(store[css.CORE_OBJECT_KEY][0])
            self.assertNotIn("rank_lists", hot_obj)
            # Edit chapter ONLY -> market pack must be skipped on next push!
            with database.db_session() as conn:
                conn.execute("UPDATE chapters SET content='正文二稿', updated_at='2026-12-30T10:10:00'")
            puts.clear()
            r2 = asyncio.run(css.push_all_to_object_storage(cfg))
            self.assertFalse(r2["core_skipped"]); self.assertTrue(r2["market_skipped"])
            self.assertEqual(puts, [css.CORE_OBJECT_KEY])
            # Pull hits 304 for both core & market
            p1 = asyncio.run(css.pull_all_from_object_storage(cfg))
            self.assertTrue(p1["core_not_modified"] and p1["market_not_modified"])
            # Wipe local & pull restores both hot project and cold rank_list
            with database.db_session() as conn:
                conn.execute("DELETE FROM projects"); conn.execute("DELETE FROM rank_lists"); conn.execute("DELETE FROM cloud_sync_cache")
            p2 = asyncio.run(css.pull_all_from_object_storage(cfg))
            self.assertEqual(p2["projects_count"], 1); self.assertEqual(p2["rank_lists_count"], 1)
        with patch.object(bds, "load_settings", return_value=cfg), patch.object(bds, "upload_object", side_effect=_up), patch.object(bds, "download_object_conditional", side_effect=_dl):
            d1 = asyncio.run(bds.sync_drought_topics_to_cloud(silent=False, merge_remote=False))
            self.assertTrue(d1["ok"] and not d1["skipped"])
            d2 = asyncio.run(bds.sync_drought_topics_to_cloud(silent=False, merge_remote=True))
            self.assertTrue(d2["ok"] and d2["skipped"])
            dp = asyncio.run(bds.pull_drought_topics_from_cloud(silent=False))
            self.assertTrue(dp["ok"] and dp["not_modified"])

if __name__ == "__main__":
    unittest.main()

