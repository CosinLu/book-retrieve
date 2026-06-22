import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';

/// 分块读取文件并计算 SHA-256 hash，支持在 isolate 中执行。
///
/// 每块由 Dart stream 自动管理，避免一次性加载大文件到内存。
/// 返回 hex 字符串。
Future<String> computeFileHash(String filePath) async {
  final receivePort = ReceivePort();
  final completer = Completer<String>();

  await Isolate.spawn<_HashArgs>(
    _hashIsolate,
    _HashArgs(filePath: filePath, sendPort: receivePort.sendPort),
  );

  receivePort.listen((message) {
    if (message is String) {
      completer.complete(message);
    } else if (message is _HashError) {
      completer.completeError(message.error, message.stackTrace);
    }
    receivePort.close();
  });

  return completer.future;
}

class _HashArgs {
  final String filePath;
  final SendPort sendPort;

  _HashArgs({required this.filePath, required this.sendPort});
}

class _HashError {
  final Object error;
  final StackTrace? stackTrace;

  _HashError(this.error, this.stackTrace);
}

void _hashIsolate(_HashArgs args) async {
  try {
    final file = File(args.filePath);
    final digest = await sha256.bind(file.openRead()).first;
    args.sendPort.send(digest.toString());
  } catch (e, st) {
    args.sendPort.send(_HashError(e, st));
  }
}
