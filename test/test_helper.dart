import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// 测试启动时调用：初始化 sqflite FFI 并使用 noIsolate 模式。
/// macOS 系统 SQLite 3.51.0 已原生支持 FTS4，无需额外 dylib。
void setupTestDatabase() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfiNoIsolate;
}
