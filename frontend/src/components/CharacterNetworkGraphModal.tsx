import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import {
  Check,
  Edit3,
  EyeOff,
  Loader2,
  Maximize2,
  Network,
  Plus,
  RotateCcw,
  Search,
  Trash2,
  X,
  ZoomIn,
  ZoomOut,
} from 'lucide-react';
import { characterGraphApi } from '../api';
import type {
  CharacterGraphEdge,
  CharacterGraphNode,
  CharacterGraphResponse,
  CharacterRelationKind,
} from '../types';
import { ModalShell } from './ui/ModalShell';

interface CharacterNetworkGraphModalProps {
  projectId: number;
  projectTitle?: string;
  maxChapterNum: number;
  onClose: () => void;
  onRelationsChanged?: () => void;
  onToast?: (msg: string) => void;
}

interface NodePos {
  x: number;
  y: number;
}

const KIND_META: Record<
  CharacterRelationKind,
  { label: string; color: string; bgClass: string; textClass: string; borderClass: string; dashed: boolean }
> = {
  hostile: {
    label: '敌对',
    color: '#ef4444',
    bgClass: 'bg-red-500/15',
    textClass: 'text-red-400',
    borderClass: 'border-red-500/40',
    dashed: false,
  },
  ally: {
    label: '盟友',
    color: '#10b981',
    bgClass: 'bg-emerald-500/15',
    textClass: 'text-emerald-400',
    borderClass: 'border-emerald-500/40',
    dashed: false,
  },
  interest: {
    label: '利益',
    color: '#f59e0b',
    bgClass: 'bg-amber-500/15',
    textClass: 'text-amber-400',
    borderClass: 'border-amber-500/40',
    dashed: false,
  },
  secret: {
    label: '暗线',
    color: '#a855f7',
    bgClass: 'bg-purple-500/15',
    textClass: 'text-purple-400',
    borderClass: 'border-purple-500/40',
    dashed: true,
  },
};

const CANVAS_W = 860;
const CANVAS_H = 560;
const CX = CANVAS_W / 2;
const CY = CANVAS_H / 2;

function computeForceLayout(
  nodes: CharacterGraphNode[],
  edges: CharacterGraphEdge[]
): Record<string, NodePos> {
  const pos: Record<string, NodePos> = {};
  if (nodes.length === 0) return pos;

  const prot = nodes.find((n) => n.is_protagonist) || nodes[0];
  const coreRest = nodes.filter((n) => n.id !== prot.id && n.is_core);
  const periph = nodes.filter((n) => n.id !== prot.id && !n.is_core);

  pos[prot.id] = { x: CX, y: CY };

  const placeRing = (list: CharacterGraphNode[], rx: number, ry: number, offsetAngle: number) => {
    list.forEach((n, idx) => {
      const angle = offsetAngle + (2 * Math.PI * idx) / Math.max(1, list.length);
      pos[n.id] = {
        x: CX + Math.cos(angle) * rx,
        y: CY + Math.sin(angle) * ry,
      };
    });
  };

  placeRing(coreRest, 175, 138, -Math.PI / 2);
  placeRing(periph, 325, 228, -Math.PI / 2 + 0.25);

  const ids = nodes.map((n) => n.id);
  const vx: Record<string, number> = {};
  const vy: Record<string, number> = {};
  ids.forEach((id) => {
    vx[id] = 0;
    vy[id] = 0;
  });

  // Deterministic lightweight force relaxation (zero external deps)
  const iterations = Math.min(85, Math.max(35, nodes.length * 3));
  for (let step = 0; step < iterations; step++) {
    const temp = 1 - step / iterations;
    // Repulsion between every pair
    for (let i = 0; i < ids.length; i++) {
      for (let j = i + 1; j < ids.length; j++) {
        const a = ids[i];
        const b = ids[j];
        let dx = pos[a].x - pos[b].x;
        let dy = pos[a].y - pos[b].y;
        const distSq = dx * dx + dy * dy + 0.01;
        const dist = Math.sqrt(distSq);
        const minDist = 78;
        const rep = dist < minDist ? (minDist * minDist * 2.2) / distSq : 4200 / distSq;
        const fx = (dx / dist) * rep;
        const fy = (dy / dist) * rep;
        if (a !== prot.id) {
          vx[a] += fx;
          vy[a] += fy;
        }
        if (b !== prot.id) {
          vx[b] -= fx;
          vy[b] -= fy;
        }
      }
    }

    // Spring attraction along edges
    for (const e of edges) {
      if (!pos[e.source] || !pos[e.target]) continue;
      const dx = pos[e.target].x - pos[e.source].x;
      const dy = pos[e.target].y - pos[e.source].y;
      const dist = Math.sqrt(dx * dx + dy * dy) || 1;
      const ideal = e.source === prot.id || e.target === prot.id ? 175 : 135;
      const force = (dist - ideal) * 0.045;
      const fx = (dx / dist) * force;
      const fy = (dy / dist) * force;
      if (e.source !== prot.id) {
        vx[e.source] += fx;
        vy[e.source] += fy;
      }
      if (e.target !== prot.id) {
        vx[e.target] -= fx;
        vy[e.target] -= fy;
      }
    }

    // Weak gravity toward canvas center + clamp inside viewport padding
    for (const id of ids) {
      if (id === prot.id) continue;
      vx[id] += (CX - pos[id].x) * 0.01;
      vy[id] += (CY - pos[id].y) * 0.012;
      const maxStep = 14 * temp + 1.5;
      const mag = Math.sqrt(vx[id] * vx[id] + vy[id] * vy[id]) || 1;
      const scale = mag > maxStep ? maxStep / mag : 1;
      pos[id].x = Math.max(54, Math.min(CANVAS_W - 54, pos[id].x + vx[id] * scale * 0.55));
      pos[id].y = Math.max(44, Math.min(CANVAS_H - 44, pos[id].y + vy[id] * scale * 0.55));
      vx[id] *= 0.4;
      vy[id] *= 0.4;
    }
  }

  return pos;
}

export function CharacterNetworkGraphModal({
  projectId,
  projectTitle,
  maxChapterNum,
  onClose,
  onRelationsChanged,
  onToast,
}: CharacterNetworkGraphModalProps) {
  const [data, setData] = useState<CharacterGraphResponse | null>(null);
  const [loading, setLoading] = useState(true);
  const [chapterNum, setChapterNum] = useState<number>(9999);
  const [kindFilter, setKindFilter] = useState<'all' | CharacterRelationKind>('all');
  const [coreOnly, setCoreOnly] = useState(false);
  const [searchQuery, setSearchQuery] = useState('');
  const [selectedNodeId, setSelectedNodeId] = useState<string | null>(null);
  const [zoom, setZoom] = useState(1);
  const [positions, setPositions] = useState<Record<string, NodePos>>({});
  const [draggingId, setDraggingId] = useState<string | null>(null);
  const svgRef = useRef<SVGSVGElement | null>(null);

  // Add / Edit edge form state
  const [showEdgeForm, setShowEdgeForm] = useState(false);
  const [editingRelationId, setEditingRelationId] = useState<number | null>(null);
  const [edgeSource, setEdgeSource] = useState('');
  const [edgeTarget, setEdgeTarget] = useState('');
  const [edgeType, setEdgeType] = useState('敌对');
  const [edgeDesc, setEdgeDesc] = useState('');
  const [savingEdge, setSavingEdge] = useState(false);

  const notify = useCallback(
    (msg: string) => {
      if (onToast) onToast(msg);
    },
    [onToast]
  );

  const fetchGraph = useCallback(async () => {
    setLoading(true);
    try {
      const res = await characterGraphApi.getGraph(projectId, chapterNum);
      setData(res);
      setPositions(computeForceLayout(res.nodes, res.edges));
    } catch (err) {
      notify(err instanceof Error ? err.message : '加载人物关系网失败');
    } finally {
      setLoading(false);
    }
  }, [projectId, chapterNum, notify]);

  useEffect(() => {
    void fetchGraph();
  }, [fetchGraph]);

  const filteredData = useMemo(() => {
    if (!data) return { nodes: [] as CharacterGraphNode[], edges: [] as CharacterGraphEdge[] };
    const q = searchQuery.trim().toLowerCase();
    let candidateNodes = data.nodes;
    if (coreOnly) {
      candidateNodes = candidateNodes.filter((n) => n.is_core || n.is_protagonist);
    }
    const allowedIds = new Set(candidateNodes.map((n) => n.id));
    let candidateEdges = data.edges.filter(
      (e) =>
        allowedIds.has(e.source) &&
        allowedIds.has(e.target) &&
        (kindFilter === 'all' || e.semantic_kind === kindFilter)
    );
    if (q) {
      const matchIds = new Set(
        candidateNodes.filter((n) => n.name.toLowerCase().includes(q) || (n.stance || '').toLowerCase().includes(q)).map((n) => n.id)
      );
      candidateEdges = candidateEdges.filter((e) => matchIds.has(e.source) || matchIds.has(e.target));
      candidateNodes = candidateNodes.filter(
        (n) => matchIds.has(n.id) || candidateEdges.some((e) => e.source === n.id || e.target === n.id)
      );
    }
    return { nodes: candidateNodes, edges: candidateEdges };
  }, [data, coreOnly, kindFilter, searchQuery]);

  // 1-hop neighborhood focus
  const focusSets = useMemo(() => {
    if (!selectedNodeId) return null;
    const neighbors = new Set<string>([selectedNodeId]);
    const incidentEdges = new Set<string>();
    for (const e of filteredData.edges) {
      if (e.source === selectedNodeId || e.target === selectedNodeId) {
        neighbors.add(e.source);
        neighbors.add(e.target);
        incidentEdges.add(e.id);
      }
    }
    return { neighbors, incidentEdges };
  }, [selectedNodeId, filteredData.edges]);

  const selectedNode = useMemo(
    () => (data?.nodes || []).find((n) => n.id === selectedNodeId) || null,
    [data, selectedNodeId]
  );

  const selectedNodeEdges = useMemo(() => {
    if (!selectedNodeId || !data) return [];
    return data.edges.filter((e) => e.source === selectedNodeId || e.target === selectedNodeId);
  }, [data, selectedNodeId]);

  const handleResetLayout = () => {
    if (!data) return;
    setPositions(computeForceLayout(data.nodes, data.edges));
    setZoom(1);
    setSelectedNodeId(null);
  };

  const handleSvgPointerMove = (evt: React.PointerEvent<SVGSVGElement>) => {
    if (!draggingId || !svgRef.current) return;
    const rect = svgRef.current.getBoundingClientRect();
    const x = ((evt.clientX - rect.left) / rect.width) * CANVAS_W;
    const y = ((evt.clientY - rect.top) / rect.height) * CANVAS_H;
    setPositions((prev) => ({
      ...prev,
      [draggingId]: {
        x: Math.max(40, Math.min(CANVAS_W - 40, x)),
        y: Math.max(36, Math.min(CANVAS_H - 36, y)),
      },
    }));
  };

  const openAddEdge = (presetSource = '') => {
    setEditingRelationId(null);
    setEdgeSource(presetSource || selectedNodeId || '');
    setEdgeTarget('');
    setEdgeType('敌对');
    setEdgeDesc('');
    setShowEdgeForm(true);
  };

  const openEditEdge = (edge: CharacterGraphEdge) => {
    setEditingRelationId(edge.is_manual ? edge.relation_id : null);
    setEdgeSource(edge.source_name);
    setEdgeTarget(edge.target_name);
    setEdgeType(edge.relation_type || KIND_META[edge.semantic_kind].label);
    setEdgeDesc(edge.description || edge.label || '');
    setShowEdgeForm(true);
  };

  const handleSaveEdge = async () => {
    const src = edgeSource.trim();
    const dst = edgeTarget.trim();
    if (!src || !dst || src === dst) {
      notify('请填写两个不同的角色名称');
      return;
    }
    setSavingEdge(true);
    try {
      await characterGraphApi.upsertEdge(projectId, {
        source_name: src,
        target_name: dst,
        relation_type: edgeType.trim() || '利益',
        description: edgeDesc.trim(),
        effective_chapter: chapterNum >= 9999 ? 0 : chapterNum,
        relation_id: editingRelationId,
      });
      setShowEdgeForm(false);
      notify(editingRelationId ? '已更新关系连线' : '已新增关系连线');
      await fetchGraph();
      onRelationsChanged?.();
    } catch (err) {
      notify(err instanceof Error ? err.message : '保存关系连线失败');
    } finally {
      setSavingEdge(false);
    }
  };

  const handleDeleteOrHideEdge = async (edge: CharacterGraphEdge) => {
    try {
      if (edge.is_manual && edge.relation_id != null) {
        await characterGraphApi.deleteRelation(projectId, edge.relation_id);
        notify(`已删除关系：${edge.source_name} → ${edge.target_name}`);
      } else {
        await characterGraphApi.hideParsedEdge(projectId, edge.edge_key);
        notify(`已隐藏自动解析关系：${edge.source_name} → ${edge.target_name}`);
      }
      await fetchGraph();
      onRelationsChanged?.();
    } catch (err) {
      notify(err instanceof Error ? err.message : '移除关系失败');
    }
  };

  const stats = data?.stats;
  const allNames = useMemo(() => (data?.nodes || []).map((n) => n.name), [data]);

  return (
    <ModalShell
      onClose={onClose}
      maxWidthClass="max-w-6xl"
      heightClass="max-h-[92vh]"
      title={
        <>
          <Network className="w-4 h-4 text-slate-300" />
          <span>人物关系网状图{projectTitle ? ` · ${projectTitle}` : ''}</span>
          {stats && (
            <span className="rounded-md border border-slate-800 bg-slate-950 px-2 py-0.5 text-[10px] font-normal text-slate-300 tabular-nums">
              {stats.total_nodes} 角色 · {stats.total_edges} 条关系
            </span>
          )}
        </>
      }
      bodyClassName="flex-1 overflow-hidden p-4 flex flex-col gap-3"
    >
      {/* Top Controls Bar */}
      <div className="rounded-xl border border-slate-800 bg-slate-950 px-3.5 py-2.5 flex flex-wrap items-center gap-2 text-xs shrink-0">
        {/* Search */}
        <div className="relative flex-1 min-w-40 max-w-60">
          <Search className="w-3.5 h-3.5 text-slate-500 absolute left-2.5 top-1/2 -translate-y-1/2 pointer-events-none" />
          <input
            type="text"
            value={searchQuery}
            onChange={(e) => setSearchQuery(e.target.value)}
            placeholder="搜索角色或阵营…"
            className="w-full rounded-lg border border-slate-800 bg-slate-900 pl-8 pr-7 py-1 text-xs text-slate-100 placeholder:text-slate-500 focus:outline-none focus:border-slate-600"
          />
          {searchQuery && (
            <button
              type="button"
              onClick={() => setSearchQuery('')}
              className="absolute right-2 top-1/2 -translate-y-1/2 text-slate-500 hover:text-slate-300 cursor-pointer"
              title="清空搜索"
            >
              <X className="w-3 h-3" />
            </button>
          )}
        </div>

        {/* Semantic Filters */}
        <div className="flex items-center gap-1 flex-wrap">
          <button
            type="button"
            onClick={() => setKindFilter('all')}
            className={`px-2 py-1 rounded-md border text-[11px] transition cursor-pointer ${
              kindFilter === 'all'
                ? 'border-slate-500 bg-slate-800 text-slate-100 font-medium'
                : 'border-slate-800 bg-slate-900 text-slate-400 hover:text-slate-200'
            }`}
          >
            全部 ({stats?.total_edges ?? 0})
          </button>
          {(['hostile', 'ally', 'interest', 'secret'] as CharacterRelationKind[]).map((k) => {
            const meta = KIND_META[k];
            const cnt =
              k === 'hostile'
                ? stats?.hostile_count ?? 0
                : k === 'ally'
                ? stats?.ally_count ?? 0
                : k === 'interest'
                ? stats?.interest_count ?? 0
                : stats?.secret_count ?? 0;
            const active = kindFilter === k;
            return (
              <button
                key={k}
                type="button"
                onClick={() => setKindFilter(active ? 'all' : k)}
                className={`px-2 py-1 rounded-md border text-[11px] inline-flex items-center gap-1.5 transition cursor-pointer ${
                  active
                    ? `${meta.bgClass} ${meta.borderClass} ${meta.textClass} font-medium`
                    : 'border-slate-800 bg-slate-900 text-slate-400 hover:text-slate-200'
                }`}
              >
                <span
                  className="inline-block w-3 h-0.5 shrink-0"
                  style={{
                    backgroundColor: meta.dashed ? 'transparent' : meta.color,
                    borderTop: meta.dashed ? `2px dashed ${meta.color}` : 'none',
                  }}
                />
                {meta.label} ({cnt})
              </button>
            );
          })}
        </div>

        {/* Core vs All */}
        <button
          type="button"
          onClick={() => setCoreOnly((v) => !v)}
          className={`px-2 py-1 rounded-md border text-[11px] transition cursor-pointer ${
            coreOnly
              ? 'border-amber-500/40 bg-amber-500/15 text-amber-300 font-medium'
              : 'border-slate-800 bg-slate-900 text-slate-400 hover:text-slate-200'
          }`}
          title="仅显示主角、核心角色及高频节点"
        >
          {coreOnly ? '仅核心' : '全部节点'}
        </button>

        {/* Actions */}
        <div className="ml-auto flex items-center gap-1.5">
          <button
            type="button"
            onClick={() => openAddEdge()}
            className="inline-flex items-center gap-1 rounded-md border border-slate-700 bg-slate-800 px-2.5 py-1 text-[11px] font-medium text-slate-100 hover:bg-slate-700 transition cursor-pointer"
          >
            <Plus className="w-3 h-3" />
            新增关系
          </button>
          <button
            type="button"
            onClick={() => setZoom((z) => Math.max(0.65, Number((z - 0.15).toFixed(2))))}
            className="p-1 rounded-md border border-slate-800 bg-slate-900 text-slate-300 hover:border-slate-600 cursor-pointer"
            title="缩小"
          >
            <ZoomOut className="w-3.5 h-3.5" />
          </button>
          <span className="text-[11px] tabular-nums text-slate-400 w-9 text-center">
            {Math.round(zoom * 100)}%
          </span>
          <button
            type="button"
            onClick={() => setZoom((z) => Math.min(1.85, Number((z + 0.15).toFixed(2))))}
            className="p-1 rounded-md border border-slate-800 bg-slate-900 text-slate-300 hover:border-slate-600 cursor-pointer"
            title="放大"
          >
            <ZoomIn className="w-3.5 h-3.5" />
          </button>
          <button
            type="button"
            onClick={handleResetLayout}
            className="inline-flex items-center gap-1 p-1 px-2 rounded-md border border-slate-800 bg-slate-900 text-slate-300 hover:border-slate-600 text-[11px] cursor-pointer"
            title="重置布局与视角"
          >
            <RotateCcw className="w-3 h-3" />
            重置
          </button>
        </div>
      </div>

      {/* Main Split Area */}
      <div className="flex-1 min-h-0 flex gap-3">
        {/* SVG Network Canvas */}
        <div className="flex-1 min-w-0 rounded-xl border border-slate-800 bg-slate-950 relative overflow-hidden flex flex-col">
          {loading ? (
            <div className="flex-1 flex items-center justify-center text-xs text-slate-400 gap-2">
              <Loader2 className="w-4 h-4 animate-spin" />
              正在零Token解析人物关系网…
            </div>
          ) : filteredData.nodes.length === 0 ? (
            <div className="flex-1 flex flex-col items-center justify-center text-xs text-slate-400 gap-2 p-6 text-center">
              <Network className="w-8 h-8 opacity-40" />
              <p>未找到匹配的角色节点。可先生成「人物矩阵」或点击右上角「新增关系」。</p>
            </div>
          ) : (
            <svg
              ref={svgRef}
              viewBox={`0 0 ${CANVAS_W} ${CANVAS_H}`}
              className="w-full h-full select-none touch-none"
              onPointerMove={handleSvgPointerMove}
              onPointerUp={() => setDraggingId(null)}
              onPointerLeave={() => setDraggingId(null)}
              onClick={() => setSelectedNodeId(null)}
            >
              <defs>
                {(['hostile', 'ally', 'interest', 'secret'] as CharacterRelationKind[]).map((k) => (
                  <marker
                    key={k}
                    id={`char-arrow-${k}`}
                    viewBox="0 0 10 10"
                    refX="25"
                    refY="5"
                    markerWidth="6"
                    markerHeight="6"
                    orient="auto-start-reverse"
                  >
                    <path d="M 0 1.5 L 10 5 L 0 8.5 z" fill={KIND_META[k].color} opacity="0.88" />
                  </marker>
                ))}
              </defs>

              <g transform={`translate(${CX * (1 - zoom)}, ${CY * (1 - zoom)}) scale(${zoom})`}>
                {/* Edges */}
                {filteredData.edges.map((e, idx) => {
                  const p1 = positions[e.source];
                  const p2 = positions[e.target];
                  if (!p1 || !p2) return null;
                  const meta = KIND_META[e.semantic_kind] || KIND_META.interest;
                  const isHighlighted = !focusSets || focusSets.incidentEdges.has(e.id);
                  // Slight curve offset so bidirectional edges don't overlap
                  const dx = p2.x - p1.x;
                  const dy = p2.y - p1.y;
                  const len = Math.sqrt(dx * dx + dy * dy) || 1;
                  const hasReverse = filteredData.edges.some(
                    (o) => o.source === e.target && o.target === e.source
                  );
                  const curveSign = e.source < e.target ? 1 : -1;
                  const curveOffset = hasReverse ? 20 * curveSign : ((idx % 2 === 0 ? 1 : -1) * 6);
                  const mx = (p1.x + p2.x) / 2 - (dy / len) * curveOffset;
                  const my = (p1.y + p2.y) / 2 + (dx / len) * curveOffset;
                  const lx = (p1.x + 2 * mx + p2.x) / 4;
                  const ly = (p1.y + 2 * my + p2.y) / 4;

                  return (
                    <g
                      key={e.id}
                      opacity={isHighlighted ? 1 : 0.14}
                      className="transition-opacity duration-150"
                    >
                      <path
                        d={`M ${p1.x} ${p1.y} Q ${mx} ${my} ${p2.x} ${p2.y}`}
                        fill="none"
                        stroke={meta.color}
                        strokeWidth={focusSets && isHighlighted ? 2.2 : e.is_manual ? 1.9 : 1.4}
                        strokeDasharray={meta.dashed ? '6 4' : undefined}
                        markerEnd={e.directed ? `url(#char-arrow-${e.semantic_kind})` : undefined}
                        opacity={focusSets && isHighlighted ? 0.95 : 0.72}
                      />
                      {(!focusSets || isHighlighted) && e.label && (
                        <g transform={`translate(${lx}, ${ly})`}>
                          <rect
                            x={-(Math.min(e.label.length, 6) * 5.2 + 6)}
                            y={-8.5}
                            width={Math.min(e.label.length, 6) * 10.4 + 12}
                            height={17}
                            rx={4}
                            fill="#0f172a"
                            stroke={meta.color}
                            strokeWidth={0.75}
                            opacity={0.92}
                          />
                          <text
                            textAnchor="middle"
                            dominantBaseline="central"
                            fontSize={10}
                            fill="#e2e8f0"
                          >
                            {e.label.length > 6 ? `${e.label.slice(0, 6)}…` : e.label}
                          </text>
                        </g>
                      )}
                    </g>
                  );
                })}

                {/* Nodes */}
                {filteredData.nodes.map((n) => {
                  const p = positions[n.id];
                  if (!p) return null;
                  const isSelected = selectedNodeId === n.id;
                  const isFocused = !focusSets || focusSets.neighbors.has(n.id);
                  const radius = n.is_protagonist ? 24 : n.is_core ? 18 : 13.5;
                  const strokeColor = n.is_protagonist
                    ? '#f59e0b'
                    : isSelected
                    ? '#38bdf8'
                    : n.is_core
                    ? '#94a3b8'
                    : '#475569';
                  const fillColor = n.is_protagonist
                    ? '#78350f'
                    : n.is_core
                    ? '#1e293b'
                    : '#0f172a';

                  return (
                    <g
                      key={n.id}
                      transform={`translate(${p.x}, ${p.y})`}
                      opacity={isFocused ? 1 : 0.2}
                      className="cursor-pointer transition-opacity duration-150"
                      onPointerDown={(evt) => {
                        evt.stopPropagation();
                        setDraggingId(n.id);
                      }}
                      onClick={(evt) => {
                        evt.stopPropagation();
                        setSelectedNodeId((prev) => (prev === n.id ? null : n.id));
                      }}
                    >
                      {isSelected && (
                        <circle
                          r={radius + 6}
                          fill="none"
                          stroke="#38bdf8"
                          strokeWidth={1.8}
                          strokeDasharray="3 3"
                          opacity={0.9}
                        />
                      )}
                      <circle
                        r={radius}
                        fill={fillColor}
                        stroke={strokeColor}
                        strokeWidth={isSelected || n.is_protagonist ? 2.4 : 1.5}
                      />
                      <text
                        textAnchor="middle"
                        dominantBaseline="central"
                        fontSize={n.is_protagonist ? 11.5 : n.is_core ? 10.5 : 9.5}
                        fontWeight={n.is_protagonist || n.is_core ? 600 : 400}
                        fill="#f1f5f9"
                        pointerEvents="none"
                      >
                        {n.name.length > 4 ? `${n.name.slice(0, 4)}` : n.name}
                      </text>
                      {n.name.length > 4 && (
                        <text
                          y={radius + 12}
                          textAnchor="middle"
                          fontSize={9.5}
                          fill="#94a3b8"
                          pointerEvents="none"
                        >
                          {n.name}
                        </text>
                      )}
                      {n.is_protagonist && (
                        <text
                          y={-radius - 7}
                          textAnchor="middle"
                          fontSize={9.5}
                          fill="#fbbf24"
                          fontWeight={600}
                          pointerEvents="none"
                        >
                          主角
                        </text>
                      )}
                    </g>
                  );
                })}
              </g>
            </svg>
          )}

          {/* Bottom Timeline & Hint Bar */}
          <div className="border-t border-slate-800 bg-slate-900/70 px-3.5 py-2 flex flex-wrap items-center gap-3 text-[11px] text-slate-400">
            <span className="font-medium text-slate-300 shrink-0">时间轴：</span>
            <input
              type="range"
              min={0}
              max={Math.max(1, maxChapterNum)}
              value={chapterNum >= 9999 ? Math.max(1, maxChapterNum) : Math.min(chapterNum, Math.max(1, maxChapterNum))}
              onChange={(e) => {
                const v = Number(e.target.value);
                setChapterNum(v >= maxChapterNum ? 9999 : v);
              }}
              className="flex-1 min-w-32 max-w-60 accent-slate-500 cursor-pointer"
            />
            <span className="tabular-nums text-slate-300 w-24 shrink-0">
              {chapterNum >= 9999 ? `最新全量` : `截至第 ${chapterNum} 章`}
            </span>
            <span className="ml-auto hidden sm:inline text-slate-500">
              点击节点聚焦 1-hop 关系 · 拖拽节点调整位置
            </span>
          </div>
        </div>

        {/* Right Detail / Edit Panel */}
        <aside className="w-72 shrink-0 rounded-xl border border-slate-800 bg-slate-950 p-3.5 overflow-y-auto flex flex-col gap-3 text-xs">
          {showEdgeForm ? (
            <div className="space-y-2.5">
              <div className="flex items-center justify-between">
                <h4 className="font-semibold text-slate-100">
                  {editingRelationId ? '编辑关系连线' : '新增关系连线'}
                </h4>
                <button
                  type="button"
                  onClick={() => setShowEdgeForm(false)}
                  className="text-slate-400 hover:text-slate-200 cursor-pointer"
                >
                  <X className="w-3.5 h-3.5" />
                </button>
              </div>
              <datalist id="char-graph-names">
                {allNames.map((nm) => (
                  <option key={nm} value={nm} />
                ))}
              </datalist>
              <div>
                <label className="block text-[11px] text-slate-400 mb-1">起点角色 (A)</label>
                <input
                  list="char-graph-names"
                  value={edgeSource}
                  onChange={(e) => setEdgeSource(e.target.value)}
                  placeholder="例如：霍峥"
                  className="w-full rounded-lg border border-slate-800 bg-slate-900 px-2.5 py-1.5 text-xs text-slate-100 focus:outline-none focus:border-slate-600"
                />
              </div>
              <div>
                <label className="block text-[11px] text-slate-400 mb-1">终点角色 (B)</label>
                <input
                  list="char-graph-names"
                  value={edgeTarget}
                  onChange={(e) => setEdgeTarget(e.target.value)}
                  placeholder="例如：秦朗"
                  className="w-full rounded-lg border border-slate-800 bg-slate-900 px-2.5 py-1.5 text-xs text-slate-100 focus:outline-none focus:border-slate-600"
                />
              </div>
              <div>
                <label className="block text-[11px] text-slate-400 mb-1">关系语义类型</label>
                <div className="grid grid-cols-4 gap-1">
                  {(['敌对', '盟友', '利益', '暗线'] as const).map((rt) => {
                    const active = edgeType === rt;
                    return (
                      <button
                        key={rt}
                        type="button"
                        onClick={() => setEdgeType(rt)}
                        className={`py-1 rounded-md border text-[11px] cursor-pointer ${
                          active
                            ? 'border-slate-500 bg-slate-800 text-slate-100 font-medium'
                            : 'border-slate-800 bg-slate-900 text-slate-400 hover:text-slate-200'
                        }`}
                      >
                        {rt}
                      </button>
                    );
                  })}
                </div>
              </div>
              <div>
                <label className="block text-[11px] text-slate-400 mb-1">简短说明（2~8字更清晰）</label>
                <input
                  value={edgeDesc}
                  onChange={(e) => setEdgeDesc(e.target.value)}
                  placeholder="例如：栽赃、欠药债、暗卖名额"
                  className="w-full rounded-lg border border-slate-800 bg-slate-900 px-2.5 py-1.5 text-xs text-slate-100 focus:outline-none focus:border-slate-600"
                />
              </div>
              <div className="flex items-center gap-2 pt-1">
                <button
                  type="button"
                  disabled={savingEdge}
                  onClick={() => void handleSaveEdge()}
                  className="flex-1 inline-flex items-center justify-center gap-1 rounded-lg bg-slate-100 text-slate-900 font-medium py-1.5 text-xs hover:opacity-90 disabled:opacity-50 cursor-pointer"
                >
                  {savingEdge ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <Check className="w-3.5 h-3.5" />}
                  保存
                </button>
                <button
                  type="button"
                  onClick={() => setShowEdgeForm(false)}
                  className="px-3 py-1.5 rounded-lg border border-slate-800 bg-slate-900 text-slate-300 hover:border-slate-700 cursor-pointer"
                >
                  取消
                </button>
              </div>
            </div>
          ) : selectedNode ? (
            <div className="space-y-3">
              <div className="flex items-start justify-between gap-2">
                <div>
                  <h4 className="font-semibold text-sm text-slate-100 flex items-center gap-1.5">
                    {selectedNode.name}
                    {selectedNode.is_protagonist && (
                      <span className="px-1.5 py-0.5 rounded bg-amber-500/20 text-amber-300 text-[10px] font-medium">
                        主角
                      </span>
                    )}
                    {!selectedNode.is_protagonist && selectedNode.is_core && (
                      <span className="px-1.5 py-0.5 rounded bg-slate-800 text-slate-300 text-[10px]">
                        核心
                      </span>
                    )}
                  </h4>
                  {selectedNode.stage_label && (
                    <p className="text-[11px] text-slate-400 mt-0.5">阶段：{selectedNode.stage_label}</p>
                  )}
                </div>
                <button
                  type="button"
                  onClick={() => setSelectedNodeId(null)}
                  className="text-slate-500 hover:text-slate-300 cursor-pointer"
                  title="退出聚焦"
                >
                  <Maximize2 className="w-3.5 h-3.5" />
                </button>
              </div>

              {(selectedNode.stance || selectedNode.power_level || selectedNode.description) && (
                <div className="rounded-lg border border-slate-800 bg-slate-900/70 p-2.5 space-y-1 text-[11px] text-slate-300">
                  {selectedNode.stance && (
                    <p>
                      <span className="text-slate-500">阵营：</span>
                      {selectedNode.stance}
                    </p>
                  )}
                  {selectedNode.power_level && (
                    <p>
                      <span className="text-slate-500">战力：</span>
                      {selectedNode.power_level}
                    </p>
                  )}
                  {selectedNode.description && (
                    <p className="text-slate-400 leading-relaxed">{selectedNode.description}</p>
                  )}
                </div>
              )}

              <div>
                <div className="text-[11px] text-slate-500 mb-1">
                  已出场章节（{selectedNode.appeared_chapters.length} 章 · 提及 {selectedNode.mention_count} 次）
                </div>
                {selectedNode.appeared_chapters.length > 0 ? (
                  <div className="flex flex-wrap gap-1">
                    {selectedNode.appeared_chapters.slice(0, 16).map((ch) => (
                      <span
                        key={ch}
                        className="px-1.5 py-0.5 rounded bg-slate-900 border border-slate-800 text-[10px] text-slate-300 tabular-nums"
                      >
                        第{ch}章
                      </span>
                    ))}
                  </div>
                ) : (
                  <p className="text-[11px] text-slate-500">暂未在正文中检测到出场记录</p>
                )}
              </div>

              <div className="space-y-1.5">
                <div className="flex items-center justify-between">
                  <span className="text-[11px] font-medium text-slate-300">
                    直接关系 ({selectedNodeEdges.length})
                  </span>
                  <button
                    type="button"
                    onClick={() => openAddEdge(selectedNode.name)}
                    className="text-[11px] text-slate-300 hover:text-white inline-flex items-center gap-0.5 cursor-pointer"
                  >
                    <Plus className="w-3 h-3" />
                    添加
                  </button>
                </div>
                {selectedNodeEdges.length === 0 ? (
                  <p className="text-[11px] text-slate-500">暂无直接连线</p>
                ) : (
                  <div className="space-y-1.5">
                    {selectedNodeEdges.map((e) => {
                      const meta = KIND_META[e.semantic_kind];
                      const other = e.source === selectedNode.id ? e.target_name : e.source_name;
                      const dir = e.source === selectedNode.id ? '→' : '←';
                      return (
                        <div
                          key={e.id}
                          className="rounded-lg border border-slate-800 bg-slate-900/60 p-2 space-y-1"
                        >
                          <div className="flex items-center justify-between gap-1">
                            <button
                              type="button"
                              onClick={() => setSelectedNodeId(other)}
                              className="font-medium text-slate-200 hover:underline truncate cursor-pointer"
                            >
                              {dir} {other}
                            </button>
                            <span
                              className={`px-1.5 py-0.5 rounded border text-[10px] shrink-0 ${meta.bgClass} ${meta.borderClass} ${meta.textClass}`}
                            >
                              {meta.label}
                            </span>
                          </div>
                          <p className="text-[11px] text-slate-400 leading-snug">
                            {e.label}
                            {e.description && e.description !== e.label ? ` · ${e.description}` : ''}
                          </p>
                          <div className="flex items-center justify-between pt-0.5">
                            <span className="text-[10px] text-slate-500">
                              {e.is_manual ? '手动保存' : e.origin === 'structured' ? '结构化解析' : '矩阵推演'}
                            </span>
                            <div className="flex items-center gap-1.5">
                              <button
                                type="button"
                                onClick={() => openEditEdge(e)}
                                className="text-slate-400 hover:text-slate-100 cursor-pointer"
                                title="编辑/覆盖此关系"
                              >
                                <Edit3 className="w-3 h-3" />
                              </button>
                              <button
                                type="button"
                                onClick={() => void handleDeleteOrHideEdge(e)}
                                className="text-slate-400 hover:text-red-400 cursor-pointer"
                                title={e.is_manual ? '删除此关系' : '隐藏此自动解析关系'}
                              >
                                {e.is_manual ? <Trash2 className="w-3 h-3" /> : <EyeOff className="w-3 h-3" />}
                              </button>
                            </div>
                          </div>
                        </div>
                      );
                    })}
                  </div>
                )}
              </div>
            </div>
          ) : (
            <div className="space-y-3">
              <h4 className="font-semibold text-slate-200">图谱说明</h4>
              <div className="space-y-1.5 text-[11px] text-slate-400">
                {(['hostile', 'ally', 'interest', 'secret'] as CharacterRelationKind[]).map((k) => {
                  const meta = KIND_META[k];
                  return (
                    <div key={k} className="flex items-center gap-2">
                      <span
                        className="inline-block w-5 h-0.5 shrink-0"
                        style={{
                          backgroundColor: meta.dashed ? 'transparent' : meta.color,
                          borderTop: meta.dashed ? `2px dashed ${meta.color}` : 'none',
                        }}
                      />
                      <span className={meta.textClass}>{meta.label}</span>
                      <span className="text-slate-500">
                        {k === 'hostile'
                          ? '敌对 / 仇怨 / 死敌'
                          : k === 'ally'
                          ? '盟友 / 恩人 / 师徒'
                          : k === 'interest'
                          ? '利益 / 债主 / 契约'
                          : '暗中勾结 / 信息差'}
                      </span>
                    </div>
                  );
                })}
              </div>
              <div className="rounded-lg border border-slate-800 bg-slate-900/60 p-2.5 text-[11px] text-slate-400 leading-relaxed">
                数据完全由本地人物矩阵与数据库关系表零 Token 实时解析。点击任意角色节点可聚焦 1-hop 直接关系并支持手动增删改。
              </div>
              <div className="space-y-1">
                <div className="text-[11px] text-slate-500">快捷定位角色</div>
                <div className="flex flex-wrap gap-1">
                  {filteredData.nodes.slice(0, 18).map((n) => (
                    <button
                      key={n.id}
                      type="button"
                      onClick={() => setSelectedNodeId(n.id)}
                      className="px-2 py-0.5 rounded border border-slate-800 bg-slate-900 text-[11px] text-slate-300 hover:border-slate-600 cursor-pointer"
                    >
                      {n.name}
                    </button>
                  ))}
                </div>
              </div>
            </div>
          )}
        </aside>
      </div>
    </ModalShell>
  );
}
