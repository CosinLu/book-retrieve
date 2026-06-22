/// 导入任务被取消时抛出的异常。
///
/// 各阶段代码在检查点发现取消请求后应抛出此异常，
/// 由上层统一捕获并清理半成品数据。
class ImportCanceledException implements Exception {
  const ImportCanceledException();

  @override
  String toString() => 'ImportCanceledException';
}
