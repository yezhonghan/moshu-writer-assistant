"""Offline unit tests for trend HTML parsers & deconstruct metrics."""

import json
import unittest

import _test_helpers  # noqa: F401, E402
from app.services.trend_deconstruct_service import (  # noqa: E402
    _build_chapter_digest_for_prompt,
    compute_chapters_metrics,
    detect_platform,
    parse_fanqie_rank_html,
    parse_qidian_rank_html,
)


class TestTrendDeconstructEngine(unittest.TestCase):
    def test_detect_platform(self):
        self.assertEqual(detect_platform("https://www.qidian.com/rank/yuepiao/", ""), "qidian")
        self.assertEqual(detect_platform("https://fanqienovel.com/rank/1_2_1", ""), "fanqie")
        self.assertEqual(detect_platform("https://example.com/list", "起点新书"), "qidian")
        self.assertEqual(detect_platform("https://example.com/list", "自定义榜"), "custom")

    def test_parse_qidian_rank_html(self):
        html = """
        <div class="book-img-text"><ul>
          <li data-bid="1039990001">
            <div class="book-mid-info">
              <h2><a href="//www.qidian.com/book/1039990001/">大明斩妖司</a></h2>
              <p class="author"><a class="name">青衫客</a><a href="#">仙侠</a></p>
              <p class="intro">开局获得斩妖面板，杀妖就能加点破境。</p>
            </div>
          </li>
        </ul></div>
        """
        items = parse_qidian_rank_html(html, top_n=10)
        self.assertEqual(len(items), 1)
        self.assertEqual(items[0]["title"], "大明斩妖司")
        self.assertEqual(items[0]["author"], "青衫客")
        self.assertEqual(items[0]["category"], "仙侠")
        self.assertEqual(items[0]["book_id"], "1039990001")

    def test_parse_fanqie_rank_html_initial_state(self):
        html = """
        <html><body><script>
        window.__INITIAL_STATE__ = {"rankList":[{"bookId":"7299988811","bookName":"十日终焉","author":"杀虫队队员","category":"悬疑脑洞","abstract":"群像智斗无限流"}]};
        </script></body></html>
        """
        items = parse_fanqie_rank_html(html, top_n=10)
        self.assertEqual(len(items), 1)
        self.assertEqual(items[0]["title"], "十日终焉")
        self.assertEqual(items[0]["book_id"], "7299988811")

    def test_parse_qidian_and_fanqie_search_pages(self):
        from app.services.rank_crawler_service import _build_qidian_mobile_fallback_url, _is_search_url

        self.assertTrue(_is_search_url("https://www.qidian.com/so/%E8%AF%A1%E7%A7%98.html"))
        self.assertTrue(_is_search_url("https://fanqienovel.com/search/%E5%85%8B%E8%8B%8F%E9%B2%81"))
        self.assertEqual(
            _build_qidian_mobile_fallback_url("https://www.qidian.com/so/%E8%AF%A1%E7%A7%98.html"),
            "https://m.qidian.com/search?kw=%E8%AF%A1%E7%A7%98",
        )
        self.assertEqual(detect_platform("https://www.qidian.com/so/%E8%AF%A1%E7%A7%98.html", "起点搜索·诡秘"), "qidian")
        self.assertEqual(detect_platform("https://fanqienovel.com/search/%E5%85%8B%E8%8B%8F%E9%B2%81", "番茄搜索·克苏鲁"), "fanqie")

        qd_search_html = """
        <div id="result-list"><div class="book-img-text"><ul>
          <li class="res-book-item" data-bid="1010868264">
            <div class="book-img-box"><a href="//www.qidian.com/book/1010868264/"><img src="//bookcover.yuewen.com/qdbimg/349573/1010868264/150"></a></div>
            <div class="book-mid-info">
              <h3 class="book-info-title"><a href="//www.qidian.com/book/1010868264/"><cite class="red-kw">诡秘</cite>之主</a></h3>
              <p class="author"><a class="name">爱潜水的乌贼</a><em>|</em><a href="#">玄幻</a><em>|</em><span>完本</span></p>
              <p class="intro">蒸汽与机械的浪潮中，谁能触及非凡？</p>
              <p class="update">最新更新 完本感言</p>
            </div>
            <div class="book-right-info">
              <div class="total"><p><span>446.53万</span>总字数</p><p><span>912.4万</span>总推荐</p></div>
            </div>
          </li>
        </ul></div></div>
        """
        qd_items = parse_qidian_rank_html(qd_search_html, top_n=10)
        self.assertEqual(len(qd_items), 1)
        self.assertEqual(qd_items[0]["title"], "诡秘之主")
        self.assertEqual(qd_items[0]["author"], "爱潜水的乌贼")
        self.assertEqual(qd_items[0]["category"], "玄幻")
        self.assertEqual(qd_items[0]["book_id"], "1010868264")
        self.assertIn("446.53万总字数", qd_items[0]["stats_text"])
        self.assertIn("912.4万总推荐", qd_items[0]["stats_text"])

        fq_search_dom_html = """
        <div class="search-book-list">
          <div class="search-book-item">
            <a class="book-cover-link" href="/page/7388112233"><img src="https://p3-novel.byteimg.com/cover.jpg" /></a>
            <div class="book-info">
              <div class="book-info-title"><a href="/page/7388112233"><em>克苏鲁</em>收容所</a></div>
              <div class="author">作者：深海旅人</div>
              <div class="category">悬疑脑洞</div>
              <div class="abstract">开局接手一座收容<em>克苏鲁</em>旧日支配者的精神病院。</div>
              <div class="book-item-footer">连载中 · 在读 18.6万 · 125万字</div>
            </div>
          </div>
        </div>
        """
        fq_dom_items = parse_fanqie_rank_html(fq_search_dom_html, top_n=10)
        self.assertEqual(len(fq_dom_items), 1)
        self.assertEqual(fq_dom_items[0]["title"], "克苏鲁收容所")
        self.assertEqual(fq_dom_items[0]["author"], "深海旅人")
        self.assertEqual(fq_dom_items[0]["book_id"], "7388112233")
        self.assertIn("18.6万", fq_dom_items[0]["stats_text"])

        fq_search_state_html = """
        <html><body><script>
        window.__INITIAL_STATE__ = {"search":{"books":[{"book_id":"7399001122","book_name":"<em>苟道</em>长生仙","author_name":"青崖","category_name":"东方仙侠","book_abstract":"稳健发育<em>苟道</em>流","word_number":"150万","read_count":"22.1万"}]}};
        </script></body></html>
        """
        fq_state_items = parse_fanqie_rank_html(fq_search_state_html, top_n=10)
        self.assertEqual(len(fq_state_items), 1)
        self.assertEqual(fq_state_items[0]["title"], "苟道长生仙")
        self.assertEqual(fq_state_items[0]["author"], "青崖")
        self.assertEqual(fq_state_items[0]["category"], "东方仙侠")
        self.assertNotIn("<em>", fq_state_items[0]["synopsis"])

    def test_search_filters_and_fanqie_api_and_qidian_pagination(self):
        from app.services.rank_crawler_service import (
            _find_qidian_next_page_url,
            _parse_fanqie_search_api_json,
            build_fanqie_search_meta,
            parse_qidian_search_meta,
        )

        # 1. Fanqie JSON search API parser
        api_json = json.dumps(
            {
                "code": 0,
                "data": {
                    "total_count": 300,
                    "search_book_data_list": [
                        {
                            "book_id": "7200112233",
                            "book_name": "<em>末世</em>之王！",
                            "author": "一天二两酒",
                            "category": "科幻末世",
                            "abstract": "【<em>末日</em>+重生+囤物资】林东重生在末日前夕。",
                            "thumb_url": "https://p3-novel.byteimg.com/moshizhiwang.jpg",
                            "word_count": 1847000,
                            "read_count": 64000,
                            "creation_status": 0,
                            "last_chapter_title": "第899章 大结局",
                        }
                    ],
                },
            },
            ensure_ascii=False,
        )
        fq_items, total_txt = _parse_fanqie_search_api_json(api_json, top_n=20)
        self.assertEqual(len(fq_items), 1)
        self.assertEqual(fq_items[0]["title"], "末世之王！")
        self.assertEqual(fq_items[0]["author"], "一天二两酒")
        self.assertIn("184.7万字", fq_items[0]["stats_text"])
        self.assertIn("6.4万人", fq_items[0]["stats_text"])
        self.assertIn("300", total_txt)

        fq_meta = build_fanqie_search_meta(
            "https://fanqienovel.com/search/%E6%9C%AB%E6%97%A5?fq_sort=%E6%9C%80%E7%83%AD&fq_status=%E8%BF%9E%E8%BD%BD%E4%B8%AD",
            total_text=total_txt,
        )
        self.assertEqual(fq_meta["platform"], "fanqie")
        self.assertEqual([s["label"] for s in fq_meta["sorts"]], ["相关", "最新", "最热"])
        self.assertTrue(fq_meta["sorts"][2]["active"])
        self.assertEqual([g["label"] for g in fq_meta["groups"]], ["更新时间", "字数", "状态"])
        self.assertEqual(len(fq_meta["selected"]), 1)
        self.assertIn("连载中", fq_meta["selected"][0]["label"])

        # 2. Qidian live filter/sort extraction + next page URL
        qd_url = "https://www.qidian.com/so/%E6%9C%AB%E6%97%A5.html"
        qd_html = """
        <div class="select-list">
          <div class="selected"><a class="act" href="/so/%E6%9C%AB%E6%97%A5.html">全部</a></div>
          <div class="work-filter"><h4>分类</h4><a href="/so/%E6%9C%AB%E6%97%A5.html?chanId=9">科幻</a><a href="/so/%E6%9C%AB%E6%97%A5.html?chanId=21">玄幻</a></div>
          <div class="work-filter"><h4>状态</h4><a href="/so/%E6%9C%AB%E6%97%A5.html?action=0">连载</a><a href="/so/%E6%9C%AB%E6%97%A5.html?action=1">完本</a></div>
          <div class="work-filter"><h4>更新时间</h4><a href="/so/%E6%9C%AB%E6%97%A5.html?update=1">3日内</a><a href="/so/%E6%9C%AB%E6%97%A5.html?update=2">7日内</a></div>
        </div>
        <div class="sort-wrap">
          <a class="act" href="/so/%E6%9C%AB%E6%97%A5.html">搜索相关性</a>
          <a href="/so/%E6%9C%AB%E6%97%A5.html?sort=1">更新时间</a>
          <a href="/so/%E6%9C%AB%E6%97%A5.html?sort=5">月票</a>
        </div>
        <div class="lbf-pagination"><a class="lbf-pagination-next" href="/so/%E6%9C%AB%E6%97%A5.html?page=2">下一页</a></div>
        """
        qd_meta = parse_qidian_search_meta(qd_html, qd_url)
        self.assertEqual(qd_meta["platform"], "qidian")
        self.assertEqual([g["label"] for g in qd_meta["groups"]], ["分类", "状态", "更新时间"])
        self.assertEqual(qd_meta["groups"][0]["options"][0]["url"], "https://www.qidian.com/so/%E6%9C%AB%E6%97%A5.html?chanId=9")
        self.assertEqual([s["label"] for s in qd_meta["sorts"]], ["搜索相关性", "更新时间", "月票"])
        self.assertEqual(_find_qidian_next_page_url(qd_html, qd_url), "https://www.qidian.com/so/%E6%9C%AB%E6%97%A5.html?page=2")

        # 3. Qidian fallback when HTML lacks filter links uses safe interactive params (never guessed `?sort=5`)
        qd_fallback_meta = parse_qidian_search_meta("<html><body></body></html>", qd_url)
        monthly_sort = [s for s in qd_fallback_meta["sorts"] if s["label"] == "月票"][0]
        self.assertIn("qd_sort=", monthly_sort["url"])
        self.assertNotIn("sort=5", monthly_sort["url"])

        # 4. Qidian stacked filter + sort preserves native filter params and strips PUA icon / "清除全部"
        qd_filtered_url = "https://www.qidian.com/so/%E6%9C%AB%E4%B8%96.html?chanId=21"
        qd_filtered_html = """
        <div class="select-list">
          <div class="selected">
            <h4>已选</h4>
            <a href="/so/%E6%9C%AB%E4%B8%96.html">玄幻 \ue60f</a>
            <a href="/so/%E6%9C%AB%E4%B8%96.html">清除全部</a>
          </div>
          <div class="work-filter"><h4>分类</h4><a class="act" href="/so/%E6%9C%AB%E4%B8%96.html?chanId=21">玄幻</a></div>
        </div>
        <div class="sort-wrap">
          <a class="act" href="javascript:">搜索相关性</a>
          <a href="javascript:">总字数</a>
        </div>
        """
        qd_stacked = parse_qidian_search_meta(qd_filtered_html, qd_filtered_url)
        self.assertEqual([s["label"] for s in qd_stacked["selected"]], ["玄幻"])
        words_sort = [s for s in qd_stacked["sorts"] if s["label"] == "总字数"][0]
        self.assertIn("chanId=21", words_sort["url"])
        self.assertIn("qd_sort=", words_sort["url"])

        # 5. Fanqie mobile search JSON parser + deterministic filter & sort
        from app.services.rank_crawler_service import (
            _apply_fanqie_search_filters_and_sort,
            _parse_fanqie_mobile_search_json,
        )

        mobile_search_json = json.dumps(
            {
                "code": 0,
                "search_tabs": [
                    {
                        "data": [
                            {
                                "book_data": [
                                    {
                                        "book_id": "7701",
                                        "book_name": "末世安全屋",
                                        "author": "甲",
                                        "category": "科幻末世",
                                        "book_abstract_v2": "囤货求生",
                                        "creation_status": "1",
                                        "word_number": "420000",
                                        "read_count": "120000",
                                        "score": "8.8",
                                        "last_chapter_update_time": 1797600000,
                                    }
                                ]
                            },
                            {
                                "book_data": [
                                    {
                                        "book_id": "7702",
                                        "book_name": "末世旧时代",
                                        "author": "乙",
                                        "category": "科幻末世",
                                        "book_abstract_v2": "已完结老书",
                                        "creation_status": "0",
                                        "word_number": "1800000",
                                        "read_count": "500000",
                                        "score": "9.2",
                                        "last_chapter_update_time": 1700000000,
                                    }
                                ]
                            },
                        ]
                    }
                ],
            },
            ensure_ascii=False,
        )
        m_raw = _parse_fanqie_mobile_search_json(mobile_search_json)
        self.assertEqual(len(m_raw), 2)
        m_hot = _apply_fanqie_search_filters_and_sort(
            m_raw, {"fq_sort": "最热", "fq_time": "全部", "fq_words": "全部", "fq_status": "全部"}, top_n=10
        )
        self.assertEqual(m_hot[0]["book_id"], "7702")
        m_filtered = _apply_fanqie_search_filters_and_sort(
            m_raw, {"fq_sort": "相关", "fq_time": "全部", "fq_words": "30-50万", "fq_status": "连载中"}, top_n=10
        )
        self.assertEqual([x["book_id"] for x in m_filtered], ["7701"])

        # 6. Fanqie App official rank API parser (standard book rank + algo_type=205 author rank)
        from app.services.fanqie_app_rank_service import (
            build_fanqie_app_rank_url,
            is_fanqie_app_rank_url,
            parse_fanqie_app_rank_json,
        )

        app_url = build_fanqie_app_rank_url(algo_type="101", category_id="8", cell_gender="1", limit=30)
        self.assertTrue(is_fanqie_app_rank_url(app_url))
        self.assertIn("support_gender_list=true", app_url)
        self.assertIn("change_type=1", app_url)

        app_book_json = json.dumps(
            {
                "code": 0,
                "data": {
                    "cell_view": {
                        "cell_data": [
                            {
                                "book_data": [
                                    {
                                        "book_id": "7707461623006366744",
                                        "book_name": "废土黑作坊：从造一级弹开始",
                                        "author": "黑作坊主",
                                        "category": "科幻末世",
                                        "creation_status": "1",
                                        "rank_score": "6751万热度",
                                        "sub_info": "18.4万人在读",
                                        "read_count": "183487",
                                        "score": "8.9",
                                        "word_number": "254875",
                                        "book_abstract_v2": "废土工业种田流",
                                        "thumb_url": "https://p3-novel.byteimg.com/cover1.jpg",
                                    }
                                ]
                            }
                        ]
                    }
                },
            },
            ensure_ascii=False,
        )
        app_items = parse_fanqie_app_rank_json(app_book_json, algo_type="101", top_n=30)
        self.assertEqual(len(app_items), 1)
        self.assertEqual(app_items[0]["title"], "废土黑作坊：从造一级弹开始")
        self.assertEqual(app_items[0]["book_url"], "https://fanqienovel.com/page/7707461623006366744")
        self.assertIn("6751万热度", app_items[0]["stats_text"])

        app_author_json = json.dumps(
            {
                "code": 0,
                "data": {
                    "cell_view": {
                        "cell_data": [
                            {"book_data": [{"book_id": None, "book_name": "逢灯纪", "sub_info": "代表作热度TOP1"}]}
                        ]
                    }
                },
            },
            ensure_ascii=False,
        )
        author_items = parse_fanqie_app_rank_json(app_author_json, algo_type="205", top_n=50)
        self.assertEqual(len(author_items), 1)
        self.assertEqual(author_items[0]["title"], "逢灯纪")
        self.assertEqual(author_items[0]["book_id"], "")

    def test_compute_chapters_metrics_and_digest(self):
        empty = compute_chapters_metrics([])
        self.assertEqual(empty["chapters_count"], 0)

        chapters = [
            {
                "chapter_num": 1,
                "title": "第1章 觉醒",
                "content": "林渊一拳砸碎石门。\n\n“滚出来！”\n\n众人惊骇后退，刀光闪过，他反手夺刀斩落妖首。",
            },
            {
                "chapter_num": 2,
                "title": "第2章 立威",
                "content": "“不可能！”长老拍案而起。\n\n林渊冷笑一声，抬脚踏碎青砖，境界瞬间突破。",
            },
        ]
        metrics = compute_chapters_metrics(chapters)
        self.assertEqual(metrics["chapters_count"], 2)
        self.assertGreater(metrics["total_chars"], 40)
        self.assertIn("pacing_profile", metrics)

        digest = _build_chapter_digest_for_prompt(chapters)
        self.assertIn("第1章", digest)
        self.assertIn("第2章", digest)
