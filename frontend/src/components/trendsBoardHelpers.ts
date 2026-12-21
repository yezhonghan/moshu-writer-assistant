import type { FanqieCategoryGroup, QidianBoardItem } from '../types';

export const FQ_BASE_URL = 'https://' + 'fanqienovel.com';
export const QD_BASE_URL = 'https://' + 'www.qidian.com';
export const FQ_APP_API_URL =
  'https://' + 'api5-normal-sinfonlinea.' + 'fqnovel.com' + '/reading/bookapi/bookmall/' + 'cell/change/v1';
export const FQ_APP_CELL_ID = '7098235271900037133';

export interface FanqieAppBoardDef {
  algo_type: string;
  name: string;
  desc: string;
  limit: number;
  is_author_rank?: boolean;
}

export interface FanqieCategory {
  id: string;
  name: string;
}

export const FANQIE_APP_BOARDS: FanqieAppBoardDef[] = [
  { algo_type: '101', name: '推荐榜', desc: '根据阅读热度排行', limit: 30 },
  { algo_type: '100', name: '完本榜', desc: '根据完本人气排行', limit: 30 },
  { algo_type: '200', name: '巅峰榜', desc: '根据全站综合在读排行', limit: 30 },
  { algo_type: '201', name: '听书榜', desc: '根据听书热门排行', limit: 30 },
  { algo_type: '104', name: '口碑榜', desc: '根据高口碑在读排行', limit: 30 },
  { algo_type: '111', name: '阅读榜', desc: '根据实时阅读人数排行', limit: 30 },
  { algo_type: '205', name: '作者榜', desc: '热门签约作者排行（最多 50 位）', limit: 50, is_author_rank: true },
  { algo_type: '115', name: '高分榜', desc: '根据读者评分排行', limit: 30 },
  { algo_type: '109', name: '追更榜', desc: '根据追更热度排行', limit: 30 },
  { algo_type: '110', name: '热评榜', desc: '根据热评互动排行', limit: 30 },
  { algo_type: '102', name: '黑马榜', desc: '根据新粉丝增速排行', limit: 30 },
  { algo_type: '103', name: '热搜榜', desc: '根据站内搜索热度排行', limit: 30 },
  { algo_type: '146', name: '人气榜', desc: '根据综合人气在读排行', limit: 30 },
  { algo_type: '108', name: '新书榜', desc: '新书潜力热度排行', limit: 30 },
];

export const FANQIE_APP_CATEGORIES: FanqieCategory[] = [
  { id: '0', name: '全部' },
  { id: '37', name: '穿越' },
  { id: '19', name: '系统' },
  { id: '1', name: '都市' },
  { id: '3', name: '现代言情' },
  { id: '7', name: '玄幻' },
  { id: '5', name: '古代言情' },
  { id: '36', name: '重生' },
  { id: '452', name: '架空' },
  { id: '511', name: '东方玄幻' },
  { id: '522', name: '打脸' },
  { id: '259', name: '奇幻仙侠' },
  { id: '262', name: '都市脑洞' },
  { id: '8', name: '科幻末世' },
  { id: '257', name: '玄幻脑洞' },
  { id: '1079', name: '衍生' },
];

export const FANQIE_MALE_CATS: FanqieCategory[] = [
  { id: '1141', name: '西方奇幻' },
  { id: '1140', name: '东方仙侠' },
  { id: '8', name: '科幻末世' },
  { id: '261', name: '都市日常' },
  { id: '124', name: '都市修真' },
  { id: '1014', name: '都市高武' },
  { id: '273', name: '历史古代' },
  { id: '27', name: '战神赘婿' },
  { id: '263', name: '都市种田' },
  { id: '258', name: '传统玄幻' },
  { id: '272', name: '历史脑洞' },
  { id: '539', name: '悬疑脑洞' },
  { id: '262', name: '都市脑洞' },
  { id: '257', name: '玄幻脑洞' },
  { id: '751', name: '悬疑灵异' },
  { id: '504', name: '抗战谍战' },
  { id: '746', name: '游戏体育' },
  { id: '718', name: '动漫衍生' },
  { id: '1016', name: '男频衍生' },
];

export const FANQIE_FEMALE_CATS: FanqieCategory[] = [
  { id: '267', name: '现言脑洞' },
  { id: '246', name: '宫斗宅斗' },
  { id: '253', name: '古言脑洞' },
  { id: '248', name: '玄幻言情' },
  { id: '749', name: '青春甜宠' },
  { id: '748', name: '豪门总裁' },
  { id: '750', name: '职场婚恋' },
  { id: '539', name: '悬疑脑洞' },
  { id: '8', name: '科幻末世' },
];

export const FANQIE_GROUPS: FanqieCategoryGroup[] = [
  { key: 'male_read', label: '男频阅读榜', gender: '1', rtype: '2', categories: FANQIE_MALE_CATS },
  { key: 'male_new', label: '男频新书榜', gender: '1', rtype: '1', categories: FANQIE_MALE_CATS },
  { key: 'female_read', label: '女频阅读榜', gender: '0', rtype: '2', categories: FANQIE_FEMALE_CATS },
  { key: 'female_new', label: '女频新书榜', gender: '0', rtype: '1', categories: FANQIE_FEMALE_CATS },
];

export const QIDIAN_BOARDS: QidianBoardItem[] = [
  { id: 'qidian_yuepiao', name: '月票榜', url: `${QD_BASE_URL}/rank/yuepiao/`, group: 'hot' },
  { id: 'qidian_hotsales', name: '畅销榜', url: `${QD_BASE_URL}/rank/hotsales/`, group: 'hot' },
  { id: 'qidian_readindex', name: '阅读指数榜', url: `${QD_BASE_URL}/rank/readindex/`, group: 'hot' },
  { id: 'qidian_recom', name: '推荐票榜', url: `${QD_BASE_URL}/rank/recom/`, group: 'hot' },
  { id: 'qidian_collect', name: '收藏榜', url: `${QD_BASE_URL}/rank/collect/`, group: 'hot' },
  { id: 'qidian_sign_new', name: '签约作家新书榜', url: `${QD_BASE_URL}/rank/signnewbook/`, group: 'new' },
  { id: 'qidian_pub_new', name: '公众作者新书榜', url: `${QD_BASE_URL}/rank/pubnewbook/`, group: 'new' },
];

export const normalizeRankUrl = (u: string) => u.trim().replace(/\/+$/, '');

export const isSearchBoardUrl = (u?: string) => /\/so\/|\/search\//i.test(u || '');

export const isFanqieAppRankUrl = (u?: string) => {
  const low = (u || '').toLowerCase();
  return low.includes('fqnovel.com') && low.includes('bookmall') && (low.includes(FQ_APP_CELL_ID) || low.includes('algo_type='));
};

export const buildFanqieAppBoard = (algoType: string, catId: string, gender: '1' | '0') => {
  const boardDef = FANQIE_APP_BOARDS.find((b) => b.algo_type === algoType) || FANQIE_APP_BOARDS[0];
  const catDef = FANQIE_APP_CATEGORIES.find((c) => c.id === catId) || FANQIE_APP_CATEGORIES[0];
  const genderLabel = gender === '0' ? '女频' : '男频';
  const limit = boardDef.is_author_rank ? 50 : 30;
  const qs = new URLSearchParams({
    cell_id: FQ_APP_CELL_ID,
    aid: '1967',
    change_type: '1',
    algo_type: boardDef.algo_type,
    support_gender_list: 'true',
    category_id: catDef.id,
    cell_gender: gender,
    offset: '0',
    limit: String(limit),
  });
  const catSuffix = catDef.id === '0' ? '' : `·${catDef.name}`;
  return {
    name: `番茄APP·${genderLabel}${boardDef.name}${catSuffix}`,
    url: `${FQ_APP_API_URL}?${qs.toString()}`,
    limit,
    boardDef,
  };
};

export const parseFanqieAppUrlParams = (u: string): { algoType: string; catId: string; gender: '1' | '0' } => {
  try {
    const parsed = new URL(u);
    const algoType = parsed.searchParams.get('algo_type') || '101';
    const catId = parsed.searchParams.get('category_id') || '0';
    const gender = parsed.searchParams.get('cell_gender') === '0' ? '0' : '1';
    return { algoType, catId, gender };
  } catch {
    return { algoType: '101', catId: '0', gender: '1' };
  }
};

export const extractKeywordFromSearchUrl = (u?: string): string => {
  const raw = (u || '').trim();
  const mQd = raw.match(/\/so\/([^/?#]+?)(?:\.html)?(?:[?#]|$)/i);
  if (mQd) {
    try {
      return decodeURIComponent(mQd[1]);
    } catch {
      return mQd[1];
    }
  }
  const mFq = raw.match(/\/search\/([^/?#]+)(?:[?#]|$)/i);
  if (mFq) {
    try {
      return decodeURIComponent(mFq[1]);
    } catch {
      return mFq[1];
    }
  }
  return '';
};

export const buildSearchBoard = (plat: 'fanqie' | 'qidian', kw: string) => {
  const cleanKw = kw.trim();
  const encoded = encodeURIComponent(cleanKw);
  if (plat === 'qidian') {
    return {
      name: `起点搜索·${cleanKw}`,
      url: `${QD_BASE_URL}/so/${encoded}.html`,
    };
  }
  return {
    name: `番茄搜索·${cleanKw}`,
    url: `${FQ_BASE_URL}/search/${encoded}`,
  };
};

export const resolveBookUrl = (platform?: string, bookId?: string, bookUrl?: string): string => {
  const u = (bookUrl || '').trim();
  if (u) return u;
  const bid = (bookId || '').trim();
  if (!bid) return '';
  if (platform === 'fanqie') return `${FQ_BASE_URL}/page/${bid}`;
  if (platform === 'qidian') return `${QD_BASE_URL}/book/${bid}/`;
  return '';
};

export const formatDeconstructStatusChip = (mode?: string, chapters?: number): { text: string; cls: string } => {
  const ch = chapters || 0;
  if (mode === 'local_rag_fulltext') {
    return {
      text: `已拆前 ${ch} 章 · 全文实拆`,
      cls: 'border-emerald-500/30 bg-emerald-500/10 text-emerald-400',
    };
  }
  if (mode === 'online_free_chapters') {
    return {
      text: `已拆前 ${ch} 章 · 在线实拆`,
      cls: 'border-sky-500/30 bg-sky-500/10 text-sky-400',
    };
  }
  return {
    text: `已拆前 ${ch} 章 · 仅简介推演`,
    cls: 'border-amber-500/35 bg-amber-500/10 text-amber-400',
  };
};
