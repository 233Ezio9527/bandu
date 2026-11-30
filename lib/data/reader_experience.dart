import 'dart:convert';

/// Per-book interaction preferences. Runtime permission to run automatically is
/// deliberately not persisted: reopening or backgrounding requires a resume.
class ReaderExperience {
  const ReaderExperience({
    this.autoEnabled = false,
    this.delaySeconds = 10,
    this.newContent = 100,
    this.panelSide = 'auto',
    this.panelFraction = .27,
    this.panelExpanded = true,
    this.toolbarCollapsed = false,
    this.toolbarFloating = false,
    this.toolbarX = 1,
    this.toolbarY = 1,
    this.chromeHidden = false,
    this.readingMode = 'scroll',
    this.pageAnimation = 'none',
    this.tapToTurn = true,
    this.swipeToTurn = true,
    this.volumePageTurns = false,
  });
  final bool autoEnabled;
  final bool chromeHidden;
  final bool panelExpanded, toolbarCollapsed, toolbarFloating;
  final bool tapToTurn, swipeToTurn, volumePageTurns;
  final String readingMode, pageAnimation;
  final int delaySeconds, newContent;
  final String panelSide;
  final double panelFraction, toolbarX, toolbarY;
  ReaderExperience copyWith({
    bool? autoEnabled,
    int? delaySeconds,
    int? newContent,
    String? panelSide,
    double? panelFraction,
    bool? panelExpanded,
    bool? toolbarCollapsed,
    bool? toolbarFloating,
    double? toolbarX,
    double? toolbarY,
    bool? chromeHidden,
    String? readingMode,
    String? pageAnimation,
    bool? tapToTurn,
    bool? swipeToTurn,
    bool? volumePageTurns,
  }) => ReaderExperience(
    autoEnabled: autoEnabled ?? this.autoEnabled,
    delaySeconds: delaySeconds ?? this.delaySeconds,
    newContent: newContent ?? this.newContent,
    panelSide: panelSide ?? this.panelSide,
    panelFraction: panelFraction ?? this.panelFraction,
    panelExpanded: panelExpanded ?? this.panelExpanded,
    toolbarCollapsed: toolbarCollapsed ?? this.toolbarCollapsed,
    toolbarFloating: toolbarFloating ?? this.toolbarFloating,
    toolbarX: toolbarX ?? this.toolbarX,
    toolbarY: toolbarY ?? this.toolbarY,
    chromeHidden: chromeHidden ?? this.chromeHidden,
    readingMode: readingMode ?? this.readingMode,
    pageAnimation: pageAnimation ?? this.pageAnimation,
    tapToTurn: tapToTurn ?? this.tapToTurn,
    swipeToTurn: swipeToTurn ?? this.swipeToTurn,
    volumePageTurns: volumePageTurns ?? this.volumePageTurns,
  );
  void validate() {
    if (!['scroll', 'paged'].contains(readingMode) ||
        !['none', 'slide'].contains(pageAnimation) ||
        delaySeconds < 5 ||
        delaySeconds > 300 ||
        ![1, 50, 100].contains(newContent) ||
        !['auto', 'left', 'right', 'top', 'bottom'].contains(panelSide) ||
        !panelFraction.isFinite ||
        panelFraction < .2 ||
        panelFraction > .55 ||
        !toolbarX.isFinite ||
        toolbarX < 0 ||
        toolbarX > 1 ||
        !toolbarY.isFinite ||
        toolbarY < 0 ||
        toolbarY > 1) {
      throw ArgumentError('阅读交互设置超出可用范围');
    }
  }

  Map<String, Object> toJson() => {
    'autoEnabled': autoEnabled,
    'delaySeconds': delaySeconds,
    'newContent': newContent,
    'panelSide': panelSide,
    'panelFraction': panelFraction,
    'panelExpanded': panelExpanded,
    'toolbarCollapsed': toolbarCollapsed,
    'toolbarFloating': toolbarFloating,
    'toolbarX': toolbarX,
    'toolbarY': toolbarY,
    'chromeHidden': chromeHidden,
    'readingMode': readingMode,
    'pageAnimation': pageAnimation,
    'tapToTurn': tapToTurn,
    'swipeToTurn': swipeToTurn,
    'volumePageTurns': volumePageTurns,
  };
  factory ReaderExperience.decode(String raw) {
    final j = (jsonDecode(raw) as Map)['experience'] as Map? ?? {};
    final value = ReaderExperience(
      autoEnabled: j['autoEnabled'] as bool? ?? false,
      delaySeconds: j['delaySeconds'] as int? ?? 10,
      newContent: j['newContent'] as int? ?? 100,
      panelSide: j['panelSide'] as String? ?? 'auto',
      panelFraction: (j['panelFraction'] as num?)?.toDouble() ?? .27,
      panelExpanded: j['panelExpanded'] as bool? ?? true,
      toolbarCollapsed: j['toolbarCollapsed'] as bool? ?? false,
      toolbarFloating: j['toolbarFloating'] as bool? ?? false,
      toolbarX: (j['toolbarX'] as num?)?.toDouble() ?? 1,
      toolbarY: (j['toolbarY'] as num?)?.toDouble() ?? 1,
      chromeHidden: j['chromeHidden'] as bool? ?? false,
      readingMode: j['readingMode'] as String? ?? 'scroll',
      pageAnimation: j['pageAnimation'] as String? ?? 'none',
      tapToTurn: j['tapToTurn'] as bool? ?? true,
      swipeToTurn: j['swipeToTurn'] as bool? ?? true,
      volumePageTurns: j['volumePageTurns'] as bool? ?? false,
    );
    value.validate();
    return value;
  }
}
