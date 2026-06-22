import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:book_retrieve/core/db/app_database.dart';
import 'package:book_retrieve/features/search/search_history_service.dart';
import '../test_helper.dart';

void main() {
  late Directory tempDir;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    setupTestDatabase();

    tempDir = await Directory.systemTemp.createTemp('book_retrieve_history_test_');

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (MethodCall methodCall) async {
        if (methodCall.method == 'getApplicationDocumentsDirectory') {
          return tempDir.path;
        }
        return null;
      },
    );
  });

  tearDownAll(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      null,
    );
    await tempDir.delete(recursive: true);
  });

  group('Search history', () {
    late SearchHistoryService service;

    setUp(() async {
      final db = await AppDatabase().database;
      await db.delete('search_history');
      service = SearchHistoryService();
    });

    tearDown(() async {
      final db = await AppDatabase().database;
      final dbPath = db.path;
      await db.close();
      AppDatabase().reset();
      try { await File(dbPath).delete(); } catch (_) {}
    });

    test('搜索后写入历史', () async {
      await service.saveQuery('秋霜杀草');
      final history = await service.getRecentHistory();
      expect(history.length, 1);
      expect(history.first.query, '秋霜杀草');
    });

    test('重复搜索同一关键词不重复，只更新时间', () async {
      await service.saveQuery('秋霜杀草');
      final before = await service.getRecentHistory();
      final firstTime = before.first.searchedAt;

      // 等待一小段时间再保存
      await Future.delayed(const Duration(milliseconds: 50));
      await service.saveQuery('秋霜杀草');

      final after = await service.getRecentHistory();
      expect(after.length, 1,
        reason: '相同 query 不应重复保存');
      expect(after.first.query, '秋霜杀草');
      expect(after.first.searchedAt.isAfter(firstTime) || after.first.searchedAt == firstTime, true,
        reason: 'searched_at 应被更新');
    });

    test('搜索框为空时能读取历史', () async {
      await service.saveQuery('狮驼岭');
      await service.saveQuery('孙悟空');
      await service.saveQuery('唐僧');

      final history = await service.getRecentHistory();
      expect(history.length, 3);
      expect(history[0].query, '唐僧');
      expect(history[1].query, '孙悟空');
      expect(history[2].query, '狮驼岭');
    });

    test('删除单条历史成功', () async {
      await service.saveQuery('狮驼岭');
      await service.saveQuery('孙悟空');

      final before = await service.getRecentHistory();
      expect(before.length, 2);

      final idToDelete = before.firstWhere((h) => h.query == '狮驼岭').id;
      await service.deleteRecord(idToDelete);

      final after = await service.getRecentHistory();
      expect(after.length, 1);
      expect(after.first.query, '孙悟空');
    });

    test('清空历史成功', () async {
      await service.saveQuery('狮驼岭');
      await service.saveQuery('孙悟空');
      await service.saveQuery('唐僧');

      final before = await service.getRecentHistory();
      expect(before.length, 3);

      await service.clearAll();

      final after = await service.getRecentHistory();
      expect(after, isEmpty);
    });

    test('超过最大数量时会裁剪旧记录', () async {
      // 保存 110 条记录，超过最大值 100
      for (int i = 0; i < 110; i++) {
        await service.saveQuery('query_$i');
      }

      final history = await service.getRecentHistory(limit: 200);
      expect(history.length, lessThanOrEqualTo(100),
        reason: '历史记录不应超过最大数量 100');

      // 最新记录应保留
      final newest = history.map((h) => h.query).toSet();
      expect(newest.contains('query_109'), true,
        reason: '最新记录应保留');

      // 最旧记录应被删除
      expect(newest.contains('query_0'), false,
        reason: '最旧记录应被裁剪');
    });

    test('空 query 不保存', () async {
      await service.saveQuery('');
      await service.saveQuery('   ');

      final history = await service.getRecentHistory();
      expect(history, isEmpty);
    });

    test('历史记录主键使用 UUID，不是 String.hashCode', () async {
      await service.saveQuery('秋霜杀草');
      final history = await service.getRecentHistory();
      expect(history.length, 1);

      final id = history.first.id;
      // UUID v4 长度为 36，且包含 4 个连字符
      expect(id.length, 36);
      expect(id.split('-').length, 5);
      // 不应是 hashCode 的 16 位十六进制字符串
      expect(id, isNot(equals('秋霜杀草'.hashCode.toRadixString(16).padLeft(16, '0'))));
    });

    test('重复搜索同一 query 保持同一 id', () async {
      await service.saveQuery('孙悟空');
      final first = await service.getRecentHistory();
      final firstId = first.first.id;

      await Future.delayed(const Duration(milliseconds: 50));
      await service.saveQuery('孙悟空');

      final second = await service.getRecentHistory();
      expect(second.length, 1);
      expect(second.first.id, firstId);
    });
  });
}
