/// 集中管理当前 App 支持的导入书籍格式。
///
/// 每新增一种解析器时，必须同步更新：
/// 1. [SupportedBookFormats] 注册表（本文件）
/// 2. 文件选择器的 [allowedExtensions]
/// 3. ImportService 的文件类型校验
/// 4. UI 上展示的"支持格式"文案
/// 5. 测试用例
class SupportedBookFormats {
  /// 当前阶段只支持 TXT 格式。
  /// 后续扩展为 ['txt', 'epub'] 等。
  static const List<String> _extensions = ['txt'];

  /// 文件选择器允许的文件扩展名（小写，不带点）
  static List<String> get allowedExtensions => List.unmodifiable(_extensions);

  /// 用户可见的格式描述（用于 UI 提示）
  static String get displayLabel => _extensions.map((e) => '.$e').join(', ');

  /// 判断一个文件扩展名（可包含点）是否被支持
  static bool isSupported(String ext) {
    final clean = ext.toLowerCase().replaceFirst('.', '');
    return _extensions.contains(clean);
  }

  /// 从文件路径中提取扩展名并判断支持性
  static bool isSupportedPath(String path) {
    final ext = path.split('.').last.toLowerCase();
    return isSupported(ext);
  }

  /// 获取文件类型标识（用于数据库 file_type 字段）
  static String? fileTypeFromPath(String path) {
    final ext = path.split('.').last.toLowerCase();
    if (_extensions.contains(ext)) return ext;
    return null;
  }
}
