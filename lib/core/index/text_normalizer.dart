import 'package:pinyin/pinyin.dart' show ChineseHelper;

/// 提供中文友好的文本规范化，用于导入索引和搜索查询。
///
/// 处理流程：
/// 1. 全角转半角（ASCII 范围）
/// 2. 统一大小写
/// 3. 常见标点替换为空格或去除
/// 4. 合并连续空白
/// 5. 繁体/异体中文归一化为简体（基于 pinyin 包 + 自定义异体字典）
///
/// [version] 用于检测规范化规则变化，变化时需要重建存量索引。
class TextNormalizer {
  /// 当前规范化器版本号。
  /// 每次修改规范化规则（新增异体字、升级转换库等）时应递增，
  /// 触发存量书籍的 normalized_text 与 FTS 索引重建。
  static const String version = '2';

  /// 主规范化方法：将文本转为适合搜索的规范化形式
  static String normalize(String text) {
    String result = text;

    // 1. 全角转半角（ASCII 范围）
    result = _fullWidthToHalfWidth(result);

    // 2. 统一大小写（英文部分）
    result = result.toLowerCase();

    // 3. 常见标点替换为空格或去除
    result = _normalizePunctuation(result);

    // 4. 合并连续空白
    result = result.replaceAll(RegExp(r'\s+'), ' ').trim();

    // 5. 繁体/异体中文归一化为简体
    result = _simplifyChinese(result);

    return result;
  }

  /// 全角字符转半角
  static String _fullWidthToHalfWidth(String text) {
    final buffer = StringBuffer();
    for (final rune in text.runes) {
      if (rune >= 0xFF01 && rune <= 0xFF5E) {
        buffer.writeCharCode(rune - 0xFEE0);
      } else if (rune == 0x3000) {
        buffer.write(' ');
      } else {
        buffer.writeCharCode(rune);
      }
    }
    return buffer.toString();
  }

  /// 标点归一化：将常见标点替换为空格
  static String _normalizePunctuation(String text) {
    const punctuationRunes = [
      0xFF0C, // ，
      0x3002, // 。
      0x3001, // 、
      0xFF1B, // ；
      0xFF1A, // ：
      0xFF01, // ！
      0xFF1F, // ？
      0x201C, // “
      0x201D, // ”
      0x2018, // ‘
      0x2019, // ’
      0xFF08, // （
      0xFF09, // ）
      0x3010, // 【
      0x3011, // 】
      0x300A, // 《
      0x300B, // 》
      0x3008, // 〈
      0x3009, // 〉
      0x2014, // —
      0x2026, // …
      0x00B7, // ·
      0x000A, // \n
      0x000D, // \r
      0x0009, // \t
    ];
    final Map<String, String> map = {};
    for (final rune in punctuationRunes) {
      map[String.fromCharCode(rune)] = ' ';
    }
    String result = text;
    for (final entry in map.entries) {
      result = result.replaceAll(entry.key, entry.value);
    }
    // 去除英文标点
    result = result.replaceAll(RegExp(r'[^\w\s\u4e00-\u9fff]'), ' ');
    return result;
  }

  /// 繁体/异体中文归一化为简体。
  ///
  /// 先使用 pinyin 包的 [ChineseHelper.convertToSimplifiedChinese] 处理
  /// 标准繁简转换；再应用 [_variantMap] 处理未被该库覆盖的异体/古籍用字。
  static String _simplifyChinese(String text) {
    String result = ChineseHelper.convertToSimplifiedChinese(text);

    if (result.isEmpty) return result;

    final buffer = StringBuffer();
    for (final rune in result.runes) {
      final char = String.fromCharCode(rune);
      buffer.write(_variantMap[char] ?? char);
    }
    return buffer.toString();
  }

  /// 异体字/古籍用字到简体规范字的映射。
  ///
  /// 用于补充 [ChineseHelper] 未覆盖的字符。新增条目时，
  /// 请同步递增 [version] 以触发存量索引重建。
  static const Map<String, String> _variantMap = {
    // 古籍常见异体/俗字
    '艸': '草',
    '亾': '亡',
    '兦': '亡',
    '甞': '尝',
    '旣': '既',
    '歯': '齿',
    '歳': '岁',
    '亜': '亚',
    '徳': '德',
    '囯': '国',
    '囶': '国',
    '囻': '国',
    '圀': '国',
    '峯': '峰',
    '恠': '怪',
    '庻': '庶',
    '廻': '回',
    '昻': '昂',
    '晩': '晚',
    '曽': '曾',
    '栁': '柳',
    '桞': '柳',
    '椀': '碗',
    '椉': '乘',
    '樷': '丛',
    '櫻': '樱',
    '氷': '冰',
    '沢': '泽',
    '浄': '净',
    '涙': '泪',
    '淨': '净',
    '滝': '泷',
    '澑': '溜',
    '濶': '阔',
    '瀬': '濑',
    '烏': '乌',
    '焔': '焰',
    '煕': '熙',
    '熈': '熙',
    '猟': '猎',
    '獣': '兽',
    '畄': '留',
    '畧': '略',
    '畵': '画',
    '疎': '疏',
    '眞': '真',
    '硏': '研',
    '祕': '秘',
    '稲': '稻',
    '穐': '秋',
    '竃': '灶',
    '竜': '龙',
    '竝': '并',
    '笻': '筇',
    '粋': '粹',
    '糺': '纠',
    '絶': '绝',
    '継': '继',
    '総': '总',
    '緑': '绿',
    '繍': '绣',
    '聡': '聪',
    '聴': '听',
    '脃': '脆',
    '脇': '胁',
    '舃': '舄',
    '茘': '荔',
    '荘': '庄',
    '菓': '果',
    '蔵': '藏',
    '薀': '蕴',
    '薦': '荐',
    '藪': '薮',
    '蚉': '蚊',
    '蛍': '萤',
    '蝿': '蝇',
    '蟇': '蟆',
    '衂': '衄',
    '衞': '卫',
    '観': '观',
    '觧': '解',
    '訳': '译',
    '諌': '谏',
    '謌': '歌',
    '豊': '丰',
    '貎': '貌',
    '賎': '贱',
    '賍': '赃',
    '賛': '赞',
    '赱': '走',
    '踐': '践',
    '転': '转',
    '軽': '轻',
    '輌': '辆',
    '辺': '边',
    '逓': '递',
    '逹': '达',
    '遯': '遁',
    '邨': '村',
    '郷': '乡',
    '酔': '醉',
    '釡': '釜',
    '鉄': '铁',
    '鉱': '矿',
    '銭': '钱',
    '鋭': '锐',
    '錬': '炼',
    '録': '录',
    '鎭': '镇',
    '鐡': '铁',
    '鑚': '钻',
    '閲': '阅',
    '関': '关',
    '険': '险',
    '隷': '隶',
    '雑': '杂',
    '霊': '灵',
    '靑': '青',
    '靭': '韧',
    '韮': '韭',
    '頬': '颊',
    '顚': '颠',
    '飃': '飘',
    '飜': '翻',
    '餝': '饰',
    '餠': '饼',
    '饍': '膳',
    '馿': '驴',
    '駄': '驮',
    '駈': '驱',
    '験': '验',
    '髙': '高',
    '髪': '发',
    '鬪': '斗',
    '鮒': '鲋',
    '鮫': '鲛',
    '鯵': '鲹',
    '鱈': '鳕',
    '鳮': '鸡',
    '鴎': '鸥',
    '鵞': '鹅',
    '鶏': '鸡',
    '鹸': '碱',
    '麁': '粗',
    '麪': '面',
    '麫': '面',
    '麯': '曲',
    '麹': '曲',
    '麺': '面',
    '黒': '黑',
    '黙': '默',
    '齢': '龄',
    '龝': '秋',
  };
}
