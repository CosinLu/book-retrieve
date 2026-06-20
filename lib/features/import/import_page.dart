import 'package:flutter/material.dart';
import 'package:file_picker/file_picker.dart';
import '../../core/constants/supported_formats.dart';
import 'import_service.dart';

class ImportPage extends StatefulWidget {
  const ImportPage({super.key});

  @override
  State<ImportPage> createState() => _ImportPageState();
}

class _ImportPageState extends State<ImportPage> {
  final ImportService _service = ImportService();
  bool _importing = false;
  ImportProgress? _progress;
  String? _resultMessage;

  Future<void> _pickAndImport() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: SupportedBookFormats.allowedExtensions,
      allowMultiple: false,
    );
    if (result == null || result.files.isEmpty) return;

    final path = result.files.first.path;
    if (path == null) return;

    // 后端二次校验：文件选择器并非所有平台都能严格过滤
    if (!SupportedBookFormats.isSupportedPath(path)) {
      setState(() {
        _resultMessage = '不支持的文件类型。当前仅支持 ${SupportedBookFormats.displayLabel}';
        _progress = null;
      });
      return;
    }

    setState(() {
      _importing = true;
      _progress = const ImportProgress(phase: ImportPhase.copying);
      _resultMessage = null;
    });

    final importResult = await _service.importBook(
      filePath: path,
      displayName: result.files.first.name,
      onProgress: (progress) {
        if (!mounted) return;
        setState(() => _progress = progress);
      },
    );

    if (!mounted) return;
    setState(() {
      _importing = false;
      if (importResult.status == ImportStatus.success) {
        _resultMessage = '导入成功：${importResult.title}\n'
            '(${importResult.chapterCount} 章，${importResult.paragraphCount} 段)';
      } else {
        _resultMessage = '导入失败：${importResult.errorMessage}';
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final progress = _progress;
    final isFailed = progress?.isFailed ?? false;
    final fraction = progress?.fraction;

    return Scaffold(
      appBar: AppBar(title: const Text('导入书籍')),
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(24.0),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 480),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                ElevatedButton.icon(
                  onPressed: _importing ? null : _pickAndImport,
                  icon: const Icon(Icons.file_open),
                  label: Text('选择 ${SupportedBookFormats.displayLabel} 文件'),
                ),
                if (_importing && progress != null) ...[
                  const SizedBox(height: 24),
                  _buildProgressIndicator(progress, fraction),
                  const SizedBox(height: 12),
                  Text(
                    progress.progressLabel,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      color: isFailed ? Colors.red : Colors.black87,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ],
                if (!_importing && _resultMessage != null) ...[
                  const SizedBox(height: 24),
                  Icon(
                    _resultMessage!.startsWith('导入失败') ? Icons.error_outline : Icons.check_circle_outline,
                    color: _resultMessage!.startsWith('导入失败') ? Colors.red : Colors.green,
                    size: 40,
                  ),
                  const SizedBox(height: 12),
                  Text(
                    _resultMessage!,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      color: _resultMessage!.startsWith('导入失败') ? Colors.red : Colors.green,
                    ),
                  ),
                ],
                const SizedBox(height: 40),
                Text(
                  '支持格式：${SupportedBookFormats.displayLabel}\n'
                  '导入后将在本地建立索引，无需联网即可搜索。',
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Colors.grey),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildProgressIndicator(ImportProgress progress, double? fraction) {
    if (fraction == null || progress.isIndeterminate) {
      return const LinearProgressIndicator();
    }
    return Column(
      children: [
        LinearProgressIndicator(value: fraction),
        const SizedBox(height: 6),
        Text(
          '${progress.indexedParagraphs} / ${progress.totalParagraphs} 段',
          style: const TextStyle(fontSize: 12, color: Colors.grey),
        ),
      ],
    );
  }
}
