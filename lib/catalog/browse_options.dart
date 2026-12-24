import 'catalog.dart';

/// Options displayed by both the desktop and mobile library.
const sheetSize = 36;
const genres = [
  '全部类型',
  '剧情',
  '科幻',
  '喜剧',
  '动作',
  '犯罪',
  '动画',
  '悬疑',
  '爱情',
  '惊悚',
  '战争',
  '恐怖',
  '纪录',
  '历史',
  '灾难',
  '奇幻',
  '冒险',
];
const regions = ['不限地区', '华语', '香港', '台湾', '日本', '韩国', '美国', '英国', '法国', '欧美', '印度', '其他'];
const years = ['不限年代', '近两年', '2020 年代', '2010 年代', '2000 年代', '90 年代', '更早'];
const tiers = ['不限画质', '4K', '2K', '1080p', '720p'];
const order = {
  CatalogSort.recommended: '默认顺序',
  CatalogSort.newest: '较新上映',
  CatalogSort.oldest: '较早上映',
  CatalogSort.shortest: '片长由短到长',
  CatalogSort.longest: '片长由长到短',
  CatalogSort.title: '片名排序',
  CatalogSort.quality: '画质优先',
};
const btScopes = ['全部', '原片升级', '只看俄站', '俄站升级'];
