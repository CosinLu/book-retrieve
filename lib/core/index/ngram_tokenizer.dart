/// 生成中文字符 n-gram，解决中文没有空格分词的问题。
/// 生成 2-gram 和 3-gram，例如 "狮驼岭三个魔王" 生成 "狮驼 驼岭 狮驼岭 驼岭三 岭三个 个魔王" 等。
class NgramTokenizer {
  static const int minGram = 2;
  static const int maxGram = 3;

  /// 对输入文本生成 n-gram 组合，以空格分隔返回
  static String tokenize(String text) {
    final chars = text.replaceAll(RegExp(r'\s+'), '').split('');
    if (chars.length < minGram) return text;

    final grams = <String>[];
    for (int n = minGram; n <= maxGram; n++) {
      for (int i = 0; i <= chars.length - n; i++) {
        grams.add(chars.sublist(i, i + n).join());
      }
    }
    return grams.join(' ');
  }
}
