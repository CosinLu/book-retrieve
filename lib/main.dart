import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'app/app.dart';

void main() {
  // 平台化数据库初始化：
  // - Android / iOS 使用 sqflite 默认实现（SQLite 已内嵌）
  // - Linux / macOS / Windows 桌面端使用 sqflite_common_ffi
  if (!kIsWeb && (Platform.isLinux || Platform.isMacOS || Platform.isWindows)) {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  }
  // Android / iOS 不需要额外初始化，使用 sqflite 默认的 databaseFactory

  runApp(const BookRetrieveApp());
}
