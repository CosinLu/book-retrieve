/// TXT 解析子阶段常量。
class ParseSubPhase {
  static const String readingFile = 'readingFile';
  static const String detectingEncoding = 'detectingEncoding';
  static const String decoding = 'decoding';
  static const String scanningLines = 'scanningLines';
  static const String detectingChapters = 'detectingChapters';
  static const String splittingParagraphs = 'splittingParagraphs';
  static const String completed = 'completed';
}

/// TxtParser 在 isolate 中产生的进度事件。
class ParseProgress {
  final String subPhase;
  final String message;
  final int totalBytes;
  final int processedBytes;
  final int totalUnits;
  final int processedUnits;
  final String unitLabel;

  const ParseProgress({
    required this.subPhase,
    required this.message,
    this.totalBytes = 0,
    this.processedBytes = 0,
    this.totalUnits = 0,
    this.processedUnits = 0,
    this.unitLabel = '',
  });

  /// 用于 isolate SendPort 传递的 Map。
  Map<String, dynamic> toMap() => {
        'subPhase': subPhase,
        'message': message,
        'totalBytes': totalBytes,
        'processedBytes': processedBytes,
        'totalUnits': totalUnits,
        'processedUnits': processedUnits,
        'unitLabel': unitLabel,
      };

  factory ParseProgress.fromMap(Map<String, dynamic> map) {
    return ParseProgress(
      subPhase: map['subPhase'] as String? ?? '',
      message: map['message'] as String? ?? '',
      totalBytes: map['totalBytes'] as int? ?? 0,
      processedBytes: map['processedBytes'] as int? ?? 0,
      totalUnits: map['totalUnits'] as int? ?? 0,
      processedUnits: map['processedUnits'] as int? ?? 0,
      unitLabel: map['unitLabel'] as String? ?? '',
    );
  }

  /// 是否能计算出子阶段百分比。
  bool get hasUnitProgress => totalUnits > 0 && processedUnits <= totalUnits;

  double? get unitFraction {
    if (!hasUnitProgress) return null;
    return (processedUnits / totalUnits).clamp(0.0, 1.0);
  }

  ParseProgress copyWith({
    String? subPhase,
    String? message,
    int? totalBytes,
    int? processedBytes,
    int? totalUnits,
    int? processedUnits,
    String? unitLabel,
  }) {
    return ParseProgress(
      subPhase: subPhase ?? this.subPhase,
      message: message ?? this.message,
      totalBytes: totalBytes ?? this.totalBytes,
      processedBytes: processedBytes ?? this.processedBytes,
      totalUnits: totalUnits ?? this.totalUnits,
      processedUnits: processedUnits ?? this.processedUnits,
      unitLabel: unitLabel ?? this.unitLabel,
    );
  }
}
