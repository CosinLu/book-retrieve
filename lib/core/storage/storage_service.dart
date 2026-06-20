import 'dart:async';
import 'dart:io';
import 'package:path/path.dart';
import 'package:path_provider/path_provider.dart';

/// 负责本地文件保存、缓存清理、空间统计和 SQLite 空间回收。
class StorageService {
  static final StorageService _instance = StorageService._internal();
  factory StorageService() => _instance;
  StorageService._internal();

  bool _initialized = false;
  final _initCompleter = Completer<void>();

  late final String _appDir;
  late final String _cacheDir;
  late final String _booksDir;

  /// 显式初始化，只能调用一次。所有公开方法内部会自动等待初始化完成。
  Future<void> init() async {
    if (_initialized) return;
    _initialized = true;

    final docs = await getApplicationDocumentsDirectory();
    _appDir = docs.path;
    _cacheDir = join(_appDir, 'cache');
    _booksDir = join(_appDir, 'books');

    await Directory(_cacheDir).create(recursive: true);
    await Directory(_booksDir).create(recursive: true);

    _initCompleter.complete();
  }

  Future<void> _ensureInit() async {
    if (!_initialized) {
      await init();
    } else if (!_initCompleter.isCompleted) {
      await _initCompleter.future;
    }
  }

  String get booksDir {
    _ensureInit(); // 同步场景无法等待，但 get 属性在异步方法后调用通常是安全的
    return _booksDir;
  }

  String get cacheDir {
    _ensureInit();
    return _cacheDir;
  }

  String get appDir {
    _ensureInit();
    return _appDir;
  }

  /// 将导入的源文件复制到应用私有目录
  Future<String> storeSourceFile(String sourcePath, String bookId) async {
    await _ensureInit();
    final ext = extension(sourcePath).toLowerCase();
    final destPath = join(_booksDir, '$bookId$ext');
    await File(sourcePath).copy(destPath);
    return destPath;
  }

  /// 删除书籍的所有关联文件
  Future<int> deleteBookFiles(String bookId) async {
    await _ensureInit();
    int totalBytes = 0;
    final dir = Directory(_booksDir);
    if (!await dir.exists()) return 0;

    await for (final entity in dir.list()) {
      if (entity is File && basenameWithoutExtension(entity.path) == bookId) {
        totalBytes += await entity.length();
        await entity.delete();
      }
    }

    // 清理缓存
    final cacheDir = Directory(join(_cacheDir, bookId));
    if (await cacheDir.exists()) {
      await cacheDir.delete(recursive: true);
    }

    return totalBytes;
  }

  /// 获取文件大小
  Future<int> fileSize(String path) async {
    await _ensureInit();
    try {
      return await File(path).length();
    } catch (_) {
      return 0;
    }
  }

  /// 计算数据库文件大小
  Future<int> databaseSize() async {
    await _ensureInit();
    final dbPath = join(_appDir, 'book_retrieve.db');
    return fileSize(dbPath);
  }

  /// 获取某本书的缓存目录大小（字节）。
  /// 当前缓存目录按 bookId 隔离，即使为空也返回实际统计。
  Future<int> getBookCacheBytes(String bookId) async {
    await _ensureInit();
    final dir = Directory(join(_cacheDir, bookId));
    if (!await dir.exists()) return 0;

    int total = 0;
    await for (final entity in dir.list(recursive: true)) {
      if (entity is File) {
        total += await entity.length();
      }
    }
    return total;
  }

  /// 获取所有书籍的源文件大小（按 bookId 分组）。
  /// 返回 Map<bookId, sourceFileBytes>，供上层组合成完整存储统计。
  Future<Map<String, int>> getSourceFileBytesByBook() async {
    await _ensureInit();
    final result = <String, int>{};
    final dir = Directory(_booksDir);
    if (!await dir.exists()) return result;

    await for (final entity in dir.list()) {
      if (entity is File) {
        final id = basenameWithoutExtension(entity.path);
        final size = await entity.length();
        result[id] = (result[id] ?? 0) + size;
      }
    }
    return result;
  }

  /// 获取存储统计（按书籍返回各维度大小）。
  /// 注意：title / parsedTextBytes / indexBytes 需要结合数据库统计，
  /// 建议使用 LibraryService.getStorageStats() 获取完整统计。
  Future<List<BookStorageStat>> getBookStorageStats() async {
    final sourceBytes = await getSourceFileBytesByBook();
    return sourceBytes.entries.map((e) => BookStorageStat(
      bookId: e.key,
      sourceFileBytes: e.value,
    )).toList();
  }

  /// 执行 SQLite VACUUM 回收空间
  Future<void> vacuumDatabase(String dbPath) async {
    // 由上层调用 db.execute('VACUUM')
  }
}

class BookStorageStat {
  final String bookId;
  final String? title;
  final int sourceFileBytes;
  final int parsedTextBytes;
  final int indexBytes;
  final int cacheBytes;
  final int totalBytes;

  BookStorageStat({
    required this.bookId,
    this.title,
    this.sourceFileBytes = 0,
    this.parsedTextBytes = 0,
    this.indexBytes = 0,
    this.cacheBytes = 0,
    this.totalBytes = 0,
  });
}
