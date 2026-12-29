import re
from typing import Any, Dict, List, Set, Tuple
import jieba
from ..database import db_session

_KEY_SPLIT_RE = re.compile(r"[,，、;；\s]+")
_DESC_STOPWORDS = {
    "主角", "角色", "人物", "当前", "已经", "开始", "因为", "所以", "可以", "一个",
    "他们", "自己", "这个", "那个", "非常", "十分", "进行", "通过", "发现", "需要",
}
_HIGH_PRIORITY_REL_TYPES = {"结仇", "死敌", "暗杀", "伏笔", "宿敌", "暗中交易", "背叛", "追杀", "师徒", "结盟"}


def _tokenize_query_terms(text_blob: str) -> Set[str]:
    if not text_blob or not text_blob.strip():
        return set()
    terms: Set[str] = set()
    for w in jieba.cut_for_search(text_blob[:3000]):
        t = w.strip()
        if len(t) >= 2 and t not in _DESC_STOPWORDS:
            terms.add(t)
    return terms


def _apply_temporal_snapshots(
    conn: Any,
    project_id: int,
    chapter_num: int,
    ent_map: Dict[int, Dict[str, Any]],
) -> None:
    """Overlay each entity's status & description with its latest snapshot at or before `chapter_num`."""
    if not ent_map:
        return
    try:
        snaps = conn.execute(
            """
            SELECT s.entity_id, s.status, s.description, s.chapter_num
            FROM entity_snapshots s
            JOIN (
                SELECT entity_id, MAX(chapter_num) AS max_ch
                FROM entity_snapshots
                WHERE project_id = ? AND chapter_num <= ?
                GROUP BY entity_id
            ) latest
              ON s.entity_id = latest.entity_id AND s.chapter_num = latest.max_ch
            WHERE s.project_id = ?
            """,
            (project_id, chapter_num, project_id),
        ).fetchall()
    except Exception:
        return

    for s in snaps:
        eid = int(s["entity_id"])
        if eid in ent_map:
            if (s["status"] or "").strip():
                ent_map[eid]["status"] = s["status"]
            if (s["description"] or "").strip():
                ent_map[eid]["description"] = s["description"]
            ent_map[eid]["snapshot_chapter"] = int(s["chapter_num"])


def get_chapter_subgraph(
    project_id: int,
    chapter_num: int,
    text_blob: str,
    max_hops: int = 2,
) -> Tuple[List[Dict[str, Any]], List[Dict[str, Any]]]:
    """
    GraphRAG 3.0 — Timeline-isolated, snapshot-aware, hub-damped 2-hop retrieval:
    1. Only returns entities and relations with effective_chapter <= chapter_num.
    2. Overlays `entity_snapshots` <= chapter_num so editing earlier chapters never leaks late-game states.
    3. Dual-channel seeding: exact name/alias/keyword hits + jieba semantic keyword hits on description.
    4. Stratified quotas & hub damping: prevents high-degree hub nodes (e.g. protagonist) from crowding out
       relevant 2-hop rivals and unresolved foreshadows.
    """
    safe_hops = max(0, min(4, max_hops))
    with db_session() as conn:
        entities = conn.execute(
            """
            SELECT id, name, aliases, category, status, trigger_keywords, description, effective_chapter
            FROM entities
            WHERE project_id = ? AND COALESCE(is_archived, 0) = 0 AND effective_chapter <= ?
            """,
            (project_id, chapter_num),
        ).fetchall()

        relations = conn.execute(
            """
            SELECT r.id, r.source_id, r.target_id, r.relation_type, r.description, r.effective_chapter,
                   s.name AS source_name, t.name AS target_name
            FROM entity_relations r
            JOIN entities s ON r.source_id = s.id
            JOIN entities t ON r.target_id = t.id
            WHERE r.project_id = ? AND r.effective_chapter <= ? AND COALESCE(s.is_archived, 0) = 0 AND COALESCE(t.is_archived, 0) = 0
            """,
            (project_id, chapter_num),
        ).fetchall()

        ent_map: Dict[int, Dict[str, Any]] = {int(e["id"]): dict(e) for e in entities}
        _apply_temporal_snapshots(conn, project_id, chapter_num, ent_map)

    if not ent_map:
        return [], []

    query_terms = _tokenize_query_terms(text_blob)
    rel_list = [dict(r) for r in relations]

    # Compute node degrees for hub-damping (e.g. protagonist connected to 20+ entities)
    degree_map: Dict[int, int] = {eid: 0 for eid in ent_map}
    adj_map: Dict[int, List[Dict[str, Any]]] = {eid: [] for eid in ent_map}
    for r in rel_list:
        s_id = int(r["source_id"])
        t_id = int(r["target_id"])
        if s_id in ent_map and t_id in ent_map:
            degree_map[s_id] = degree_map.get(s_id, 0) + 1
            degree_map[t_id] = degree_map.get(t_id, 0) + 1
            adj_map[s_id].append(r)
            adj_map[t_id].append(r)

    direct_scored: List[Tuple[float, int]] = []
    foreshadow_seeds: List[int] = []

    for eid, e in ent_map.items():
        keys = [e["name"].strip()] if (e["name"] or "").strip() else []
        for extra in (e["aliases"] or "", e["trigger_keywords"] or ""):
            if extra:
                keys.extend(k.strip() for k in _KEY_SPLIT_RE.split(extra) if len(k.strip()) >= 2)

        hit_score = 0.0
        for idx_k, k in enumerate(keys):
            if k and k in text_blob:
                hit_score += 10.0 if idx_k == 0 else 6.5

        # Channel 2: semantic/keyword overlap on description (catches pronouns/epithets/roles)
        if hit_score == 0.0 and query_terms:
            desc_blob = f"{e.get('description') or ''} {e.get('aliases') or ''} {e.get('trigger_keywords') or ''}"
            if desc_blob.strip():
                overlap = sum(1 for qt in query_terms if qt in desc_blob)
                if overlap >= 2:
                    hit_score += min(5.5, overlap * 1.8)

        if hit_score > 0.0:
            direct_scored.append((hit_score, eid))
        elif e["category"] == "伏笔" and e["status"] != "已回收":
            foreshadow_seeds.append(eid)

    direct_scored.sort(key=lambda x: (-x[0], x[1]))
    direct_seeds = [eid for _, eid in direct_scored[:10]]
    reserved_foreshadows = [eid for eid in foreshadow_seeds if eid not in set(direct_seeds)][:4]

    # Weighted, hub-damped BFS expansion from direct seeds
    seed_set: Set[int] = set(direct_seeds)
    visited: Set[int] = set(direct_seeds)
    neighbor_scores: Dict[int, float] = {}
    candidate_rels: Dict[int, Tuple[float, Dict[str, Any]]] = {}

    frontier: Dict[int, float] = {eid: sc for sc, eid in direct_scored[:10]}
    for hop in range(1, safe_hops + 1):
        if not frontier:
            break
        next_frontier: Dict[int, float] = {}
        hop_decay = 1.0 if hop == 1 else 0.55
        for curr_id, curr_weight in frontier.items():
            deg = max(1, degree_map.get(curr_id, 1))
            # Hub damping: super-nodes (degree >= 6) propagate lower generic weight
            hub_factor = 1.0 / (1.0 + 0.35 * max(0, deg - 3))
            for r in adj_map.get(curr_id, []):
                src_id = int(r["source_id"])
                tgt_id = int(r["target_id"])
                other_id = tgt_id if src_id == curr_id else src_id
                if other_id not in ent_map:
                    continue

                rel_type = str(r.get("relation_type") or "")
                rel_desc = str(r.get("description") or "")
                rel_bonus = 1.5 if any(hp in rel_type for hp in _HIGH_PRIORITY_REL_TYPES) else 1.0
                if query_terms and rel_desc and any(qt in rel_desc for qt in query_terms):
                    rel_bonus += 1.2

                edge_score = curr_weight * hop_decay * hub_factor * rel_bonus
                rid = int(r["id"])
                prev_r = candidate_rels.get(rid)
                if prev_r is None or edge_score > prev_r[0]:
                    candidate_rels[rid] = (edge_score, r)

                if other_id not in seed_set:
                    # Extra relevance boost if neighbor's description overlaps current chapter text
                    other_desc = str(ent_map[other_id].get("description") or "")
                    q_boost = 2.0 if (query_terms and any(qt in other_desc for qt in query_terms)) else 0.0
                    total_n_score = edge_score + q_boost
                    if total_n_score > neighbor_scores.get(other_id, 0.0):
                        neighbor_scores[other_id] = total_n_score
                if other_id not in visited:
                    if edge_score > next_frontier.get(other_id, 0.0):
                        next_frontier[other_id] = edge_score
        for nid in next_frontier:
            visited.add(nid)
        frontier = next_frontier

    # Stratified final entity selection (total <= 18):
    # up to 10 direct seeds + up to 6 highest-scored neighbors + up to 4 reserved unresolved foreshadows
    ranked_neighbors = [
        eid
        for eid, _ in sorted(neighbor_scores.items(), key=lambda kv: (-kv[1], kv[0]))
        if eid not in seed_set
    ]
    final_ids: List[int] = list(direct_seeds)
    final_set: Set[int] = set(final_ids)

    neighbor_budget = max(4, 14 - len(final_ids))
    for nid in ranked_neighbors[:neighbor_budget]:
        if nid not in final_set:
            final_ids.append(nid)
            final_set.add(nid)

    for fid in reserved_foreshadows:
        if fid not in final_set and len(final_ids) < 18:
            final_ids.append(fid)
            final_set.add(fid)

    # Top up with remaining neighbors if still under 18
    for nid in ranked_neighbors[neighbor_budget:]:
        if len(final_ids) >= 18:
            break
        if nid not in final_set:
            final_ids.append(nid)
            final_set.add(nid)

    # Select relations whose endpoints are relevant (both in final_set prioritized)
    scored_rels: List[Tuple[float, Dict[str, Any]]] = []
    for rid, (sc, r) in candidate_rels.items():
        both_in = (int(r["source_id"]) in final_set) and (int(r["target_id"]) in final_set)
        scored_rels.append((sc + (5.0 if both_in else 0.0), r))
    scored_rels.sort(key=lambda x: (-x[0], int(x[1]["id"])))

    final_entities = [ent_map[eid] for eid in final_ids if eid in ent_map][:18]
    final_relations = [r for _, r in scored_rels][:20]
    return final_entities, final_relations
