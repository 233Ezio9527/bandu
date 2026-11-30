import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'ai/work_coordinator.dart';
import 'analysis/controller.dart';
import 'analysis/as_read_planner.dart';
import 'ui/analysis_page.dart';
import 'ui/library_rail.dart';
import 'ui/paper_theme.dart';
import 'ui/analysis_results_page.dart';
import 'ui/book_chat.dart';
import 'ui/reports_page.dart';
import 'reports/controller.dart';

import 'package:flutter/rendering.dart' show ScrollDirection, RenderBox;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'core/ingest_worker.dart';
import 'core/text_blocks.dart';
import 'core/read_scope.dart';
import 'core/auto_explain.dart';
import 'core/recall.dart';
import 'core/material_evidence.dart';
import 'core/epub_source.dart';
import 'core/epub_visual_position.dart';
import 'core/epub_navigation.dart';
import 'data/reader_store.dart';
import 'data/sentence_completion.dart';
import 'diagnostics/ordinary_performance.dart';
import 'data/migration_snapshot.dart';
import 'data/library_backup.dart';
import 'ui/library_maintenance.dart';
import 'ui/continuous_reader.dart';
import 'ui/pdf_surface.dart';
import 'ui/pdf_settings.dart';
import 'data/pdf_options.dart';
import 'data/page_bookmarks.dart';
import 'ui/page_bookmarks_page.dart';
import 'ui/chapter_sheet.dart';
import 'ui/epub_note_page.dart';
import 'ui/chapter_editor_page.dart';
import 'ai/key_vault.dart';
import 'ai/chat_client.dart';
import 'ai/models.dart';
import 'ai/repository.dart';
import 'ai/templates.dart';
import 'ai/session.dart';
import 'ui/api_pool.dart';
import 'ui/companion_settings.dart';
import 'ui/explanation_view.dart';
import 'ui/companion_topic.dart';
import 'ui/read_recall.dart';
import 'ideas/repository.dart';
import 'ideas/session.dart';
import 'ideas/attachment.dart';
import 'ideas/attachment_access.dart';
import 'ui/idea_label.dart';
import 'ui/idea_library.dart';
import 'data/shelf_repository.dart';
import 'graph/graph_source.dart';
import 'graph/relationship_graph.dart';
import 'data/reading_options.dart';
import 'data/reader_experience.dart';
import 'data/text_search.dart';
import 'data/filter_preview.dart';
import 'ui/text_search_page.dart';
import 'ui/text_filter_library.dart';
import 'ui/copy_text.dart';
import 'ui/chapter_rules_page.dart';
import 'ai/chapter_assistant.dart';
import 'ui/reader_workspace.dart';
import 'ui/reader_palette.dart';
import 'ui/reader_stationery.dart';
import 'ui/reader_system_ui.dart';
import 'ui/reader_interaction_settings.dart';
import 'ui/shelf_view.dart';
import 'ui/shelf_file_drop.dart';
import 'ui/reading_preferences.dart';
import 'ui/local_font_loader.dart';
import 'ui/reading_marks_page.dart';
import 'ui/rule_templates_page.dart';
import 'ui/reading_history_page.dart';
import 'ui/reading_progress_dialog.dart';
import 'core/text_filter_policy.dart';
import 'data/book_import.dart';
import 'data/import_review.dart';
import 'ui/import_review_dialog.dart';
import 'data/source_versions.dart';
import 'ui/source_import_dialog.dart';
import 'ui/book_versions_page.dart';
import 'data/source_matching.dart';
import 'ui/source_match_page.dart';
import 'data/original_identity.dart';
import 'ui/import_results_dialog.dart';
import 'ui/import_analysis_prompt.dart';
import 'core/pdf_text.dart';
import 'ui/epub_surface.dart' show waitForEpubImages;
import 'ui/ai_usage_page.dart';
import 'data/comic_options.dart';
import 'ui/comic_surface.dart';
import 'ui/comic_settings.dart';
import 'ui/shelf_shortcut_settings.dart';
import 'ui/settings_index.dart';
import 'ui/window_appearance.dart';
import 'ui/window_appearance_settings.dart';
import 'ui/desktop_window_frame.dart';
import 'ui/reading_canvas.dart';
import 'data/shelf_shortcut_preferences.dart';
import 'ui/comic_images.dart' show waitForComicImages;
import 'data/comic_folder_import.dart';
import 'ui/comic_folder_picker.dart';

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  PaintingBinding.instance.imageCache.maximumSizeBytes = 32 * 1024 * 1024;
  final perf = await OrdinaryPerformance.open(args);
  final root = perf?.root ?? await getApplicationSupportDirectory();
  await root.create(recursive: true);
  late Directory active;
  late String databasePath;
  try {
    active = await activeLibrary(root);
    databasePath = p.join(active.path, 'reader.sqlite');
    await snapshotBeforeUpgrade(databasePath);
  } catch (error) {
    runApp(
      MaterialApp(
        theme: paperTheme(),
        home: Scaffold(
          body: SafeArea(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: SelectableText(
                '书库准备未能完成，原有数据仍保留。\n'
                '请关闭旧版伴读并检查剩余存储空间，然后重新打开。\n\n$error',
              ),
            ),
          ),
        ),
      ),
    );
    return;
  }
  final store = ReaderStore(File(databasePath));
  final child = BanduApp(
    store: store,
    library: Directory(p.join(active.path, 'originals')),
    container: root,
    vault: perf?.vault,
    requestFactory: perf?.requestFactory,
  );
  runApp(perf?.wrap(child) ?? child);
}

class BanduApp extends StatelessWidget {
  const BanduApp({
    super.key,
    required this.store,
    required this.library,
    this.vault,
    this.requestFactory,
    this.container,
    this.platform,
  });
  final ReaderStore store;
  final Directory library;
  final KeyVault? vault;
  final ChatRequest Function()? requestFactory;
  final Directory? container;

  /// Defaults to the host; explicit themes also support native layout tests.
  final TargetPlatform? platform;

  @override
  Widget build(BuildContext context) {
    final routes = RouteObserver<ModalRoute<dynamic>>();
    return WindowAppearanceHost(
      root: container ?? library.parent,
      child: MaterialApp(
        title: '伴读',
        debugShowCheckedModeBanner: false,
        themeAnimationDuration: Duration.zero,
        builder: (context, child) => Theme(
          data: WindowAppearance.of(context).theme(Theme.of(context)),
          child: DesktopWindowFrame(child: child!),
        ),
        theme: paperTheme(platform: platform),
        navigatorObservers: [routes],
        home: ReaderHome(
          store: store,
          library: library,
          vault: vault,
          routes: routes,
          requestFactory: requestFactory,
          container: container,
        ),
      ),
    );
  }
}

class ReaderHome extends StatefulWidget {
  const ReaderHome({
    super.key,
    required this.store,
    required this.library,
    this.vault,
    this.routes,
    this.requestFactory,
    this.container,
  });
  final ReaderStore store;
  final Directory library;
  final KeyVault? vault;
  final RouteObserver<ModalRoute<dynamic>>? routes;
  final ChatRequest Function()? requestFactory;
  final Directory? container;
  @override
  State<ReaderHome> createState() => _ReaderHomeState();
}

class _ReaderReturnPoint {
  const _ReaderReturnPoint(
    this.book,
    this.version,
    this.offset,
    this.chapter,
    this.visual,
    this.pdf,
  );
  final BookEntry book;
  final BookVersionInfo version;
  final int offset;
  final ChapterEntry? chapter;
  final EpubVisualPosition? visual;
  final PdfPosition? pdf;
}

class _ReaderHomeState extends State<ReaderHome>
    with WidgetsBindingObserver, RouteAware {
  final _shelfKey = GlobalKey<ShelfViewState>();
  final _aiCoordinator = AiWorkCoordinator();
  late final ShelfRepository _shelfRepository;
  late final GraphSource _graphSource;
  int? _visibleTextOffset;
  ReadingOptions _reading = const ReadingOptions();
  EpubVisualPosition? _visualPosition;
  ReaderExperience _experience = const ReaderExperience();
  final _systemUi = ReaderSystemUi();
  ReaderPalette get _palette => ReaderPalette.resolve(
    _book?.kind == 'text' ? _reading : const ReadingOptions(),
    WindowAppearance.rawTheme(Theme.of(context)),
  ).transform(WindowAppearance.of(context));

  void _syncSystemUi() {
    if (!mounted) return;
    final active = _book != null && _routeVisible && _foreground;
    final palette = active
        ? _palette
        : ReaderPalette.resolve(const ReadingOptions(), Theme.of(context));
    _systemUi.update(
      android: Theme.of(context).platform == TargetPlatform.android,
      immersive: active && _experience.chromeHidden,
      style: palette.systemStyle,
    );
  }

  ComicReadingOptions _comic = const ComicReadingOptions();
  ComicPosition _comicPosition = const ComicPosition(0);
  int _comicRevision = 0;
  bool _autoRunning = false, _readingIdle = false, _interacting = false;
  int _autoViewportEpoch = 0;
  final _toolbarKey = GlobalKey();
  final _shortReaderViewportKey = GlobalKey();
  final _readerRegionKey = GlobalKey();
  final _panelRegionKey = GlobalKey();
  late final AutoExplainTracker _autoTracker = AutoExplainTracker((range) {
    unawaited(
      _explain(
        currentScreen: true,
        automatic: range,
      ).whenComplete(() => _autoTracker.finishAttempt(range)),
    );
  });
  bool _libraryBusy = false;
  bool _chapterAssistBusy = false;
  ChapterPatternAssistant? _chapterAssistant;
  FilterPreviewJob? _filterPreviewJob;
  BookEntry? _book;
  BookVersionInfo? _bookVersion;
  ReadingWindow? _window;
  SourceSelection? _selection;
  SourceSelection? _highlight;
  SourceSelection? _navigationHighlight;
  Timer? _navigationHighlightTimer;
  List<SourceSelection> _quotes = [];
  int _quoteRevision = 0;
  String? _markNotice;
  static final _visitRandom = math.Random.secure();
  String _visitSession = '';
  String _newVisitSession() => List.generate(
    16,
    (_) => _visitRandom.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
  ImportProgress? _progress;
  BookImportJob? _importJob;
  ComicFolderImportJob? _folderJob;
  String? _folderProgress;
  int _identityProgressMs = 0;
  String? _importName;
  int _importIndex = 0, _importTotal = 0;
  final _analysisPrompts = <int>{};
  IngestJob? _job;
  String? _error;
  late final AiRepository _aiRepository;
  late final KeyVault _vault;
  late final AnalysisController _analysis;
  late final ReportController _reports;
  late final CompanionSession _ai;
  late final IdeaRepository _ideas;
  late final IdeaSession _ideaSession;
  final _panelScroll = ScrollController();
  bool _followOutput = true, _showLive = false;
  bool _busy = false;
  bool _loading = false;
  bool _cancelRequested = false;
  double _fontSize = 20;
  final _scopeSignal = ValueNotifier<int>(0);
  late final StreamSubscription<Set<int>> _sourceRemovalSubscription;
  int _readGeneration = 0;
  int _bookNavigation = 0;
  bool _returningToShelf = false;
  int get _readToken => _readGeneration;
  set _readToken(int value) {
    _readGeneration = value;
    _signalScope();
  }

  void _signalScope() {
    if (mounted) {
      _scopeSignal.value++;
    }
  }

  SourceSelection? _rangeAnchor;
  int _position = 0;
  final _navigationReturns = <_ReaderReturnPoint>[];
  int _pdfPage = 0;
  PdfPosition _pdfAnchor = const PdfPosition(0);
  PdfReadingOptions _pdfOptions = const PdfReadingOptions();
  GlobalKey<PdfSurfaceState> _pdfKey = GlobalKey<PdfSurfaceState>();
  String _contentType = 'novel';
  bool get _textAi =>
      _contentType != 'comic' && ['text', 'pdf'].contains(_book?.kind);
  bool get _textReady =>
      _textAi &&
      !_loading &&
      (_book?.kind == 'pdf' || (_window != null && _book!.units > 0));
  List<SourceRange> _visible = const [];
  bool _routeVisible = true, _foreground = true;
  int _reached = 0;
  int _scopeGeneration = 0;
  int get _scopeEpoch => _scopeGeneration;
  set _scopeEpoch(int value) {
    _scopeGeneration = value;
    _signalScope();
  }

  Timer? _positionTimer;
  ChapterEntry? _chapter, _previousChapter, _nextChapter;
  int _chapterFirst = 0,
      _chapterLast = 0,
      _targetOrdinal = 0,
      _readerRevision = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _aiRepository = AiRepository(widget.store);
    _graphSource = GraphSource(widget.store, widget.library.parent);
    _shelfRepository = ShelfRepository(
      widget.store,
      widget.library.parent,
      discardGraphCache: _graphSource.purge,
      beforePurge: () async {
        await waitForEpubImages();
        await waitForComicImages();
        await waitForPdfSurfaces();
      },
    );
    unawaited(_shelfRepository.cleanup().catchError((Object _) {}));
    _vault =
        widget.vault ??
        SystemKeyVault(
          Directory(p.join(widget.library.parent.path, 'secrets')),
        );
    _ai = CompanionSession(
      _aiRepository,
      _vault,
      scopeCheck: _scopeAllowed,
      scopeRevision: _scopeRevision,
      recallSearch: _recallSearch,
      available: () => !_ideaSession.busy && !_chapterAssistBusy,
      coordinator: _aiCoordinator,
      requestFactory: widget.requestFactory,
    )..addListener(_aiChanged);
    _ideas = IdeaRepository(widget.store);
    _analysis = AnalysisController(
      _aiRepository,
      _vault,
      coordinator: _aiCoordinator,
      requestFactory: widget.requestFactory,
    );
    _ideaSession = IdeaSession(
      _ideas,
      _aiRepository,
      _vault,
      checkSource: _ai.checkScope,
      scopeRevision: _scopeRevision,
      available: () => !_ai.busy && _foreground && !_chapterAssistBusy,
      coordinator: _aiCoordinator,
      requestFactory: widget.requestFactory,
    )..addListener(_aiChanged);
    _reports = ReportController(
      _aiRepository,
      _vault,
      coordinator: _aiCoordinator,
      canUse: _scopeAllowed,
      allowedRanges: _reportAllowedRanges,
      scopeRevision: _scopeRevision,
      requestFactory: widget.requestFactory,
    );
    _sourceRemovalSubscription = widget.store.sourceRemovals.listen((removed) {
      for (final id in removed) {
        unawaited(_graphSource.purge(id).catchError((Object _) {}));
      }
      final book = _book;
      if (!mounted || book == null || !removed.contains(book.id)) {
        return;
      }
      _pauseAuto();
      _job?.cancel();
      _positionTimer?.cancel();
      _readToken++;
      _clearNavigationHighlight();
      setState(() {
        _book = null;
        _navigationReturns.clear();
        _window = null;
        _selection = null;
        _rangeAnchor = null;
        _visible = const [];
        _error = '正在查看的旧原文已手动清理；阅读记录和引用保留，请选择可用版本。';
      });
      _scopeSignal.value++;
    });
    unawaited(_recoverAi());
    unawaited(_refresh());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final route = ModalRoute.of(context);
    if (route != null) widget.routes?.subscribe(this, route);
  }

  void _routeChanged(bool visible) {
    _routeVisible = visible;
    if (!visible) _clearNavigationHighlight();
    _syncSystemUi();
    _autoViewportEpoch++;
    _updateAuto();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) setState(() {});
    });
    WidgetsBinding.instance.scheduleFrame();
  }

  @override
  void didPushNext() => _routeChanged(false);
  @override
  void didPopNext() => _routeChanged(true);

  Object _scopeRevision() => (_book?.id, _readToken, _visible, _scopeEpoch);

  RecallAccess _recallAccess(CompanionSettings settings, int bookId) {
    if (_book?.id != bookId || !_textAi) {
      throw StateError('请回到对应书籍后再查找前文');
    }
    return RecallAccess(
      bookId: bookId,
      position: _visible.isEmpty ? _position : _visible.first.start,
      historical: !settings.strict || settings.historicalRead,
    );
  }

  Future<RecallResults> _recallSearch(
    SourceSelection source,
    CompanionSettings settings,
    String query,
    bool Function() cancelled,
  ) async {
    final revision = _scopeRevision();
    final materials = <MaterialEvidence>[];
    final chosen = <SourceSelection>[];
    var budget = 6144;
    final parsed = await widget.store.searchAnalysis(
      _recallAccess(settings, source.bookId),
      query.isEmpty ? source.displayText : query,
      cancelled: cancelled,
    );
    for (final hit in parsed) {
      if (cancelled()) throw StateError('已暂停资料检索');
      final proof = hit.source;
      if (proof.start < source.end && proof.end > source.start) continue;
      if (chosen.any((s) => s.start < proof.end && s.end > proof.start)) {
        continue;
      }
      if (proof.text.length > budget ||
          (settings.strict && !await _scopeAllowed(proof, settings))) {
        continue;
      }
      materials.add(hit);
      chosen.add(proof);
      budget -= proof.text.length;
      if (materials.length == 2) break;
    }
    final hits = await widget.store.searchRecall(
      _recallAccess(settings, source.bookId),
      query.isEmpty ? source.displayText : query,
      cancelled: cancelled,
      limit: 24,
    );
    for (final hit in hits) {
      if (cancelled()) throw StateError('已暂停前文检索');
      if (hit.start < source.end && hit.end > source.start) continue;
      if (chosen.any((s) => s.start < hit.end && s.end > hit.start)) continue;
      if (hit.text.length > budget ||
          (settings.strict && !await _scopeAllowed(hit, settings))) {
        continue;
      }
      final canonical = await widget.store.selection(
        hit.bookId,
        hit.start,
        hit.end,
      );
      if (canonical.text != hit.text) throw StateError('本地资料与原文不一致，请重新查找');
      chosen.add(canonical);
      budget -= hit.text.length;
      if (chosen.length == 4) break;
    }
    if (revision != _scopeRevision()) throw StateError('阅读范围已变化，请按新位置重试');
    return RecallResults(chosen, materials: materials);
  }

  Future<void> _readRecall() => Navigator.push<void>(
    context,
    MaterialPageRoute(
      builder: (_) => ReadRecallPage(
        store: widget.store,
        bookId: _book!.id,
        position: _visible.isEmpty ? _position : _visible.first.start,
        search: (query, cancelled) async {
          final bookId = _book?.id;
          if (bookId == null) throw StateError('请先打开书籍');
          final revision = _scopeRevision();
          final settings = await _aiRepository.settings(bookId);
          final hits = await widget.store.searchRecall(
            _recallAccess(settings, bookId),
            query,
            cancelled: cancelled,
          );
          if (revision != _scopeRevision()) throw StateError('阅读范围已变化，请重新查找');
          return hits;
        },
        onJump: (source) {
          Navigator.pop(context);
          unawaited(_jumpQuote(source));
        },
        onExplain: (source, query) {
          Navigator.pop(context);
          unawaited(
            _explain(
              sourceOverride: source,
              recallQuery: query,
              recalling: true,
            ),
          );
        },
        onReadChanged: () => _scopeEpoch++,
      ),
    ),
  );

  Future<void> _textSearch() async {
    final book = _book;
    if (book == null || !_textReady) return;
    final settings = await _aiRepository.settings(book.id);
    if (!mounted || _book?.id != book.id) return;
    final token = _readToken, scope = _scopeEpoch;
    final access = TextSearchAccess(
      bookId: book.id,
      position: _visible.isEmpty ? _position : _visible.first.start,
      visible: List.of(_visible),
      strict: settings.strict,
      historical: settings.historicalRead,
    );
    await Navigator.push<void>(
      context,
      MaterialPageRoute(
        builder: (_) => TextSearchView(
          strict: settings.strict,
          search: (query, after, sensitive, cancelled, progress) async {
            final latest = await _aiRepository.settings(book.id);
            if (latest.strict != settings.strict ||
                latest.historicalRead != settings.historicalRead) {
              throw StateError('防剧透设置已变化，请关闭后重新查找');
            }
            bool invalid() =>
                cancelled() ||
                !mounted ||
                _book?.id != book.id ||
                _readToken != token ||
                _scopeEpoch != scope;
            final result = await widget.store.searchText(
              access,
              query,
              after: after,
              caseSensitive: sensitive,
              cancelled: invalid,
              onProgress: progress,
            );
            final finalSettings = await _aiRepository.settings(book.id);
            if (invalid() ||
                finalSettings.strict != settings.strict ||
                finalSettings.historicalRead != settings.historicalRead) {
              throw StateError('阅读范围或设置已变化，请重新查找');
            }
            return result;
          },
          onJump: (source) {
            Navigator.pop(context);
            unawaited(_jumpQuote(source));
          },
        ),
      ),
    );
  }

  Future<void> _textFilters({String initialText = ''}) async {
    final book = _book;
    if (book == null || !_textReady) return;
    bool canChange() =>
        mounted &&
        _foreground &&
        _book?.id == book.id &&
        !_ai.busy &&
        !_ideaSession.busy &&
        !_chapterAssistBusy &&
        !_busy;
    if (!canChange()) {
      setState(() => _error = '请等待当前任务完成或先停止生成');
      return;
    }
    await _persistPosition();
    if (!mounted) return;
    final settings = await _aiRepository.settings(book.id);
    if (!mounted) {
      return;
    }
    final visible = List<SourceRange>.of(_visible),
        position = _visible.isEmpty ? _position : _visible.first.start;
    final token = _readToken, scope = _scopeEpoch;
    final saved = await Navigator.push<bool>(
      context,
      MaterialPageRoute(
        builder: (_) => TextFilterLibrary(
          strict: settings.strict,
          aiOnly: book.kind == 'pdf',
          initialText: initialText,
          loadRules: () async =>
              (await widget.store.filterPolicy(book.id)).rules,
          canMutate: canChange,
          templates: (rules) async {
            final choice = await Navigator.push<RuleTemplateChoice>(
              context,
              MaterialPageRoute(
                builder: (_) => RuleTemplatesPage(
                  store: widget.store,
                  kind: 'filters',
                  draft: {
                    'rules': [for (final r in rules) r.toJson()],
                  },
                ),
              ),
            );
            if (choice == null) return null;
            if (!choice.merge) return choice.value.filters;
            final next = <TextFilterRule>[...rules];
            final existing = rules.map((r) => r.text).toSet();
            for (final rule in choice.value.filters) {
              if (existing.add(rule.text)) next.add(rule);
            }
            return next;
          },
          cancelPreview: () => _filterPreviewJob?.cancel(),
          preview: (rules, cancelled, progress) async {
            final job = _filterPreviewJob = FilterPreviewJob();
            bool invalid() =>
                cancelled() ||
                !mounted ||
                !_foreground ||
                _book?.id != book.id ||
                token != _readToken ||
                scope != _scopeEpoch;
            try {
              Future<void> checkPreviewScope() async {
                final latest = await _aiRepository.settings(book.id);
                if (invalid() ||
                    latest.strict != settings.strict ||
                    latest.historicalRead != settings.historicalRead) {
                  throw StateError('阅读范围或防剧透设置已变化，请重新打开过滤库');
                }
              }

              await checkPreviewScope();
              final result = await job.run(
                widget.store,
                book.id,
                rules,
                cancelled: invalid,
                onProgress: progress,
                permitted: (source) async {
                  if (invalid()) {
                    throw StateError('预览已暂停');
                  }
                  if (!settings.strict) {
                    return true;
                  }
                  final read = await widget.store.readRanges(
                    book.id,
                    source.start,
                    source.end,
                  );
                  return coversRange([
                    ...visible,
                    for (final r in read)
                      if (settings.historicalRead || r.start < position)
                        SourceRange(
                          r.start,
                          settings.historicalRead || r.end <= position
                              ? r.end
                              : position,
                        ),
                  ], SourceRange(source.start, source.end));
                },
              );
              await checkPreviewScope();
              return result;
            } finally {
              if (identical(_filterPreviewJob, job)) {
                _filterPreviewJob = null;
              }
            }
          },
          saveRules: (rules) async {
            if (!canChange()) throw StateError('当前任务或阅读状态已变化，请稍后重试');
            await widget.store.saveTextFilters(book.id, rules);
          },
        ),
      ),
    );
    if (saved == true && mounted && _book?.id == book.id) {
      _pauseAuto();
      _scopeEpoch++;
      _selection = null;
      _rangeAnchor = null;
      _visible = const [];
      if (_ai.current?.source.bookId == book.id) {
        _ai.current = await _aiRepository.byId(_ai.current!.id);
      }
      if (book.kind == 'text') await _loadAt(_position, newVisit: false);
      if (mounted) setState(() {});
      await _refreshQuotes(book.id);
    }
  }

  Future<void> _chapterRules({String example = ''}) async {
    final book = _book;
    if (book == null ||
        book.kind != 'text' ||
        book.path.toLowerCase().endsWith('.epub') ||
        _loading) {
      return;
    }
    if (_ai.busy || _ideaSession.busy || _chapterAssistBusy || _busy) {
      setState(() => _error = '请先等待当前任务完成或停止生成');
      return;
    }
    if (example.length > 120 ||
        example.contains('\n') ||
        example.contains('\r')) {
      setState(() => _error = '请选择一行完整标题作为示例，最多 120 字符');
      return;
    }
    await _persistPosition();
    final titleSettings = await _aiRepository.settings(book.id);
    if (!mounted) return;
    final applied = await Navigator.push<bool>(
      context,
      MaterialPageRoute(
        builder: (_) => ChapterRulesPage(
          store: widget.store,
          repository: _shelfRepository,
          book: book,
          hideUnreadTitles: _reading.hideUnreadTitles,
          ceiling: titleSettings.historicalRead ? book.units : _position,
          visible: List.unmodifiable(_visible),
          initialExample: example,
          estimatePattern: (examples) => ChapterPatternAssistant(
            _aiRepository,
            _vault,
          ).estimate(book.id, examples),
          suggestPattern: (examples, estimate) async {
            if (_chapterAssistBusy || _ai.busy || _ideaSession.busy) {
              throw StateError('已有 AI 任务进行中');
            }
            final assistant = ChapterPatternAssistant(
              _aiRepository,
              _vault,
              requestFactory: widget.requestFactory,
              coordinator: _aiCoordinator,
              onNotice: (notice) {
                if (mounted) {
                  ScaffoldMessenger.of(context)
                      .showSnackBar(SnackBar(content: Text(notice)));
                }
              },
            );
            _chapterAssistant = assistant;
            setState(() => _chapterAssistBusy = true);
            try {
              return await assistant.suggest(
                book.id,
                examples,
                expectedEstimate: estimate,
                permitted: () => mounted && _foreground && _book?.id == book.id,
                onUsage: (usage) =>
                    _shelfRepository.recordChapterAssistUsage(book.id, usage),
              );
            } finally {
              _chapterAssistant = null;
              if (mounted) setState(() => _chapterAssistBusy = false);
            }
          },
          cancelSuggestion: () => _chapterAssistant?.cancel(),
        ),
      ),
    );
    if (applied == true && mounted && _book?.id == book.id) {
      _scopeEpoch++;
      await _loadAt(_position, newVisit: false);
    }
  }

  Future<bool> _scopeAllowed(
    SourceSelection source,
    CompanionSettings settings,
  ) async {
    final book = _book;
    if (book == null || book.id != source.bookId || !_textAi) {
      return false;
    }
    final token = _readToken;
    final visible = _visible;
    final position = visible.isEmpty ? _position : visible.first.start;
    final allowed = await widget.store.permitsSource(
      book.id,
      SourceRange(source.start, source.end),
      visible: visible,
      position: position,
      historical: settings.historicalRead,
    );
    return mounted &&
        token == _readToken &&
        identical(visible, _visible) &&
        _book?.id == book.id &&
        allowed;
  }

  Future<List<SourceRange>> _reportAllowedRanges(
    int bookId,
    CompanionSettings settings,
  ) async {
    final book = _book;
    if (book == null || book.id != bookId || !_textAi) return const [];
    final token = _readToken, epoch = _scopeEpoch;
    final visible = _visible;
    final position = visible.isEmpty ? _position : visible.first.start;
    final row = await widget.store
        .customSelect('SELECT units FROM books WHERE id=$bookId')
        .getSingle();
    final units = row.read<int>('units');
    final ranges = !settings.strict
        ? <SourceRange>[if (units > 0) SourceRange(0, units)]
        : mergeRanges([
            ...visible,
            for (final range in await widget.store.readRanges(bookId, 0, units))
              if (settings.historicalRead || range.start < position)
                SourceRange(
                  range.start,
                  settings.historicalRead
                      ? range.end
                      : math.min(range.end, position),
                ),
          ]);
    if (!mounted ||
        token != _readToken ||
        epoch != _scopeEpoch ||
        !identical(visible, _visible) ||
        _book?.id != bookId) {
      throw StateError('阅读范围已变化，请重新核对报告资料');
    }
    return ranges;
  }

  bool get _liveSourceOutsideViewport {
    final source = _ai.current?.source;
    return _showLive &&
        source != null &&
        source.bookId == _book?.id &&
        _visible.isNotEmpty &&
        !_visible.any(
          (range) => range.start < source.end && range.end > source.start,
        );
  }

  void _visibleChanged(int bookId, int revision, List<SourceRange> ranges) {
    if (_book?.id != bookId || _readerRevision != revision) return;
    if (_book?.kind == 'text') _visibleTextOffset = _position;
    if (_visible.length == ranges.length &&
        List.generate(
          ranges.length,
          (i) => ranges[i] == _visible[i],
        ).every((v) => v)) {
      return;
    }
    final wasOutside = _liveSourceOutsideViewport;
    _visible = ranges;
    if (wasOutside != _liveSourceOutsideViewport && mounted) {
      setState(() {});
    }
    OrdinaryPerformance.current?.noteReaderViewport(bookId, ranges);
    _signalScope();
    _autoViewportEpoch++;
    _updateAuto();
    final book = _book;
    if (book != null && ranges.isNotEmpty && ranges.last.end > _reached) {
      _reached = ranges.last.end;
      unawaited(
        widget.store.recordReached(book.id, _reached).catchError((Object _) {
          if (mounted) setState(() => _error = '最远阅读位置保存失败');
        }),
      );
    }
  }

  void _markRead(int bookId, int revision, List<SourceRange> ranges) {
    final book = _book;
    if (book == null ||
        book.id != bookId ||
        _readerRevision != revision ||
        !_foreground ||
        !_routeVisible ||
        ModalRoute.of(context)?.isCurrent != true) {
      return;
    }
    unawaited(
      widget.store
          .markRead(book.id, ranges)
          .then((_) => _analysis.readChanged(book.id, ranges))
          .catchError((Object _) {
            if (mounted) setState(() => _error = '已读范围保存失败，本次未扩大 AI 允许范围');
          }),
    );
  }

  Future<void> _recoverAi() async {
    try {
      await _aiRepository.recoverInterrupted();
      await _ideas.recoverInterrupted();
    } catch (_) {
      if (mounted) setState(() => _error = 'AI 历史恢复失败，请重新打开软件');
    }
  }

  void _aiChanged() {
    if (!mounted) return;
    _updateAuto();
    setState(() {});
    if (_followOutput && _showLive && _ai.current?.source.bookId == _book?.id) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _followOutput && _panelScroll.hasClients) {
          _panelScroll.jumpTo(_panelScroll.position.maxScrollExtent);
        }
      });
    }
  }

  bool get _autoPermission =>
      mounted &&
      _experience.autoEnabled &&
      _autoRunning &&
      _textReady &&
      !_loading &&
      !_busy &&
      !_interacting &&
      _foreground &&
      _routeVisible &&
      ModalRoute.of(context)?.isCurrent == true;

  void _updateAuto() {
    _analysis.readingChanged(
      AnalysisReadingView(
        bookId: _book?.id ?? -1,
        position: _position,
        visible: List.unmodifiable(_visible),
        active:
            _textReady &&
            !_busy &&
            !_interacting &&
            _foreground &&
            _routeVisible &&
            ModalRoute.of(context)?.isCurrent == true,
        idle: _readingIdle,
      ),
    );
    _autoTracker.update(
      _visible,
      active:
          _autoPermission &&
          _readingIdle &&
          !_ai.busy &&
          !_ideaSession.busy &&
          !_chapterAssistBusy,
      delay: Duration(seconds: _experience.delaySeconds),
      threshold: _experience.newContent,
    );
  }

  void _pauseAuto() {
    if (!mounted) return;
    setState(() => _autoRunning = false);
    _updateAuto();
  }

  List<Rect> _toolbarOcclusions() {
    Rect? boundsOf(GlobalKey key) {
      final box = key.currentContext?.findRenderObject();
      if (box is! RenderBox || !box.attached || !box.hasSize) return null;
      return box.localToGlobal(Offset.zero) & box.size;
    }

    final viewport = boundsOf(_shortReaderViewportKey);
    final region = viewport == null ? null : boundsOf(_readerRegionKey);
    final toolbar = _experience.toolbarFloating ? boundsOf(_toolbarKey) : null;
    return [
      ?toolbar,
      if (region != null && viewport != null) ...[
        if (region.top < viewport.top)
          Rect.fromLTRB(
            region.left,
            region.top,
            region.right,
            math.min(region.bottom, viewport.top),
          ),
        if (region.bottom > viewport.bottom)
          Rect.fromLTRB(
            region.left,
            math.max(region.top, viewport.bottom),
            region.right,
            region.bottom,
          ),
      ],
    ];
  }

  Future<void> _saveExperience() async {
    final id = _book?.id, value = _experience;
    if (id == null) return;
    try {
      await _shelfRepository.saveExperience(id, value);
    } catch (_) {
      if (mounted) setState(() => _error = '交互设置保存失败，请重试');
    }
  }

  Future<void> _interactionSettings() async {
    final book = _book;
    if (book == null || _loading) return;
    final wasEnabled = _experience.autoEnabled;
    final result = await Navigator.push<ReaderExperience>(
      context,
      MaterialPageRoute(
        builder: (_) => ReaderInteractionSettings(
          initial: _experience,
          supportsAi: _textAi,
          supportsTextPaging: book.kind == 'text',
        ),
      ),
    );
    if (!mounted || _book?.id != book.id || result == null) return;
    try {
      await _shelfRepository.saveExperience(book.id, result);
      if (!mounted || _book?.id != book.id) return;
      setState(() {
        _experience = result;
        if (!result.autoEnabled) {
          _autoRunning = false;
        } else if (!wasEnabled) {
          _autoRunning = true;
        }
        _visible = const [];
        _selection = null;
        _scopeEpoch++;
      });
      _updateAuto();
    } catch (_) {
      if (mounted) setState(() => _error = '交互设置保存失败，请重试');
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!mounted) return;
    setState(() => _foreground = state == AppLifecycleState.resumed);
    _syncSystemUi();
    if (!_foreground) {
      _autoRunning = false;
      _clearNavigationHighlight();
    }
    if (!_foreground) {
      _chapterAssistant?.cancel();
      _filterPreviewJob?.cancel();
      if (Theme.of(context).platform == TargetPlatform.android) {
        _pdfKey.currentState?.pauseIndex();
        _analysis.pause(immediately: true);
        _reports.pause(immediately: true);
      }
    }
    _updateAuto();
    if (Platform.isAndroid && state != AppLifecycleState.resumed) {
      _cancelImport();
      _ai.stop(paused: true);
      _ideaSession.stop(paused: true);
      _positionTimer?.cancel();
      unawaited(_persistPosition());
    }
  }

  void _cancelImport() {
    _cancelRequested = true;
    _job?.cancel();
    _importJob?.cancel();
    _folderJob?.cancel();
  }

  @override
  void dispose() {
    _navigationHighlightTimer?.cancel();
    unawaited(_systemUi.restore());
    unawaited(_sourceRemovalSubscription.cancel());
    widget.routes?.unsubscribe(this);
    WidgetsBinding.instance.removeObserver(this);
    _job?.cancel();
    _importJob?.cancel();
    _folderJob?.cancel();
    _ai.removeListener(_aiChanged);
    _ai.dispose();
    _analysis.dispose();
    unawaited(_graphSource.close());
    _reports.dispose();
    _ideaSession.removeListener(_aiChanged);
    _ideaSession.dispose();
    _panelScroll.dispose();
    _positionTimer?.cancel();
    _autoTracker.dispose();
    _chapterAssistant?.cancel();
    _filterPreviewJob?.cancel();
    _scopeSignal.dispose();
    super.dispose();
  }

  Future<void> _refresh() async {
    if (mounted) await _shelfKey.currentState?.refresh();
  }

  void _identityProgress(OriginalIdentityProgress value) {
    if (!mounted) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (value.bytesRead > 0 && now - _identityProgressMs < 100) return;
    _identityProgressMs = now;
    setState(() {
      _folderProgress = value.bytesRead == 0
          ? '已检查 ${value.done} / ${value.total} 本旧书'
          : '检查重复书籍 ${value.done + 1} / ${value.total} · ${value.title}（${(value.bytesRead / 1048576).toStringAsFixed(1)} / ${(value.totalBytes / 1048576).toStringAsFixed(1)} MiB）';
    });
  }

  Future<bool?> _chooseDuplicate(DuplicateOriginal candidate) async {
    if (!mounted || _cancelRequested || !_foreground) return null;
    if (!candidate.trashed) return true;
    final choice = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('相同文件已在回收站'),
        content: Text(
          '《${candidate.book.title}》与本次选择的文件完全相同。恢复并打开会保留原来的进度、标记与讨论。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('另存副本'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('恢复并打开'),
          ),
        ],
      ),
    );
    if (!mounted || _cancelRequested || !_foreground) return null;
    if (choice == true) {
      await _shelfRepository.trash(candidate.book.id, false);
      await _refresh();
    }
    return choice;
  }

  Future<SourceImportDecision?> _chooseSourceVersion(
    List<SourceVersionCandidate> candidates,
  ) async {
    if (!mounted || _cancelRequested || !_foreground) return null;
    final result = await showSourceImportDialog(context, candidates);
    return !mounted || _cancelRequested || !_foreground ? null : result;
  }

  Future<void> _beforeSourceUpdate(int bookId) async {
    final family = (await widget.store.bookVersion(bookId)).familyId;
    Future<bool> affected(int? id) async =>
        id != null && (await widget.store.bookVersion(id)).familyId == family;
    int? before;
    while (true) {
      final versions = await widget.store.bookVersionPage(
        bookId,
        beforeRevision: before,
      );
      if (versions.isEmpty) break;
      for (final version in versions) {
        await _ai.pauseBook(version.bookId);
        _ideaSession.pauseBook(version.bookId);
      }
      before = versions.last.revision;
    }
    final analysisBook = _analysis.startingJobId == null
        ? _analysis.activeBookId
        : (await widget.store.analysisJob(_analysis.startingJobId!))?.bookId;
    if ((_analysis.busy || _analysis.preparing) &&
        await affected(analysisBook)) {
      _analysis.pause(immediately: true);
      try {
        await _analysis.waitForIdle();
      } catch (_) {
        if (_analysis.busy) rethrow;
      }
    }
    final reportBook =
        _reports.preparingBookId ??
        (_reports.activeId == null
            ? null
            : (await widget.store.report(_reports.activeId!))?.bookId);
    if ((_reports.busy || _reports.preparing) && await affected(reportBook)) {
      _reports.pause(immediately: true);
      try {
        await _reports.waitForIdle();
      } catch (_) {
        if (_reports.busy || _reports.preparing) rethrow;
      }
    }
    if (await affected(_book?.id)) {
      _pauseAuto();
      _scopeEpoch++;
      _chapterAssistant?.cancel();
    }
  }

  void _sourceVerificationProgress(SourceVerificationProgress value) {
    if (!mounted) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (value.bytes > 0 &&
        value.bytes < value.total &&
        now - _identityProgressMs < 100) {
      return;
    }
    _identityProgressMs = now;
    setState(
      () => _folderProgress =
          '正在核验${value.incoming ? '新' : '旧'}原文（${(value.bytes / 1048576).toStringAsFixed(1)} / ${(value.total / 1048576).toStringAsFixed(1)} MiB）',
    );
  }

  Future<void> _versionsPage() async {
    final book = _book;
    if (book == null || _busy || _libraryBusy) return;
    final choice = await Navigator.of(context).push<SourceVersionChoice>(
      MaterialPageRoute(
        builder: (_) => BookVersionsPage(
          store: widget.store,
          bookId: book.id,
          shelf: _shelfRepository,
        ),
      ),
    );
    if (!mounted || choice == null) return;
    if (choice.update) {
      await _import(updateBookId: choice.bookId);
    } else {
      final row = await _shelfRepository.byId(choice.bookId);
      if (mounted && row != null && !row.trashed) await _open(row.book);
    }
  }

  Future<void> _matchSource() async {
    final source = _selection;
    final book = _book;
    if (source == null || book == null || _busy || _libraryBusy) return;
    try {
      final settings = await _aiRepository.settings(book.id);
      if (settings.strict && !await _scopeAllowed(source, settings)) {
        throw StateError('请先回到允许范围内重新选文');
      }
      if (!mounted || _book?.id != book.id) return;
      final matched = await Navigator.push<SourceSelection>(
        context,
        MaterialPageRoute(
          builder: (_) => SourceMatchPage(
            matcher: SourceMatcher(widget.store, _shelfRepository),
            source: source,
            canUse: (target) async {
              final settings = await _aiRepository.settings(target.bookId);
              if (!settings.strict) return true;
              final state = await widget.store.readingState(target.bookId);
              return widget.store.permitsSource(
                target.bookId,
                SourceRange(target.start, target.end),
                visible: const [],
                position: state.offset,
                historical: settings.historicalRead,
              );
            },
          ),
        ),
      );
      if (!mounted || matched == null) return;
      final version = await widget.store.bookVersion(matched.bookId);
      if (!version.isCurrent) throw StateError('当前版本已变化，请重新核对');
      final next = await _shelfRepository.byId(matched.bookId);
      if (!mounted || next == null || next.trashed) return;
      await _open(next.book, initialPosition: matched.start);
      if (mounted && _book?.id == matched.bookId) await _jumpQuote(matched);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    }
  }

  Future<void> _import({int? updateBookId, List<String>? droppedPaths}) async {
    final navigation = _bookNavigation;
    if (_busy || _libraryBusy) return;
    // Explorer keeps keyboard focus while dropping into an inactive window.
    // Only this explicit Windows drop accepts that state; normal imports and
    // Android background cancellation retain their existing behavior.
    bool importForeground() =>
        _foreground ||
        (Platform.isWindows && droppedPaths != null && _routeVisible);

    setState(() {
      _busy = true;
      _error = null;
      _progress = null;
      _folderProgress = null;
      _cancelRequested = false;
    });
    final results = <BookImportResult>[];
    var total = 0;
    try {
      final List<PlatformFile> files;
      if (droppedPaths == null) {
        final picked = await FilePicker.platform.pickFiles(
          type: FileType.custom,
          allowedExtensions: ['txt', 'md', 'pdf', 'epub', 'zip', 'cbz'],
          withData: false,
          withReadStream: true,
          allowMultiple: updateBookId == null,
        );
        if (picked == null || !mounted) return;
        files = picked.files;
      } else {
        if (droppedPaths.length > 512) {
          throw const FormatException('一次最多拖入512个文件，请分批导入');
        }
        files = [];
        for (final path in droppedPaths.toSet()) {
          if (!mounted || _cancelRequested || !importForeground()) return;
          try {
            if (![
              '.txt',
              '.md',
              '.pdf',
              '.epub',
              '.zip',
              '.cbz',
            ].contains(p.extension(path).toLowerCase())) {
              throw const FormatException('支持 TXT、Markdown、EPUB、PDF、ZIP 和 CBZ');
            }
            final file = File(path);
            final stat = await file.stat();
            if (stat.type != FileSystemEntityType.file) {
              throw const FormatException('请拖入书籍文件；漫画文件夹请使用导入文件夹');
            }
            files.add(
              PlatformFile(name: p.basename(path), path: path, size: stat.size),
            );
          } catch (error) {
            results.add(
              BookImportResult(
                p.basename(path),
                BookImportStatus.failed,
                error: error is FormatException ? error.message : '无法读取拖入的文件',
              ),
            );
          }
        }
      }
      if (!mounted) return;
      total = files.length + results.length;
      // Returning from Android's picker is an explicit new user action.
      // Once processing begins, backgrounding cancels the whole pending queue.
      _cancelRequested = false;
      final importProfiles = await _aiRepository.profiles();
      if (!mounted || _cancelRequested || !importForeground()) return;
      var importSettings = const ImportReviewSettings();
      if (files.length > 1) {
        final templates = await CompanionTemplateRepository(_aiRepository)
            .entries();
        if (!mounted || _cancelRequested || !importForeground()) return;
        final selected = await showImportBatchSettings(
          context,
          [for (final file in files) file.name],
          profiles: importProfiles,
          templates: templates,
        );
        if (selected == null ||
            !mounted ||
            _cancelRequested ||
            !importForeground()) {
          return;
        }
        importSettings = selected;
      }
      for (var i = 0; i < files.length && !_cancelRequested && mounted; i++) {
        final file = files[i];
        setState(() {
          _importName = file.name;
          _importIndex = i + 1;
          _importTotal = total;
          _progress = null;
        });
        final source =
            file.readStream ??
            (file.path == null ? null : File(file.path!).openRead());
        if (source == null) {
          results.add(
            BookImportResult(
              file.name,
              BookImportStatus.failed,
              error: '无法读取所选文件',
            ),
          );
          continue;
        }
        final job = BookImportJob(widget.store, widget.library);
        _importJob = job;
        results.add(
          await job.run(
            file.name,
            source,
            settings: importSettings,
            reviewImport: !importSettings.reviewEachFile
                ? null
                : (original, name, defaults) async {
                    if (!mounted || _cancelRequested || !importForeground()) {
                      return null;
                    }
                    final templates = await CompanionTemplateRepository(
                      _aiRepository,
                    ).entries();
                    if (!mounted || _cancelRequested || !importForeground()) {
                      return null;
                    }
                    final result = await showImportReview(
                      context,
                      original,
                      name,
                      defaults,
                      profiles: importProfiles,
                      templates: templates,
                      cancelled: () =>
                          !mounted || _cancelRequested || !importForeground(),
                    );
                    return !mounted || _cancelRequested || !importForeground()
                        ? null
                        : result;
                  },
            reuseExisting: true,
            chooseDuplicate: _chooseDuplicate,
            chooseSourceVersion: _chooseSourceVersion,
            updateBookId: updateBookId,
            beforeSourceUpdate: _beforeSourceUpdate,
            onSourceVerification: _sourceVerificationProgress,
            onIdentityProgress: _identityProgress,
            markdownDirectory: file.path == null
                ? null
                : File(file.path!).parent,
            onProgress: (value) {
              if (mounted) {
                setState(() {
                  _progress = value;
                  _folderProgress = null;
                });
              }
            },
          ),
        );
        _importJob = null;
      }
    } catch (error) {
      if (mounted) setState(() => _error = error.toString());
    } finally {
      _importJob = null;
      if (mounted) {
        setState(() {
          _busy = false;
          _importName = null;
          _folderProgress = null;
        });
        await _refresh();
      }
    }
    if (!mounted) return;
    final currentBook = _book;
    if (currentBook != null) {
      final version = await widget.store.bookVersion(currentBook.id);
      if (mounted && _book?.id == currentBook.id) {
        setState(() => _bookVersion = version);
      }
    }
    if (!mounted) return;
    for (final result in results) {
      if (result.status == BookImportStatus.imported &&
          !result.updated &&
          [
            '.txt',
            '.md',
            '.epub',
            '.pdf',
          ].contains(p.extension(result.name).toLowerCase())) {
        final imported = await _shelfRepository.byId(result.bookId!);
        if (imported?.contentType == 'novel') {
          _analysisPrompts.add(result.bookId!);
        }
      }
    }
    if (!mounted) return;
    if (total > 1) {
      await showImportResults(context, results, total: total);
    } else if (results.isNotEmpty) {
      final result = results.single;
      if (result.status == BookImportStatus.imported ||
          result.status == BookImportStatus.existing) {
        if (result.notice.isNotEmpty) setState(() => _error = result.notice);
        final entry = await _shelfRepository.byId(result.bookId!);
        if (mounted && entry != null && navigation == _bookNavigation) {
          await _open(entry.book);
        }
      } else if (result.error.isNotEmpty) {
        setState(() => _error = result.error);
      }
    }
  }

  Future<void> _importFolder() async {
    final navigation = _bookNavigation;
    if (_busy || _libraryBusy) return;
    setState(() {
      _busy = true;
      _error = null;
      _cancelRequested = false;
      _folderProgress = '请选择图片文件夹';
    });
    BookImportResult? result;
    try {
      final picker = ComicFolderPicker();
      final selection = await picker.pick();
      if (!mounted || selection == null) return;
      _cancelRequested = false;
      final job = ComicFolderImportJob(widget.store, widget.library);
      _folderJob = job;
      setState(() {
        _importName = selection.name;
        _importIndex = 1;
        _importTotal = 1;
        _folderProgress = '正在查找图片…';
      });
      result = await job.run(
        selection.name,
        directory: selection.directory,
        chooseDuplicate: _chooseDuplicate,
        chooseSourceVersion: _chooseSourceVersion,
        beforeSourceUpdate: _beforeSourceUpdate,
        onSourceVerification: _sourceVerificationProgress,
        pack: selection.tree == null
            ? null
            : (destination, progress) =>
                  picker.run(job, selection, destination, progress),
        onProgress: (progress) {
          if (mounted) setState(() => _folderProgress = progress.description);
        },
      );
      if (mounted && result.error.isNotEmpty) {
        setState(() => _error = result!.error);
      }
      if (mounted && result.notice.isNotEmpty) {
        setState(() => _error = result!.notice);
      }
    } catch (error) {
      if (mounted) setState(() => _error = '图片文件夹导入未完成：$error');
    } finally {
      _folderJob = null;
      if (mounted) {
        setState(() {
          _busy = false;
          _folderProgress = null;
          _importName = null;
        });
        await _refresh();
      }
    }
    if (mounted &&
        (result?.status == BookImportStatus.imported ||
            result?.status == BookImportStatus.existing)) {
      final entry = await _shelfRepository.byId(result!.bookId!);
      if (mounted && entry != null && navigation == _bookNavigation) {
        await _open(entry.book);
      }
    }
  }

  Future<void> _sample(int units) async {
    if (_busy || _libraryBusy) return;
    if (_busy) return;
    // The sample is itself generated as a stream, never as a whole-book string.
    Stream<List<int>> sample() async* {
      const paragraph =
          '第一个清晨，林舟在旧书里发现了一张地图。\n'
          '“先别急着走。”她把纸页放回桌上，窗外的雨还没有停。\n'
          '他想起昨日未说完的话，也想起那只会认路的小狐狸。👩🏽‍🚀\n\n';
      var written = 0;
      final data = paragraph.codeUnits;
      while (written < units) {
        final buffer = StringBuffer();
        for (var i = 0; i < 100 && written < units; i++) {
          buffer.write(paragraph);
          written += data.length;
        }
        yield const Utf8Encoder().convert(buffer.toString());
      }
    }

    await _ingest('测试小说_${units ~/ 10000}万字.txt', sample());
  }

  Future<void> _ingest(String name, Stream<List<int>> source) async {
    final navigation = _bookNavigation;
    setState(() {
      _busy = true;
      _error = null;
      _progress = null;
      _folderProgress = null;
      _cancelRequested = false;
    });
    BookImportResult? result;
    final job = BookImportJob(widget.store, widget.library);
    _importJob = job;
    try {
      result = await job.run(
        name,
        source,
        reuseExisting: true,
        chooseDuplicate: _chooseDuplicate,
        onIdentityProgress: _identityProgress,
        onProgress: (value) {
          if (mounted) {
            setState(() {
              _progress = value;
              _folderProgress = null;
            });
          }
        },
      );
      if (mounted && result.error.isNotEmpty) {
        setState(() => _error = result!.error);
      }
      if (mounted && result.notice.isNotEmpty) {
        setState(() => _error = result!.notice);
      }
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    } finally {
      _importJob = null;
      if (mounted) {
        setState(() {
          _busy = false;
          _folderProgress = null;
        });
        await _refresh();
        if ((result?.status == BookImportStatus.imported ||
                result?.status == BookImportStatus.existing) &&
            mounted) {
          final entry = await _shelfRepository.byId(result!.bookId!);
          if (mounted && entry != null && navigation == _bookNavigation) {
            await _open(entry.book);
          }
        }
      }
    }
  }

  Future<void> _open(
    BookEntry book, {
    int? initialPosition,
    int? initialChapterOrdinal,
  }) async {
    if (_busy || _libraryBusy) return;
    final navigation = ++_bookNavigation;
    final removed = await widget.store.sourceRemoved(book.id);
    if (!mounted || navigation != _bookNavigation) return;
    if (removed) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('此旧原文已手动清理；原有引用保留，请在版本列表选择可用版本。')),
        );
      }
      return;
    }
    OrdinaryPerformance.current?.bookOpening(book.id);
    _autoRunning = false;
    _readingIdle = false;
    _autoTracker.reset();
    _job?.cancel();
    _positionTimer?.cancel();
    await _persistPosition();
    if (!mounted || navigation != _bookNavigation) return;
    final token = ++_readToken;
    _pdfKey = GlobalKey<PdfSurfaceState>();
    _clearNavigationHighlight();
    setState(() {
      _book = book;
      _contentType = book.kind == 'comic' ? 'comic' : 'novel';
      _bookVersion = null;
      _navigationReturns.clear();
      _selection = null;
      _showLive = _ai.busy && _ai.current?.source.bookId == book.id;
      _window = null;
      _highlight = null;
      _quotes = [];
      _markNotice = null;
      _visitSession = '';
      _rangeAnchor = null;
      _fontSize = 20;
      _reading = const ReadingOptions();
      _experience = const ReaderExperience();
      _position = 0;
      _pdfPage = 0;
      _comicPosition = const ComicPosition(0);
      _comic = ComicReadingOptions.defaults(
        android: defaultTargetPlatform == TargetPlatform.android,
      );
      _comicRevision++;
      _loading = true;
      _visible = const [];
      _reached = 0;
      _chapter = null;
    });
    try {
      final version = await widget.store.bookVersion(book.id);
      final logicalBook = await _shelfRepository.byId(version.currentBookId);
      await _shelfRepository.touchRead(book.id);
      if (mounted && token == _readToken) {
        setState(() {
          _bookVersion = version;
          _contentType =
              logicalBook?.contentType ??
              (book.kind == 'comic' ? 'comic' : 'novel');
        });
      }
      await _aiRepository.settings(book.id);
      final experience = await _shelfRepository.experience(book.id);
      if (mounted && token == _readToken) {
        setState(() => _experience = experience);
      }
    } catch (_) {
      if (mounted && token == _readToken) {
        setState(() => _error = '本书伴读设置读取失败，阅读仍可继续');
      }
    }
    if (!mounted || token != _readToken) return;
    if (book.kind == 'pdf') {
      try {
        final row = await _shelfRepository.pdfAnchor(book.id);
        final options = await _shelfRepository.pdfReading(book.id);
        final reached = await widget.store.farthestReached(book.id);
        if (!mounted || token != _readToken) return;
        setState(() {
          _pdfAnchor = initialPosition == null
              ? row
              : PdfPosition(initialPosition);
          _pdfPage = _pdfAnchor.page;
          _pdfOptions = options;
          _reached = reached;
          _loading = false;
          _visitSession = _newVisitSession();
        });
        await _refreshQuotes(book.id);
      } catch (error) {
        if (mounted && token == _readToken) {
          setState(() {
            _loading = false;
            _error = 'PDF 阅读设置读取失败：$error';
          });
        }
      }
      return;
    }
    if (book.kind == 'comic') {
      try {
        final options = await _shelfRepository.comicReading(
          book.id,
          android: defaultTargetPlatform == TargetPlatform.android,
        );
        final position = initialPosition == null
            ? await _shelfRepository.comicPosition(book.id, book.units)
            : ComicPosition(
                initialPosition.clamp(0, math.max(0, book.units - 1)),
              );
        if (!mounted || token != _readToken) return;
        setState(() {
          _comic = options;
          _comicPosition = position;
          _loading = false;
          _visitSession = _newVisitSession();
        });
      } catch (error) {
        if (mounted && token == _readToken) {
          setState(() {
            _error = '漫画设置读取失败：$error';
            _loading = false;
          });
        }
      }
      return;
    }
    if (book.kind == 'text') {
      if (book.units == 0 && !book.path.toLowerCase().endsWith('.epub')) {
        setState(() {
          _window = ReadingWindow(book.id, const []);
          _loading = false;
        });
        return;
      }
      try {
        final reached = await widget.store.farthestReached(book.id);
        if (!mounted || token != _readToken) return;
        _reached = reached;
        final formatJob = IngestJob();
        _job = formatJob;
        try {
          await widget.store.ensureEpubPresentation(book, formatJob);
        } catch (error) {
          if (mounted && token == _readToken) {
            setState(() => _error = '排版信息未能补齐，暂用文字模式阅读：$error');
          }
        } finally {
          if (_job == formatJob) _job = null;
        }
        final state = await widget.store.readingState(book.id);
        try {
          await widget.store.ensureMarkdownPresentation(
            book,
            cancelled: () => !mounted || token != _readToken || !_foreground,
          );
        } on ImportCancelled {
          if (mounted && token == _readToken) {
            setState(() => _error = 'Markdown 排版准备已暂停；原文仍可阅读，重新打开可继续。');
          }
        } catch (error) {
          if (mounted && token == _readToken) {
            setState(() => _error = 'Markdown 排版未能补齐，暂用文字模式阅读：$error');
          }
        }
        final reading = await _shelfRepository.reading(book.id);
        try {
          await LocalFontSession.shared.ensure(widget.store, reading.font);
        } catch (error) {
          if (mounted && token == _readToken) {
            setState(() {
              _error = '本地字体未加载，暂用系统字体：$error';
            });
          }
        }
        final experience = await _shelfRepository.experience(book.id);
        try {
          await widget.store.ensureTextChapters(
            book,
            isCancelled: () => !mounted || token != _readToken || !_foreground,
          );
        } on ImportCancelled {
          if (mounted && token == _readToken) {
            setState(() => _error = '本地章节识别已暂停；正文仍可阅读，重新打开本书可继续识别。');
          }
        } catch (error) {
          if (mounted && token == _readToken) {
            setState(
              () => _error = '本地目录未生成，正文仍可阅读；可在“本书章节规则”中调整后重试。原因：$error',
            );
          }
        }
        final desiredChapterOrdinal =
            initialChapterOrdinal ?? state.chapterOrdinal;
        final savedChapter = desiredChapterOrdinal == null
            ? null
            : await widget.store.chapterByOrdinal(
                book.id,
                desiredChapterOrdinal,
              );

        final savedVisual = initialPosition == null
            ? await _shelfRepository.epubVisualPosition(book.id)
            : null;
        if (!mounted || token != _readToken) return;
        final desiredPosition = initialPosition ?? state.offset;
        final emptyEnd =
            savedChapter != null &&
            savedChapter.start == book.units &&
            savedChapter.end == book.units &&
            desiredPosition == book.units;
        setState(() {
          _fontSize = state.fontSize;
          _reading = reading;
          _experience = experience;
          _position = desiredPosition.clamp(
            0,
            emptyEnd ? book.units : (book.units - 1).clamp(0, book.units),
          );
        });
        await _loadAt(
          _position,
          visual: savedVisual,
          chapter:
              savedChapter != null &&
                  savedChapter.start <= _position &&
                  savedChapter.end >= _position
              ? savedChapter
              : null,
        );
        await _refreshQuotes(book.id);
      } catch (error) {
        if (mounted && token == _readToken) {
          setState(() {
            _error = error.toString();
            _window = ReadingWindow(book.id, const []);
            _loading = false;
          });
        }
      }
    }
  }

  Future<void> _persistPosition() async {
    final book = _book;
    if (book?.kind == 'pdf' && !_loading) {
      final anchor = _pdfKey.currentState?.currentPosition ?? _pdfAnchor;
      final page = anchor.page, session = _visitSession;
      try {
        final captured = _pdfAnchor;
        final sameViewport =
            anchor.page == captured.page &&
            anchor.fraction == captured.fraction &&
            anchor.xFraction == captured.xFraction &&
            anchor.zoomRatio == captured.zoomRatio;
        await _shelfRepository.savePdfAnchor(
          book!.id,
          anchor,
          visibleEnd: sameViewport && _visible.isNotEmpty
              ? _visible.last.end
              : null,
        );
        if (session.isNotEmpty) {
          await widget.store.recordReadingVisit(book.id, session, page);
        }
      } catch (_) {
        if (mounted) setState(() => _error = 'PDF 阅读位置保存失败，请重试');
      }
      return;
    }
    if (book?.kind == 'comic' && !_loading && book!.units > 0) {
      final position = _comicPosition, session = _visitSession;
      try {
        await widget.store.transaction(() async {
          await _shelfRepository.saveComicPosition(book.id, position);
          if (session.isNotEmpty) {
            await widget.store.recordReadingVisit(
              book.id,
              session,
              position.page,
            );
          }
        });
      } catch (_) {
        if (mounted) setState(() => _error = '漫画进度保存失败，请重试');
      }
      return;
    }
    if (book == null || book.kind != 'text' || _window == null) return;
    final state = ReadingState(
      offset: _position,
      fontSize: _fontSize,
      chapterOrdinal: _chapter?.ordinal,
    );
    final visual = _visualPosition;
    final viewportEnd =
        _visibleTextOffset == state.offset && _visible.isNotEmpty
        ? _visible.last.end
        : state.offset;
    final session = _visitSession;
    final recordVisit =
        session.isNotEmpty && _window!.blocks.isNotEmpty && !_loading;
    try {
      await widget.store.transaction(() async {
        await widget.store.saveReadingState(book.id, state);
        await _shelfRepository.saveEpubVisualPosition(
          book.id,
          visual,
          viewport: (offset: state.offset, end: viewportEnd),
        );
        if (recordVisit) {
          await widget.store.recordReadingVisit(
            book.id,
            session,
            state.offset,
            chapterOrdinal: state.chapterOrdinal,
          );
        }
      });
    } catch (error) {
      if (mounted) setState(() => _error = '阅读位置保存失败：$error');
    }
  }

  void _positionChanged(int position) {
    _position = position;
    _queuePositionSave();
  }

  void _pdfIndexed(int bookId, PdfIndexState value) {
    final book = _book;
    if (book == null || book.id != bookId || book.kind != 'pdf') return;
    // Growing a local index never grants read ranges or changes view identity.
    setState(
      () => _book = BookEntry(
        book.id,
        book.title,
        book.path,
        value.units,
        value.blocks,
        book.state,
        book.kind,
      ),
    );
  }

  void _pdfPageChanged(int bookId, int page) {
    if (_book?.id != bookId || _book?.kind != 'pdf') return;
    _pdfPage = page;
    _queuePositionSave();
    unawaited(
      widget.store
          .pdfPage(bookId, page)
          .then((value) {
            if (mounted &&
                _book?.id == bookId &&
                _pdfPage == page &&
                value != null) {
              _position = value.start;
            }
          })
          .catchError((Object _) {}),
    );
  }

  void _queuePositionSave() {
    _positionTimer?.cancel();
    _positionTimer = Timer(const Duration(milliseconds: 500), () {
      unawaited(_persistPosition());
    });
  }

  void _fontChanged(double amount) {
    setState(() => _fontSize = (_fontSize + amount).clamp(14, 32));
    _queuePositionSave();
  }

  Future<bool> _loadAt(
    int offset, {
    ChapterEntry? chapter,
    SourceSelection? quote,
    EpubVisualPosition? visual,
    bool newVisit = true,
    int? expectedToken,
    _ReaderReturnPoint? sourceGuard,
  }) async {
    final book = _book;
    if (book == null || expectedToken != null && expectedToken != _readToken) {
      return false;
    }
    _clearNavigationHighlight();
    final token = ++_readToken;
    _visible = const [];
    _readingIdle = false;
    _updateAuto();
    try {
      final current =
          chapter ??
          await widget.store.chapterAt(book.id, offset) ??
          ChapterEntry('正文', '', 0, book.units);
      final first = book.blocks == 0
          ? 0
          : await widget.store.ordinalAt(book.id, current.start);
      final last = book.blocks == 0
          ? 0
          : await widget.store.ordinalAt(
              book.id,
              current.end > current.start ? current.end - 1 : current.start,
            );
      final effectiveOffset = current.end > current.start
          ? offset.clamp(current.start, current.end - 1)
          : current.start;
      final target = book.blocks == 0
          ? 0
          : await widget.store.ordinalAt(book.id, effectiveOffset);
      final window = current.start == current.end
          ? await widget.store.chapterWindow(book.id, target, current)
          : await widget.store.window(book.id, target, count: 2);
      final previous = await widget.store.adjacentChapter(
        book.id,
        current.ordinal,
        -1,
      );
      final next = await widget.store.adjacentChapter(
        book.id,
        current.ordinal,
        1,
      );
      if (sourceGuard != null &&
          !await _returnSourceMatches(sourceGuard, token)) {
        return false;
      }
      if (!mounted || _book?.id != book.id || token != _readToken) return false;
      setState(() {
        _window = window;
        _chapter = current;
        _chapterFirst = first;
        _chapterLast = last;
        _targetOrdinal = target;
        _position = effectiveOffset;
        _visualPosition = visual;
        if (newVisit || _visitSession.isEmpty) {
          _visitSession = _newVisitSession();
        }
        _readerRevision++;
        _previousChapter = previous;
        _nextChapter = next;
        _selection = quote;
        _highlight = quote;
        _loading = false;
      });
      _queuePositionSave();
      if (quote != null) _flashNavigationHighlight(quote, token);
      return true;
    } catch (error) {
      if (mounted && token == _readToken) {
        setState(() {
          _error = error.toString();
          _window = ReadingWindow(book.id, const []);
          _loading = false;
        });
      }
      return false;
    }
  }

  Future<void> _editChapters() async {
    final book = _book;
    if (book == null || book.kind != 'text' || _loading || _busy) return;
    final splitOffset = _selection?.bookId == book.id
        ? _selection!.start
        : _position;
    final titlePosition = _position;
    final titleVisible = List<SourceRange>.unmodifiable(_visible);
    if (_ai.busy ||
        _ideaSession.busy ||
        _chapterAssistBusy ||
        _analysis.preparing) {
      setState(() => _error = '请先等待当前任务完成或停止生成');
      return;
    }
    _pauseAuto();
    _analysis.pause(immediately: true);
    try {
      await _analysis.waitForIdle();
    } catch (_) {
      // The caller handled a previously failed start. A completed error future
      // must not require successful API access before local directory editing.
      if (_analysis.busy || _analysis.preparing) {
        if (mounted) setState(() => _error = '后台任务尚未停止，请稍后再打开目录编辑');
        return;
      }
    }
    await _persistPosition();
    final titleSettings = await _aiRepository.settings(book.id);
    if (!mounted || _book?.id != book.id) return;
    await Navigator.push<bool>(
      context,
      MaterialPageRoute(
        builder: (_) => ChapterEditorPage(
          store: widget.store,
          book: book,
          splitOffset: splitOffset,
          hideUnreadTitles: _reading.hideUnreadTitles,
          ceiling: titleSettings.historicalRead ? book.units : titlePosition,
          visible: titleVisible,
        ),
      ),
    );
    if (mounted && _book?.id == book.id) {
      _scopeEpoch++;
      await _loadAt(_position, newVisit: false);
    }
  }

  Future<void> _chapters() async {
    final book = _book;
    if (book == null) return;
    final titleSettings = await _aiRepository.settings(book.id);
    if (!mounted || _book?.id != book.id) return;
    final chapter = await showModalBottomSheet<Object>(
      context: context,
      isScrollControlled: true,
      builder: (context) => FractionallySizedBox(
        heightFactor: .8,
        child: ChapterSheet(
          store: widget.store,
          bookId: book.id,
          hideUnreadTitles: _reading.hideUnreadTitles,
          ceiling: titleSettings.historicalRead ? book.units : _position,
          visible: List.unmodifiable(_visible),
        ),
      ),
    );
    if (chapter is EpubTarget && mounted && _book?.id == book.id) {
      await _jumpEpubTarget(chapter);
    } else if (chapter is ChapterEntry && mounted && _book?.id == book.id) {
      await _jumpTextPosition(chapter.start, chapter: chapter);
    }
  }

  Future<void> _finishRange() async {
    final anchor = _rangeAnchor;
    final selected = _selection;
    if (anchor == null ||
        selected == null ||
        anchor.bookId != selected.bookId) {
      return;
    }
    final token = _readToken;
    // Include both selected endpoint snippets, in either reading direction.
    final from = anchor.start < selected.start ? anchor.start : selected.start;
    final to = anchor.end > selected.end ? anchor.end : selected.end;
    try {
      final source = await widget.store.selection(anchor.bookId, from, to);
      if (!mounted || _book?.id != anchor.bookId || token != _readToken) return;
      setState(() {
        _selection = source;
        _highlight = source;
        _rangeAnchor = null;
      });
    } catch (error) {
      if (mounted) setState(() => _error = error.toString());
    }
  }

  Future<void> _refreshQuotes(int bookId) async {
    final quotes = await widget.store.quotes(bookId);
    if (mounted && _book?.id == bookId) {
      setState(() {
        _quotes = quotes;
        _quoteRevision++;
      });
    }
  }

  Future<void> _saveQuote() async {
    final source = _selection;
    if (source == null) return;
    try {
      await widget.store.saveQuote(source);
      if (mounted && _book?.id == source.bookId) {
        setState(() => _highlight = source);
      }
      await _refreshQuotes(source.bookId);
      if (mounted && _book?.id == source.bookId) {
        _showMarkNotice('划线已保存，可在“书签、划线与笔记”中管理');
      }
    } catch (error) {
      if (mounted) setState(() => _error = error.toString());
    }
  }

  Future<void> _addReadingMark(String kind) async {
    final book = _book;
    if (book == null || !_textAi) return;
    final token = _readToken;
    try {
      SourceSelection? source = _selection;
      if (source == null && kind == 'bookmark' && _visible.isNotEmpty) {
        final range = _visible.first;
        final raw = await widget.store.selection(
          book.id,
          range.start,
          range.end.clamp(range.start, range.start + 512),
        );
        final text = raw.text.characters.take(80).join();
        source = await widget.store.selection(
          book.id,
          raw.start,
          raw.start + text.length,
        );
      }
      if (source == null || source.displayText.trim().isEmpty) {
        if (mounted) setState(() => _error = '请先选择可见正文，再保存标记');
        return;
      }
      if (!mounted || token != _readToken || _book?.id != book.id) return;
      final draft = await editReadingMarkDialog(context, kind: kind);
      if (draft == null ||
          !mounted ||
          _book?.id != book.id ||
          token != _readToken) {
        return;
      }
      await widget.store.addReadingMark(
        source,
        kind: kind,
        label: draft.label,
        note: draft.note,
      );
      if (mounted && _book?.id == book.id) {
        _showMarkNotice('${readingMarkName(kind)}已保存');
      }
    } catch (_) {
      if (mounted) setState(() => _error = '标记保存失败，请重试');
    }
  }

  void _showMarkNotice(String text) {
    setState(() => _markNotice = text);
    if (_panelScroll.hasClients) _panelScroll.jumpTo(0);
  }

  Future<void> _readingMarks() async {
    final book = _book;
    if (book == null) return;
    var navigated = false;
    SourceSelection? jumpSource;
    final route = MaterialPageRoute<void>(
      builder: (_) => ReadingMarksPage(
        store: widget.store,
        bookId: book.id,
        scopeChanges: _scopeSignal,
        onExplain: !_textAi
            ? null
            : (source) {
                Navigator.pop(context);
                unawaited(_explain(sourceOverride: source));
              },
        canDisplay: (source) async {
          final settings = await _aiRepository.settings(book.id);
          return !settings.strict || await _scopeAllowed(source, settings);
        },
        onSource: (source) {
          navigated = true;
          if (book.kind == 'pdf') jumpSource = source;
          Navigator.pop(context);
          if (book.kind != 'pdf') unawaited(_jumpQuote(source));
        },
      ),
    );
    await Navigator.push<void>(context, route);
    if (jumpSource != null) {
      // A source jump can replace the PDF viewer and change its visible scope.
      // Finish removing the marks list before publishing those changes.
      await route.completed;
      if (!mounted || _book?.id != book.id) return;
      await _jumpQuote(jumpSource!);
    }
    if (mounted && _book?.id == book.id) {
      // A deleted mark must not remain painted by the previous temporary
      // navigation highlight. An explicit jump keeps its new target instead.
      if (!navigated) setState(() => _highlight = null);
      await _refreshQuotes(book.id);
    }
  }

  Future<void> _addPageBookmark() async {
    final book = _book, token = _readToken;
    if (book == null || !['comic', 'pdf'].contains(book.kind)) return;
    final repository = PageBookmarkRepository(widget.store);
    final anchor = book.kind == 'pdf'
        ? _pdfKey.currentState?.currentPosition?.toJson()
        : _comicPosition.toJson();
    if (anchor == null) return;
    try {
      final old = await repository.atPage(book.id, anchor['page'] as int);
      if (!mounted || token != _readToken) return;
      final draft = await editReadingMarkDialog(
        context,
        kind: 'bookmark',
        label: old?.label ?? '',
        note: old?.note ?? '',
      );
      if (draft == null || !mounted || token != _readToken) return;
      await repository.save(
        bookId: book.id,
        kind: book.kind,
        anchor: anchor,
        label: draft.label,
        note: draft.note,
      );
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('页书签已保存')));
      }
    } catch (_) {
      if (mounted) setState(() => _error = '页书签保存失败，请等待页面载入后重试');
    }
  }

  Future<void> _pageBookmarks() async {
    final book = _book, token = _readToken;
    if (book == null || !['comic', 'pdf'].contains(book.kind)) return;
    final selected = await Navigator.push<PageBookmark>(
      context,
      MaterialPageRoute(
        builder: (context) => PageBookmarksPage(
          repository: PageBookmarkRepository(widget.store),
          bookId: book.id,
          onOpen: (mark) => Navigator.pop(context, mark),
        ),
      ),
    );
    if (selected == null || !mounted || token != _readToken) return;
    if (book.kind == 'pdf') {
      await _pdfKey.currentState?.goToAnchor(selected.pdfPosition);
    } else {
      await _persistPosition();
      if (!mounted || token != _readToken) return;
      setState(() {
        _comicPosition = selected.comicPosition;
        _comicRevision++;
        _visitSession = _newVisitSession();
      });
      _queuePositionSave();
    }
  }

  Future<void> _readingHistory() async {
    await _persistPosition();
    if (!mounted) return;
    final selected = await Navigator.push<ReadingVisit>(
      context,
      MaterialPageRoute(
        builder: (_) => ReadingHistoryPage(
          store: widget.store,
          bookId: _book?.id,
          onOpen: (row) => Navigator.pop(context, row),
        ),
      ),
    );
    if (selected == null || !mounted) return;
    final navigationToken = _readToken;
    try {
      final entry = await _shelfRepository.byId(selected.bookId);
      if (!mounted || navigationToken != _readToken) return;
      final historicalCandidate =
          entry?.book.kind == 'text' && selected.chapterOrdinal != null
          ? await widget.store.chapterByOrdinal(
              selected.bookId,
              selected.chapterOrdinal!,
            )
          : null;
      final historicalChapter =
          historicalCandidate != null &&
              historicalCandidate.start <= selected.position &&
              (historicalCandidate.end > selected.position ||
                  (historicalCandidate.start == selected.position &&
                      historicalCandidate.end == selected.position))
          ? historicalCandidate
          : null;
      if (!mounted || navigationToken != _readToken) return;
      final imageAtEnd =
          entry != null &&
          entry.book.path.toLowerCase().endsWith('.epub') &&
          selected.position == entry.book.units &&
          historicalChapter?.start == selected.position &&
          historicalChapter?.end == selected.position;
      if (entry == null ||
          entry.trashed ||
          !['text', 'comic', 'pdf'].contains(entry.book.kind) ||
          selected.position < 0 ||
          (selected.position >=
                  (entry.book.kind == 'pdf'
                      ? (await widget.store.pdfIndexState(entry.book.id))
                                ?.pages ??
                            0
                      : entry.book.units) &&
              !imageAtEnd)) {
        setState(() => _error = '历史位置与当前书籍不匹配，未跳转');
        return;
      }
      if (_book?.id == entry.book.id && entry.book.kind == 'text') {
        await _loadAt(selected.position, chapter: historicalChapter);
      } else {
        await _open(
          entry.book,
          initialPosition: selected.position,
          initialChapterOrdinal: selected.chapterOrdinal,
        );
      }
    } catch (_) {
      if (mounted) setState(() => _error = '历史位置打开失败，请重试');
    }
  }

  Future<void> _progressJump() async {
    final book = _book;
    if (book == null || book.kind != 'text' || book.units == 0 || _loading) {
      return;
    }
    final token = _readToken;
    await _persistPosition();
    if (!mounted) return;
    final offset = await showReadingProgressDialog(
      context,
      position: _position,
      units: book.units,
    );
    if (offset == null ||
        !mounted ||
        _book?.id != book.id ||
        token != _readToken) {
      return;
    }
    try {
      final window = await widget.store.windowAt(book.id, offset);
      var aligned = window.start;
      for (final cluster in window.text.characters) {
        if (aligned + cluster.length > offset) break;
        aligned += cluster.length;
      }
      if (mounted && _book?.id == book.id && token == _readToken) {
        await _loadAt(aligned);
      }
    } catch (_) {
      if (mounted) setState(() => _error = '进度跳转失败，原文和已读范围保留');
    }
  }

  Future<void> _jumpQuote(SourceSelection source) async {
    final back = _captureReturnPoint();
    if (back == null || back.book.id != source.bookId) return;
    final token = ++_readToken;
    _clearNavigationHighlight();
    try {
      if (!await _returnSourceMatches(back, token)) return;
      // Never silently jump to a quote that no longer matches the source.
      final canonical = await widget.store.selection(
        source.bookId,
        source.start,
        source.end,
      );
      if (canonical.text != source.text) {
        throw StateError('引用与原文不匹配，未执行回跳');
      }
      if (canonical.displayText.trim().isEmpty) {
        throw StateError('此引用已被本书过滤规则全部隐藏；可在过滤库停用规则后查看');
      }
      if (mounted && _book?.id == source.bookId && token == _readToken) {
        _rangeAnchor = null;
        if (_book?.kind == 'pdf') {
          final moved = await _pdfKey.currentState?.goToSource(
            canonical,
            permitted: () =>
                mounted && token == _readToken && _book?.id == source.bookId,
          );
          if (moved == true && await _returnSourceMatches(back, token)) {
            _rememberReturn(back);
            setState(() => _highlight = canonical);
            _flashNavigationHighlight(canonical, token);
          }
        } else {
          final moved = await _loadAt(
            source.start,
            quote: canonical,
            expectedToken: token,
            sourceGuard: back,
          );
          if (moved && _readToken == token + 1) _rememberReturn(back);
        }
      }
    } catch (error) {
      if (mounted && _book?.id == source.bookId && token == _readToken) {
        setState(() => _error = error.toString());
      }
    }
  }

  Future<void> _changeChapter(ChapterEntry chapter) async {
    await _loadAt(chapter.start, chapter: chapter);
  }

  _ReaderReturnPoint? _captureReturnPoint() {
    final book = _book, version = _bookVersion;
    if (book == null || version == null || _loading) return null;
    if (book.kind == 'text' && _chapter == null) return null;
    final pdf = book.kind == 'pdf'
        ? _pdfKey.currentState?.currentPosition
        : null;
    if (book.kind == 'pdf' && pdf == null) return null;
    return _ReaderReturnPoint(
      book,
      version,
      _position,
      _chapter,
      _visualPosition,
      pdf,
    );
  }

  Future<bool> _returnSourceMatches(_ReaderReturnPoint point, int token) async {
    final row = await _shelfRepository.byId(point.book.id);
    if (!mounted ||
        token != _readToken ||
        _book?.id != point.book.id ||
        row == null ||
        row.trashed ||
        row.book.path != point.book.path ||
        row.book.kind != point.book.kind) {
      return false;
    }
    final version = await widget.store.bookVersion(point.book.id);
    if (!mounted || token != _readToken) return false;
    final removed = await widget.store.sourceRemoved(point.book.id);
    return mounted &&
        token == _readToken &&
        _book?.id == point.book.id &&
        _book?.path == point.book.path &&
        _book?.kind == point.book.kind &&
        !removed &&
        version.familyId == point.version.familyId &&
        version.revision == point.version.revision &&
        version.created == point.version.created &&
        version.parentBookId == point.version.parentBookId;
  }

  void _rememberReturn(_ReaderReturnPoint point) {
    if (_navigationReturns.length == 20) _navigationReturns.removeAt(0);
    setState(() => _navigationReturns.add(point));
  }

  Future<void> _jumpTextPosition(int offset, {ChapterEntry? chapter}) async {
    final back = _captureReturnPoint(), token = _readToken;
    if (back == null || !await _returnSourceMatches(back, token)) return;
    if (chapter != null) {
      final current = await widget.store.chapterByOrdinal(
        back.book.id,
        chapter.ordinal,
      );
      if (!mounted || token != _readToken) return;
      if (current == null ||
          current.start != chapter.start ||
          current.end != chapter.end ||
          current.path != chapter.path) {
        setState(() => _error = '原目录已改变，未执行旧目录跳转');
        return;
      }
    }
    final moved = await _loadAt(
      offset,
      chapter: chapter,
      expectedToken: token,
      sourceGuard: back,
    );
    if (moved && _readToken == token + 1) _rememberReturn(back);
  }

  void _clearNavigationHighlight() {
    _navigationHighlightTimer?.cancel();
    _navigationHighlightTimer = null;
    if (identical(_highlight, _navigationHighlight) &&
        _navigationHighlight != null) {
      _highlight = null;
    }
    _navigationHighlight = null;
  }

  void _flashNavigationHighlight(SourceSelection source, int token) {
    _navigationHighlightTimer?.cancel();
    _navigationHighlight = source;
    _navigationHighlightTimer = Timer(const Duration(seconds: 3), () {
      if (!mounted ||
          token != _readToken ||
          _book?.id != source.bookId ||
          !identical(_navigationHighlight, source)) {
        return;
      }
      setState(() => _clearNavigationHighlight());
    });
  }

  Future<void> _openEpubLink(EpubLinkSpan span) async {
    final book = _book, revision = _readerRevision;
    if (book == null) return;
    try {
      final link = await widget.store.loadEpubLink(book.id, span);
      if (!mounted || _book?.id != book.id || revision != _readerRevision) {
        return;
      }
      if (link == null) throw StateError('书内链接已更新，请重新打开本章');
      await _jumpEpubTarget(link.target);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    }
  }

  Future<void> _jumpEpubTarget(EpubTarget target) async {
    final book = _book, revision = _readerRevision, source = _chapter;
    final back = _captureReturnPoint(), token = _readToken;
    if (book == null || source == null) return;
    try {
      final offset = await widget.store.resolveEpubTarget(book.id, target);
      final auxiliary =
          offset == null &&
          await widget.store.resolveEpubTarget(
                book.id,
                EpubTarget(target.document),
              ) ==
              null;
      final rules = auxiliary
          ? (await widget.store.filterPolicy(book.id)).rules
          : null;
      final chapter = offset == null
          ? null
          : await widget.store.epubChapterAt(book.id, target, offset);
      if (!mounted || _book?.id != book.id || revision != _readerRevision) {
        return;
      }
      if (auxiliary) {
        await Navigator.push<void>(
          context,
          MaterialPageRoute(
            builder: (_) => EpubNotePage(
              path: book.path,
              target: target,
              rules: rules!,
              options: _reading,
              fontSize: _fontSize,
            ),
          ),
        );
        return;
      }
      if (offset == null || chapter == null) {
        throw StateError('未找到该书内位置，已保留当前阅读位置');
      }
      if (back == null || !await _returnSourceMatches(back, token)) return;
      final moved = await _loadAt(
        offset,
        chapter: chapter,
        expectedToken: token,
        sourceGuard: back,
      );
      if (moved && _readToken == token + 1) _rememberReturn(back);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    }
  }

  Future<void> _returnNavigation() async {
    if (_navigationReturns.isEmpty || _loading) return;
    final back = _navigationReturns.last, token = ++_readToken;
    setState(() => _clearNavigationHighlight());
    try {
      if (!await _returnSourceMatches(back, token)) {
        if (mounted && token == _readToken) {
          setState(() {
            _navigationReturns.clear();
            _error = '原文版本已改变，返回位置已失效';
          });
        }
        return;
      }
      var moved = false;
      var finishedToken = token;
      if (back.pdf != null) {
        moved =
            await _pdfKey.currentState?.goToAnchor(
              back.pdf!,
              permitted: () =>
                  mounted && token == _readToken && _book?.id == back.book.id,
            ) ??
            false;
      } else {
        final old = back.chapter!;
        final chapter = await widget.store.chapterByOrdinal(
          back.book.id,
          old.ordinal,
        );
        if (!mounted || token != _readToken) return;
        if (chapter == null ||
            chapter.start != old.start ||
            chapter.end != old.end ||
            chapter.path != old.path ||
            back.offset < chapter.start ||
            back.offset > chapter.end) {
          setState(() {
            _navigationReturns.clear();
            _error = '原目录已改变，返回位置已失效';
          });
          return;
        }
        if (back.visual != null) {
          final owner = await widget.store.epubChapterAt(
            back.book.id,
            EpubTarget(back.visual!.document),
            back.offset,
          );
          if (!mounted || token != _readToken) return;
          if (owner?.ordinal != chapter.ordinal) {
            setState(() {
              _navigationReturns.clear();
              _error = '原图片所属章节已改变，返回位置已失效';
            });
            return;
          }
        }
        moved = await _loadAt(
          back.offset,
          chapter: chapter,
          visual: back.visual,
          expectedToken: token,
          sourceGuard: back,
        );
        finishedToken++;
      }
      if (moved &&
          _readToken == finishedToken &&
          await _returnSourceMatches(back, finishedToken) &&
          _navigationReturns.isNotEmpty &&
          identical(_navigationReturns.last, back)) {
        setState(() => _navigationReturns.removeLast());
      }
    } catch (error) {
      if (mounted && token == _readToken) setState(() => _error = '$error');
    }
  }

  Future<void> _explain({
    AiExplanation? previous,
    bool currentScreen = false,
    SourceSelection? sourceOverride,
    String recallQuery = '',
    bool recalling = false,
    SourceRange? automatic,
  }) async {
    final automaticToken = _readToken, automaticVisible = _visible;
    final automaticEpoch = _autoViewportEpoch;
    bool canAutoDispatch() =>
        mounted &&
        _autoPermission &&
        _readingIdle &&
        automaticEpoch == _autoViewportEpoch &&
        automaticToken == _readToken &&
        identical(automaticVisible, _visible);
    if (automatic != null && !canAutoDispatch()) return;
    SourceSelection? selected =
        previous?.source ?? sourceOverride ?? _selection;
    if (currentScreen) {
      final book = _book;
      final ranges = _visible;
      if (book == null || ranges.isEmpty) {
        setState(() => _error = '当前屏幕没有完整可见的文字，请滚动到正文后再解释。');
        return;
      }
      final token = _readToken;
      // Keep one contiguous screen. Ordinary mode may finish only its final
      // sentence below; strict mode retains these exact visible coordinates.
      final range = ranges.first;
      try {
        selected = await widget.store.selection(
          book.id,
          range.start,
          range.end,
        );
      } catch (_) {
        if (mounted) setState(() => _error = '当前可见文字读取失败，请重试');
        return;
      }
      if (!mounted || token != _readToken || !identical(ranges, _visible)) {
        return;
      }
    }
    if (selected == null) {
      setState(() => _error = '先在正文拖动或长按选文，再点击解释。');
      return;
    }
    final bookId = selected.bookId;
    try {
      if (_ai.busy || _ideaSession.busy) {
        throw StateError('请等待当前 AI 任务完成，或先停止生成');
      }
      var settings = await _aiRepository.settings(bookId);
      if (recalling) {
        settings = settings.copyWith(
          intents: [...settings.intents.where((v) => v != '回顾前文'), '回顾前文'],
        );
      }
      if (!mounted || _book?.id != bookId) return;
      final triggerSource = selected;
      if (previous == null && (currentScreen || automatic != null)) {
        selected = await completeVisibleSentence(
          widget.store,
          selected,
          strict: settings.strict,
        );
        if (!mounted || _book?.id != bookId) return;
      }
      await _ai.checkScope(selected, settings);
      if (automatic != null && !canAutoDispatch()) return;
      if (automatic != null) {
        final novel = await _aiRepository.unexplainedUnits(
          bookId,
          triggerSource.start,
          triggerSource.end,
        );
        if (!canAutoDispatch()) return;
        if (novel <= 0 ||
            novel * 100 <
                (triggerSource.end - triggerSource.start) *
                    _experience.newContent) {
          return;
        }
      }
      setState(() {
        _showLive = true;
        _followOutput = true;
        _error = null;
      });
      await _ai.explain(
        selected,
        settings,
        parentId: previous?.id,
        recallQuery: recallQuery,
        canDispatch: automatic == null ? null : canAutoDispatch,
      );
      final completed = _ai.current;
      if (_book?.id == bookId &&
          completed != null &&
          ['complete', 'limited'].contains(completed.status) &&
          !completed.wholeBookChat &&
          completed.replyTo == null &&
          completed.question.isEmpty &&
          sameSource(completed.source, selected)) {
        _autoTracker.noteExplained(SourceRange(selected.start, selected.end));
      }
      if (automatic != null && _ai.current?.status == 'failed') {
        _pauseAuto();
      }
    } catch (error) {
      if (automatic != null) _pauseAuto();
      if (mounted) {
        setState(
          () => _error = error is StateError || error is FormatException
              ? error.toString()
              : '解释未能完成，请检查 API 设置或稍后重试',
        );
      }
    }
  }

  Future<void> _apiPool() => Navigator.push<void>(
    context,
    MaterialPageRoute(
      builder: (_) => ApiPoolPage(
        repository: _aiRepository,
        vault: _vault,
        requestFactory: widget.requestFactory,
        coordinator: _aiCoordinator,
      ),
    ),
  );

  Future<void> _ideaOpen(Idea idea, {bool discuss = false}) async {
    if (_book?.id != idea.bookId) {
      final rows = await widget.store
          .customSelect('SELECT * FROM books WHERE id=${idea.bookId}')
          .get();
      if (rows.isEmpty || !mounted) return;
      final r = rows.single;
      await _open(
        BookEntry(
          r.read<int>('id'),
          r.read<String>('title'),
          r.read<String>('path'),
          r.read<int>('units'),
          r.read<int>('blocks'),
          r.read<String>('state'),
          r.read<String>('kind'),
        ),
      );
    }
    if (!mounted) return;
    await Navigator.push<void>(
      context,
      MaterialPageRoute(
        builder: (_) => IdeaHistoryPage(
          repository: _ideas,
          session: _ideaSession,
          bookId: idea.bookId,
          idea: idea,
          discussOnOpen: discuss,
          onSource: _ideaSource,
        ),
      ),
    );
  }

  Future<void> _ideaSource(SourceSelection source) async {
    final revision = _scopeRevision();
    final settings = await _aiRepository.settings(source.bookId);
    if (_book?.id == source.bookId) {
      await _ai.checkScope(source, settings);
    } else {
      await checkDetachedIdeaSource(widget.store, source, settings);
    }
    final canonical = await widget.store.selection(
      source.bookId,
      source.start,
      source.end,
    );
    final entry = await _shelfRepository.byId(source.bookId);
    if (entry == null || entry.trashed || canonical.text != source.text) {
      throw StateError('出处已不存在、在回收站中或与原文不匹配');
    }
    if (!mounted) return;
    if (revision != _scopeRevision()) {
      throw StateError('阅读范围已变化，请重新打开出处');
    }
    Navigator.of(context).popUntil((route) => route.isFirst);
    if (_book?.id != source.bookId) await _open(entry.book);
    if (mounted) await _jumpQuote(canonical);
  }

  Future<void> _ideaCompose({
    AiExplanation? origin,
    String excerpt = '',
  }) async {
    final book = _book;
    if (book == null || origin != null && origin.source.bookId != book.id) {
      return;
    }
    if (excerpt.length > 8000) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('解释超过 8000 字符，请选取其中一段后使用“欸☝️🤓”')),
      );
      return;
    }
    final initial = <IdeaAttachment>[];
    final selected = origin == null ? _selection : null;
    final token = _readToken;
    if (selected != null &&
        selected.bookId == book.id &&
        selected.end > selected.start) {
      if (selected.displayText.length > 8000) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('当前选文超过 8000 字符，请缩小选区，或先取消选文再记点子。')),
        );
        return;
      }
      try {
        final source = await widget.store.selection(
          book.id,
          selected.start,
          selected.end,
        );
        final policy = await widget.store.filterPolicy(book.id);
        if (!mounted || _book?.id != book.id || token != _readToken) return;
        initial.add(
          IdeaAttachment.original(source, filterVersion: policy.version),
        );
      } catch (_) {
        if (mounted) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(const SnackBar(content: Text('当前选文无法作为上下文，请重新选择。')));
        }
        return;
      }
    }
    if (!mounted || _book?.id != book.id || token != _readToken) return;
    final result = await Navigator.push<IdeaComposeResult>(
      context,
      MaterialPageRoute(
        builder: (_) => IdeaComposePage(
          repository: _ideas,
          bookId: book.id,
          bookTitle: book.title,
          explanationId: origin?.id,
          excerpt: excerpt,
          onLibrary: () => _ideaLibrary(allowNew: false),
          initialAttachments: List.unmodifiable(initial),
          onSource: _ideaSource,
          contextAccess: IdeaAttachmentAccess(
            _aiRepository,
            checkSource: _ai.checkScope,
            scopeRevision: _scopeRevision,
          ),
        ),
      ),
    );
    if (mounted && result != null) {
      await _ideaOpen(result.idea, discuss: result.discuss);
    }
  }

  ValueChanged<String> _ideaFromExplanation(AiExplanation origin) =>
      (text) => unawaited(_ideaCompose(origin: origin, excerpt: text));

  Future<void> _ideaLibrary({bool allBooks = false, bool allowNew = true}) =>
      Navigator.push<void>(
        context,
        MaterialPageRoute(
          builder: (_) => IdeaLibraryPage(
            repository: _ideas,
            session: _ideaSession,
            bookId: allBooks ? null : _book?.id,
            bookTitle: allBooks ? null : _book?.title,
            onNew: !allowNew || allBooks || _book == null
                ? null
                : () => _ideaCompose(),
            onOpen: _ideaOpen,
            onSource: _ideaSource,
          ),
        ),
      );

  Future<void> _companionSettings() async {
    final bookId = _book?.id;
    if (bookId == null || !_textAi || _loading) return;
    await Navigator.push<void>(
      context,
      MaterialPageRoute(
        builder: (_) =>
            CompanionSettingsPage(repository: _aiRepository, bookId: bookId),
      ),
    );
    if (mounted && _book?.id == bookId) {
      final token = _readToken;
      final position = _position, chapter = _chapter, visual = _visualPosition;
      try {
        final reading = await _shelfRepository.reading(bookId);
        final state = await widget.store.readingState(bookId);
        await LocalFontSession.shared.ensure(widget.store, reading.font);
        if (!mounted || _book?.id != bookId || token != _readToken) return;
        final layoutChanged =
            _fontSize != state.fontSize ||
            jsonEncode(_reading.toJson()) != jsonEncode(reading.toJson());
        setState(() {
          _reading = reading;
          _fontSize = state.fontSize;
          _selection = null;
          _visible = const [];
          _scopeEpoch++;
        });
        if (layoutChanged && _book?.kind == 'text' && _window != null) {
          await _loadAt(
            position,
            chapter: chapter,
            visual: visual,
            newVisit: false,
          );
        }
      } catch (error) {
        if (mounted && _book?.id == bookId) {
          setState(() => _error = '模板排版未能加载：$error');
        }
      }
    }
  }

  Future<bool> _canDisplayExplanation(AiExplanation value) async {
    try {
      if (_book?.id != value.source.bookId) {
        return false;
      }
      final revision = _scopeRevision();
      final settings = await _aiRepository.settings(value.source.bookId);
      await _aiRepository.validateFilteredHistory(value);
      if (settings.strict) {
        if (!value.settings.strict ||
            !await _scopeAllowed(value.source, settings)) {
          return false;
        }
        for (final reference in await _aiRepository.provenanceFor(value)) {
          if (!await _scopeAllowed(reference, settings)) {
            return false;
          }
        }
      }
      return mounted && revision == _scopeRevision();
    } catch (_) {
      return false;
    }
  }

  ValueNotifier<Record>? _openSettingsState;
  Record get _settingsSnapshot => (
    _book?.id,
    _book?.title,
    _book?.kind,
    _textAi,
    _loading,
    _window != null,
    _busy || _libraryBusy,
  );

  Future<void> _settingsIndex() async {
    if (_openSettingsState != null) return;
    final changes = ValueNotifier(_settingsSnapshot);
    _openSettingsState = changes;
    final route = MaterialPageRoute<void>(
      builder: (_) => ListenableBuilder(
        listenable: changes,
        builder: (_, _) => _settingsContents(),
      ),
    );
    try {
      await Navigator.of(context).push(route);
      await route.completed;
    } finally {
      _openSettingsState = null;
      changes.dispose();
    }
  }

  Widget _settingsContents() => SettingsIndexPage(
    bookTitle: _book?.title,
    groups: [
      if (_book != null)
        SettingsGroup('本书阅读', Icons.auto_stories_outlined, [
          if (_book!.kind == 'text')
            SettingsItem(
              '阅读排版',
              '字体、配色、段落与页边距',
              _window == null || _loading ? null : _readingPreferences,
            ),
          if (_book!.kind == 'pdf')
            SettingsItem(
              'PDF 阅读设置',
              '连续滚动、单页翻页与页面缩放',
              _loading ? null : _pdfSettings,
            ),
          if (_book!.kind == 'comic')
            SettingsItem(
              '漫画阅读设置',
              '单双页、图片顺序与阅读方向',
              _loading ? null : _comicSettings,
            ),
          SettingsItem(
            _book!.kind == 'text'
                ? '翻页与工具栏'
                : _textAi
                ? '工具栏与伴读面板'
                : '阅读栏与工具栏',
            _book!.kind == 'text'
                ? (_textAi ? '翻页方式、工具栏位置与自动伴读' : '翻页方式与工具栏位置')
                : _textAi
                ? '面板位置、工具栏与自动解释'
                : '收起阅读栏，调整悬浮工具栏的位置',
            _loading ? null : _interactionSettings,
          ),
          if (_textAi)
            SettingsItem(
              '解读与防剧透',
              '选择可引用的原文、回答语气与模型接口',
              _loading ? null : _companionSettings,
            ),
        ]),
      SettingsGroup('外观与操作', Icons.tune_outlined, [
        if (Theme.of(context).platform == TargetPlatform.windows)
          SettingsItem(
            '窗口透明度',
            '分别调整窗口背景与文字的透明度',
            () => showWindowAppearanceSettings(context),
          ),
        SettingsItem(
          '书架快捷键',
          '设置拖动书籍时切换摆放姿态的按键',
          _busy || _libraryBusy ? null : _shelfSettings,
        ),
      ]),
      SettingsGroup('接口与用量', Icons.hub_outlined, [
        SettingsItem('API 池', '添加模型接口、管理密钥和默认模型', _apiPool),
        SettingsItem('AI 用量', '查看请求记录、token 用量与费用估算', _usage),
      ]),
      SettingsGroup('书库数据', Icons.inventory_2_outlined, [
        SettingsItem('存储与备份', '查看空间占用、导出备份或恢复书库', _maintenance),
        SettingsItem('回收站', '查看、恢复或彻底删除移出的书', _recycleBin),
      ]),
    ],
  );

  Future<void> _shelfSettings() async {
    if (_busy || _libraryBusy) return;
    try {
      final preferences = ShelfShortcutPreferences(_shelfRepository.root);
      final initial = await preferences.load();
      if (!mounted) return;
      final changed = await showShelfShortcutSettingsDialog(
        context,
        initial: initial,
        preferences: preferences,
      );
      if (changed != null && mounted) {
        await _shelfKey.currentState?.reloadShortcuts();
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('快捷键设置未能读取，请稍后重试。')));
      }
    }
  }

  Future<void> _maintenance() async {
    if (_busy ||
        _libraryBusy ||
        _ai.busy ||
        _ideaSession.busy ||
        _analysis.busy ||
        _analysis.preparing ||
        _reports.busy ||
        _reports.preparing ||
        _chapterAssistBusy) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('请先完成或停止导入、AI 任务，再打开存储与备份')));
      return;
    }
    _positionTimer?.cancel();
    await _persistPosition();
    if (!mounted) return;
    await Navigator.push<void>(
      context,
      MaterialPageRoute(
        builder: (_) => LibraryMaintenancePage(
          vault: _vault,
          store: widget.store,
          root: widget.library.parent,
          container: widget.container ?? widget.library.parent,
        ),
      ),
    );
  }

  bool _canManage() {
    if (_libraryBusy || !_canContinueLibraryActivity()) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('请先完成或停止导入、AI 任务，再管理书籍')));
      }
      return false;
    }
    return true;
  }

  bool _canContinueLibraryActivity() =>
      mounted &&
      _foreground &&
      !(_busy ||
          _ai.busy ||
          _ideaSession.busy ||
          _analysis.busy ||
          _analysis.preparing ||
          _reports.busy ||
          _reports.preparing ||
          _chapterAssistBusy ||
          _job != null);

  void _libraryActivity(bool value) {
    if (mounted) setState(() => _libraryBusy = value);
  }

  Future<void> _recycleBin() async {
    if (!_canManage()) return;
    await Navigator.push<void>(
      context,
      MaterialPageRoute(
        builder: (_) => Scaffold(
          appBar: AppBar(title: const Text('回收站')),
          body: ShelfView(
            repository: _shelfRepository,
            onOpen: (_) async {},
            canMutate: _canManage,
            canContinueMutating: _canContinueLibraryActivity,
            trash: true,
            onBusy: _libraryActivity,
          ),
        ),
      ),
    );
    if (mounted) await _refresh();
  }

  Future<void> _readingPreferences() async {
    final book = _book;
    if (book == null || book.kind != 'text' || _window == null || _loading) {
      return;
    }
    await _persistPosition();
    if (!mounted) return;
    final result = await Navigator.push<ReadingOptions>(
      context,
      MaterialPageRoute(
        builder: (_) => ReadingPreferencesPage(
          initial: _reading,
          fontSize: _fontSize,
          store: widget.store,
        ),
      ),
    );
    if (result == null || !mounted || _book?.id != book.id) return;
    try {
      await _shelfRepository.saveReading(book.id, result);
      if (mounted) {
        setState(() {
          _reading = result;
          _selection = null;
          _visible = const [];
          _scopeEpoch++;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _error = '排版保存失败，请重试');
    }
  }

  Future<void> _usage() => Navigator.push<void>(
    context,
    MaterialPageRoute(
      builder: (_) => AiUsagePage(store: widget.store, bookId: _book?.id),
    ),
  );

  Future<void> _analysisPage() async {
    final book = _book;
    if (book == null || !_textAi) return;
    await Navigator.push<void>(
      context,
      MaterialPageRoute(
        builder: (pageContext) => AnalysisPage(
          controller: _analysis,
          bookId: book.id,
          onResults: (job) => Navigator.push<void>(
            pageContext,
            MaterialPageRoute(
              builder: (resultsContext) => AnalysisResultsPage(
                controller: _analysis,
                job: job,
                scopeChanges: _scopeSignal,
                canDisplay: (source) async {
                  final settings = await _aiRepository.settings(book.id);
                  return !settings.strict ||
                      await _scopeAllowed(source, settings);
                },
                onSource: (source) {
                  Navigator.pop(resultsContext);
                  Navigator.pop(pageContext);
                  unawaited(_jumpQuote(source));
                },
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _reportsPage() async {
    final book = _book;
    if (book == null || !_textAi) return;
    await Navigator.push<void>(
      context,
      MaterialPageRoute(
        builder: (_) => ReportsPage(
          controller: _reports,
          bookId: book.id,
          scopeChanges: _scopeSignal,
          onSource: (source) {
            Navigator.of(context).popUntil((route) => route.isFirst);
            unawaited(_jumpQuote(source));
          },
        ),
      ),
    );
  }

  Future<void> _bookChat() async {
    final book = _book;
    if (book == null || !_textAi) return;
    await Navigator.push<void>(
      context,
      MaterialPageRoute(
        builder: (_) => BookChatPage(
          bookId: book.id,
          repository: _aiRepository,
          session: _ai,
          source: () async {
            if (_book?.id != book.id || _visible.isEmpty) {
              throw StateError('请先回到正文，显示一段文字后再开始聊天');
            }
            final range = _visible.first;
            return widget.store.selection(book.id, range.start, range.end);
          },
          canDisplay: _canDisplayExplanation,
          scopeChanges: _scopeSignal,
          onDiscuss: _discuss,
          onIdea: (origin, text) => _ideaCompose(origin: origin, excerpt: text),
          onSource: (source) {
            Navigator.pop(context);
            unawaited(_jumpQuote(source));
          },
        ),
      ),
    );
  }

  Future<void> _history() => Navigator.push<void>(
    context,
    MaterialPageRoute(
      builder: (_) => ExplanationHistoryPage(
        scopeKey: _scopeRevision(),
        canDisplay: _canDisplayExplanation,
        scopeChanges: _scopeSignal,
        repository: _aiRepository,
        bookId: _book!.id,
        wholeBookChat: false,
        onRegenerate: (previous) => _explain(previous: previous),
        onDiscuss: _discuss,
        onIdea: (origin, text) => _ideaCompose(origin: origin, excerpt: text),
        onSource: (source) {
          Navigator.pop(context);
          unawaited(_jumpQuote(source));
        },
      ),
    ),
  );

  Future<void> _discuss(AiExplanation value) => Navigator.push<void>(
    context,
    MaterialPageRoute(
      builder: (_) => CompanionTopicPage(
        scopeKey: _scopeRevision(),
        canDisplay: _canDisplayExplanation,
        scopeChanges: _scopeSignal,
        repository: _aiRepository,
        session: _ai,
        initial: value,
        onIdea: (origin, text) => _ideaCompose(origin: origin, excerpt: text),
        onSource: (source) {
          Navigator.pop(context);
          unawaited(_jumpQuote(source));
        },
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    // The index is a separate route. Refresh its controls when an import or
    // book load finishes behind it, without rebuilding for reading progress.
    final changes = _openSettingsState;
    if (changes != null && changes.value != _settingsSnapshot) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && identical(changes, _openSettingsState)) {
          changes.value = _settingsSnapshot;
        }
      });
    }
    final palette = _palette;
    _syncSystemUi();
    return Theme(
      data: palette.theme,
      child: ReadingCanvasBackground(
        child: _shelfRailVisible
            ? Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  LibraryRail(
                    onIdeas: () => _ideaLibrary(allBooks: true),
                    onHistory: _readingHistory,
                    onSettings: _settingsIndex,
                  ),
                  Expanded(child: _buildScaffold()),
                ],
              )
            : _book == null
            ? _buildScaffold()
            : CallbackShortcuts(
                bindings: {
                  const SingleActivator(
                    LogicalKeyboardKey.arrowLeft,
                    alt: true,
                  ): () =>
                      unawaited(_returnToShelf()),
                },
                child: Focus(
                  autofocus: true,
                  skipTraversal: true,
                  child: _buildScaffold(),
                ),
              ),
      ),
    );
  }

  double get _navigationWidth =>
      MediaQuery.sizeOf(context).width /
      math.max(1.0, MediaQuery.textScalerOf(context).scale(16) / 16);

  bool get _shelfRailVisible =>
      _book == null &&
      _navigationWidth >= 1080 &&
      MediaQuery.sizeOf(context).height >= 450;

  Future<void> _returnToShelf() async {
    if (_book == null || _returningToShelf || !_routeVisible) return;
    _returningToShelf = true;
    final navigation = ++_bookNavigation;
    ++_readToken;
    _pauseAuto();
    _job?.cancel();
    _positionTimer?.cancel();
    try {
      await _persistPosition();
      if (!mounted || navigation != _bookNavigation) return;
      _clearNavigationHighlight();
      setState(() {
        _book = null;
        _bookVersion = null;
        _navigationReturns.clear();
        _window = null;
        _selection = null;
        _rangeAnchor = null;
        _visible = const [];
        _loading = false;
        _visitSession = '';
      });
    } finally {
      _returningToShelf = false;
    }
  }

  List<Widget> _libraryActions() => [
    if (!_shelfRailVisible && _navigationWidth >= 620)
      IconButton(
        tooltip: '设置',
        onPressed: _settingsIndex,
        icon: const Icon(Icons.settings_outlined),
      ),
    if (_shelfRailVisible)
      IconButton(
        tooltip: '导入图片文件夹',
        icon: const Icon(Icons.create_new_folder_outlined),
        onPressed: _busy || _libraryBusy ? null : _importFolder,
      )
    else
      PopupMenuButton<String>(
        tooltip: '更多',
        onSelected: (value) => switch (value) {
          'settings' => _settingsIndex(),
          'analysis' => _analysisPage(),
          'bookChat' => _bookChat(),
          'reports' => _reportsPage(),
          'comicFolder' => _importFolder(),
          'search' => _textSearch(),
          'chapterRules' => _chapterRules(),
          'chapterEdit' => _editChapters(),
          'filters' => _textFilters(),
          'marks' => _readingMarks(),
          'pageBookmarks' => _pageBookmarks(),
          'addPageBookmark' => _addPageBookmark(),
          'bookmark' => _addReadingMark('bookmark'),
          'readingHistory' => _readingHistory(),
          'progress' => _progressJump(),
          'sourceVersions' => _versionsPage(),
          'matchSource' => _matchSource(),
          _ => throw StateError('未知菜单项'),
        },
        itemBuilder: (_) => [
          if (_textAi) ...[
            const PopupMenuItem(value: 'search', child: Text('本书文本查找')),
            if (_book!.kind == 'text' && _book!.units > 0)
              const PopupMenuItem(value: 'progress', child: Text('跳转阅读进度')),
            const PopupMenuItem(value: 'bookmark', child: Text('添加书签')),
            const PopupMenuItem(value: 'marks', child: Text('书签、划线与笔记')),
          ],
          if (['pdf', 'comic'].contains(_book?.kind)) ...[
            const PopupMenuItem(value: 'addPageBookmark', child: Text('添加页书签')),
            const PopupMenuItem(value: 'pageBookmarks', child: Text('本书页书签')),
          ],
          if (_book != null) ...[
            const PopupMenuDivider(),
            const PopupMenuItem(value: 'sourceVersions', child: Text('原文版本')),
            if (_bookVersion?.isCurrent == false && _book!.kind == 'text')
              PopupMenuItem(
                value: 'matchSource',
                enabled: _selection != null && !_busy,
                child: const Text('核对选文在新版的位置'),
              ),
            if (_book!.kind == 'text' &&
                !_book!.path.toLowerCase().endsWith('.epub'))
              const PopupMenuItem(value: 'chapterRules', child: Text('本书章节规则')),
            if (_book!.kind == 'text')
              const PopupMenuItem(value: 'chapterEdit', child: Text('手动编辑目录')),
            if (_textAi)
              const PopupMenuItem(value: 'filters', child: Text('本书过滤库')),
          ],
          if (_textAi) ...[
            const PopupMenuDivider(),
            const PopupMenuItem(value: 'bookChat', child: Text('整书聊天')),
            const PopupMenuItem(value: 'reports', child: Text('深度拆书报告')),
            const PopupMenuItem(value: 'analysis', child: Text('本书小说解析')),
          ],
          if (_book != null) const PopupMenuDivider(),
          if (!_shelfRailVisible)
            const PopupMenuItem(value: 'readingHistory', child: Text('阅读历史')),
          const PopupMenuItem(value: 'comicFolder', child: Text('导入图片文件夹')),
          if (!_shelfRailVisible && _navigationWidth < 620)
            const PopupMenuItem(value: 'settings', child: Text('设置')),
        ],
      ),
    if (!_shelfRailVisible && _navigationWidth >= 520)
      TextButton.icon(
        key: const ValueKey('global-idea-library'),
        onPressed: () => _ideaLibrary(allBooks: true),
        icon: const Icon(Icons.lightbulb_outline),
        label: const Text('总灵感库'),
      )
    else if (!_shelfRailVisible)
      IconButton(
        key: const ValueKey('global-idea-library'),
        tooltip: '总灵感库',
        onPressed: () => _ideaLibrary(allBooks: true),
        icon: const Icon(Icons.lightbulb_outline),
      ),
    if (_navigationWidth < 440)
      IconButton.filled(
        tooltip: '导入书籍',
        icon: const Icon(Icons.add),
        onPressed: _busy || _libraryBusy ? null : _import,
      )
    else
      Padding(
        padding: EdgeInsets.only(right: _book == null ? 0 : 16),
        child: FilledButton.icon(
          onPressed: _busy || _libraryBusy ? null : _import,
          icon: const Icon(Icons.add),
          label: Text(_navigationWidth >= 520 ? '导入书籍' : '导入'),
        ),
      ),
  ];

  Widget _buildScaffold() => Scaffold(
    backgroundColor: _book?.kind == 'text'
        ? _palette.theme.colorScheme.surface
        : null,
    appBar: _book == null || _experience.chromeHidden
        ? null
        : AppBar(
            automaticallyImplyLeading: false,
            titleSpacing: 8,
            title: Align(
              alignment: Alignment.centerLeft,
              child: IconButton(
                key: const ValueKey('reader-back-to-library'),
                tooltip: '返回书架',
                onPressed: _returnToShelf,
                icon: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.arrow_back, size: 21),
                    if (_navigationWidth >= 380) ...[
                      const SizedBox(width: 8),
                      Text('返回书架', style: _palette.theme.textTheme.titleSmall),
                    ],
                  ],
                ),
              ),
            ),
            backgroundColor: _palette.chrome,
            systemOverlayStyle: _palette.systemStyle,
            actions: _libraryActions(),
          ),
    body: SafeArea(
      top: _book != null && _experience.chromeHidden,
      bottom: _book != null && _experience.chromeHidden,
      child: Column(
        children: [
          if (_busy) LinearProgressIndicator(value: _progress?.fraction),
          if (_busy && _importName != null)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  '正在处理 $_importIndex / $_importTotal · $_importName',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ),
          if (_busy)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      _folderProgress ??
                          (_progress == null
                              ? '正在复制原始文件…'
                              : '正在分块入库 · ${_progress!.blocks} 块 · ${(_progress!.fraction * 100).toStringAsFixed(0)}%'),
                    ),
                  ),
                  TextButton(onPressed: _cancelImport, child: const Text('暂停')),
                ],
              ),
            ),
          if (_error != null)
            MaterialBanner(
              content: Text(_error!),
              actions: [
                TextButton(
                  onPressed: () => setState(() => _error = null),
                  child: const Text('关闭'),
                ),
              ],
            ),
          if (_book != null && _analysisPrompts.contains(_book!.id))
            ImportAnalysisPrompt(
              key: ValueKey('import-analysis-${_book!.id}'),
              store: widget.store,
              book: _book!,
              onDismiss: () =>
                  setState(() => _analysisPrompts.remove(_book!.id)),
              onFullSetup: () => unawaited(_analysisPage()),
              onReportSetup: _textAi ? () => unawaited(_reportsPage()) : null,
            ),
          if (_book != null && _bookVersion != null && !_bookVersion!.isCurrent)
            MaterialBanner(
              content: Text(
                '正在阅读保留的旧原文 · 第 ${_bookVersion!.revision} 版。划线、解释与灵感仍属于这一版。',
              ),
              actions: [
                TextButton(
                  onPressed: _busy ? null : _versionsPage,
                  child: const Text('原文版本'),
                ),
              ],
            ),
          Expanded(child: _book == null ? _shelf() : _reader()),
        ],
      ),
    ),
  );

  RelationshipGraphController _relationshipGraph(BookEntry book) =>
      RelationshipGraphController(
        repository: _aiRepository,
        vault: _vault,
        coordinator: _aiCoordinator,
        source: _graphSource,
        bookId: book.id,
        readCeiling: () => _shelfRepository.graphReadCeiling(book),
        requestFactory: widget.requestFactory,
      );

  Widget _shelf() => ShelfFileDrop(
    enabled: !_busy && !_libraryBusy && (_foreground || Platform.isWindows),
    onPaths: (paths) => _import(droppedPaths: paths),
    child: ShelfView(
      key: _shelfKey,
      relationshipGraph: _relationshipGraph,
      headerActions: Wrap(
        alignment: WrapAlignment.end,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: _libraryActions(),
      ),
      repository: _shelfRepository,
      onOpen: _open,
      canMutate: _canManage,
      canContinueMutating: _canContinueLibraryActivity,
      onSample: (units) => _sample(units),
      onBusy: _libraryActivity,
    ),
  );

  Future<void> _comicSettings() async {
    final book = _book;
    if (book == null || book.kind != 'comic') return;
    final token = _readToken;
    final value = await showComicSettings(context, _comic);
    if (value == null || !mounted || token != _readToken) return;
    try {
      await _shelfRepository.saveComicReading(book.id, value);
      if (mounted && token == _readToken) {
        setState(() {
          _comic = value;
          _comicRevision++;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _error = '漫画设置保存失败');
    }
  }

  Future<void> _pdfSettings() async {
    final book = _book;
    if (book == null || book.kind != 'pdf') return;
    final token = _readToken;
    final value = await showPdfSettings(context, _pdfOptions);
    if (value == null || !mounted || token != _readToken) return;
    try {
      await _shelfRepository.savePdfReading(book.id, value);
      final same = _pdfOptions == value;
      if (mounted && token == _readToken) {
        setState(() => _pdfOptions = value);
        if (same) await _pdfKey.currentState?.resetFit();
      }
    } catch (_) {
      if (mounted) setState(() => _error = 'PDF 阅读设置保存失败');
    }
  }

  Widget _comicReader() {
    final book = _book!, token = _readToken, revision = _comicRevision;
    return ReaderWorkspace(
      value: _experience,
      toolbarColor: _palette.toolbar,
      dividerColor: _palette.divider,
      showPanel: false,
      // A floating toolbar has its own clearance below the comic page turns.
      reader: Column(
        children: [
          if (!_experience.chromeHidden)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
              child: Row(
                children: [
                  Expanded(
                    child: BookRunningTitle(title: book.title, location: '漫画'),
                  ),
                  IconButton(
                    tooltip: '漫画阅读设置',
                    onPressed: _loading ? null : _comicSettings,
                    icon: const Icon(Icons.tune),
                  ),
                  IconButton(
                    tooltip: '添加页书签',
                    onPressed: _loading ? null : _addPageBookmark,
                    icon: const Icon(Icons.bookmark_add_outlined),
                  ),
                ],
              ),
            ),
          Expanded(
            key: const ValueKey('comic-body-region'),
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : book.units <= 0
                ? const Center(child: Text('此漫画没有可阅读的图片'))
                : ComicSurface(
                    key: ValueKey('comic:${book.id}:$revision'),
                    store: widget.store,
                    book: book,
                    options: _comic,
                    position: _comicPosition,
                    onJump: (page) {
                      if (!mounted ||
                          token != _readToken ||
                          revision != _comicRevision) {
                        return;
                      }
                      setState(() {
                        _comicPosition = ComicPosition(page);
                        _comicRevision++;
                        _visitSession = _newVisitSession();
                      });
                      unawaited(_persistPosition());
                    },
                    onPosition: (position) {
                      if (!mounted ||
                          token != _readToken ||
                          revision != _comicRevision) {
                        return;
                      }
                      _comicPosition = position;
                      _positionTimer?.cancel();
                      _positionTimer = Timer(
                        const Duration(milliseconds: 500),
                        () => unawaited(_persistPosition()),
                      );
                    },
                  ),
          ),
          if (_experience.toolbarFloating) const SizedBox(height: 64),
        ],
      ),
      panel: const SizedBox.shrink(),
      toolbar: Row(
        children: [
          _chromeToggle(),
          Expanded(
            child: IdeaActionButton(
              key: const ValueKey('book-ideas'),
              onPressed: () => _ideaCompose(),
            ),
          ),
        ],
      ),
      toolbarKey: _toolbarKey,
      collapsedToolbar: _collapsedToolbar(comic: true),
      onChange: _workspaceChanged,
      onInteraction: (_) {},
      onSave: () => unawaited(_saveExperience()),
    );
  }

  Widget _readerActionHeading({
    required Widget title,
    required List<IconButton> actions,
  }) => LayoutBuilder(
    builder: (context, bounds) {
      final titleRoom = MediaQuery.textScalerOf(context).scale(96);
      final compact = bounds.maxWidth < actions.length * 40 + titleRoom;
      return Row(
        children: [
          Expanded(child: title),
          if (!compact)
            ...actions
          else
            PopupMenuButton<VoidCallback>(
              tooltip: '查看操作',
              onSelected: (action) => action(),
              itemBuilder: (_) => [
                for (final action in actions)
                  PopupMenuItem(
                    key: action.key,
                    enabled: action.onPressed != null,
                    value: action.onPressed,
                    child: Text(action.tooltip!),
                  ),
              ],
            ),
        ],
      );
    },
  );

  Widget _reader() => _book!.kind == 'comic'
      ? _comicReader()
      : Builder(
          builder: (context) {
            final bookId = _book!.id, revision = _readerRevision;
            final reader = Column(
              children: [
                if (!_experience.chromeHidden)
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 8,
                    ),
                    child: _readerActionHeading(
                      title: BookRunningTitle(
                        title: _book!.title,
                        location: _book!.kind == 'pdf'
                            ? 'PDF 文档'
                            : _chapter == null
                            ? '正文'
                            : '第 ${_chapter!.ordinal + 1} 节',
                      ),
                      actions: [
                        IconButton(
                          tooltip: '面板与自动伴读',
                          onPressed: _interactionSettings,
                          icon: const Icon(Icons.dashboard_customize_outlined),
                        ),
                        if (_book!.kind == 'text') ...[
                          IconButton(
                            tooltip: '阅读排版',
                            onPressed: _window == null || _loading
                                ? null
                                : _readingPreferences,
                            icon: const Icon(Icons.format_size),
                          ),
                          IconButton(
                            tooltip: '章节目录',
                            onPressed: _chapters,
                            icon: const Icon(Icons.toc),
                          ),
                          IconButton(
                            tooltip: '缩小字号',
                            onPressed: () => _fontChanged(-2),
                            icon: const Icon(Icons.text_decrease),
                          ),
                          IconButton(
                            tooltip: '增大字号',
                            onPressed: () => _fontChanged(2),
                            icon: const Icon(Icons.text_increase),
                          ),
                        ],
                        if (_book!.kind == 'pdf')
                          IconButton(
                            tooltip: 'PDF 阅读设置',
                            onPressed: _loading ? null : _pdfSettings,
                            icon: const Icon(Icons.tune),
                          ),
                        if (_book!.kind == 'pdf')
                          IconButton(
                            tooltip: '添加页书签',
                            onPressed: _loading ? null : _addPageBookmark,
                            icon: const Icon(Icons.bookmark_add_outlined),
                          ),
                      ],
                    ),
                  ),
                if (!_experience.chromeHidden) const Divider(height: 1),
                if (_navigationReturns.isNotEmpty)
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton.icon(
                      key: const ValueKey('return-reader-navigation'),
                      onPressed: () => unawaited(_returnNavigation()),
                      icon: const Icon(Icons.undo),
                      label: const Text('返回跳转前'),
                    ),
                  ),
                Expanded(
                  key: const ValueKey('reading-body-region'),
                  child: _book!.kind == 'pdf'
                      ? _loading
                            ? const Center(child: CircularProgressIndicator())
                            : PdfSurface(
                                key: _pdfKey,
                                path: _book!.path,
                                store: widget.store,
                                bookId: bookId,
                                initialPage: _pdfPage,
                                marksRevision: _quoteRevision,
                                navigationHighlight: _navigationHighlight,
                                initialPosition: _pdfAnchor,
                                options: _pdfOptions,
                                onAnchor: (value) {
                                  if (_book?.id != bookId ||
                                      _book?.kind != 'pdf') {
                                    return;
                                  }
                                  _pdfAnchor = value;
                                  _queuePositionSave();
                                },
                                active:
                                    _routeVisible &&
                                    _foreground &&
                                    !_interacting,
                                indexActive:
                                    Theme.of(context).platform !=
                                        TargetPlatform.android ||
                                    _foreground,
                                occlusions: _toolbarOcclusions,
                                onSelection: (source) {
                                  if (_book?.id == bookId &&
                                      _book?.kind == 'pdf') {
                                    setState(() => _selection = source);
                                  }
                                },
                                onVisible: (r) =>
                                    _visibleChanged(bookId, revision, r),
                                onRead: (r) => _markRead(bookId, revision, r),
                                onPosition: (value) {
                                  if (_book?.id == bookId &&
                                      _book?.kind == 'pdf') {
                                    _position = value;
                                  }
                                },
                                onPage: (value) =>
                                    _pdfPageChanged(bookId, value),
                                onJump: () {
                                  if (_book?.id != bookId ||
                                      _book?.kind != 'pdf') {
                                    return;
                                  }
                                  _positionTimer?.cancel();
                                  unawaited(_persistPosition());
                                  _visitSession = _newVisitSession();
                                },
                                onIndex: (value) => _pdfIndexed(bookId, value),
                                onError: (value) =>
                                    setState(() => _error = value),
                                onReadingActive: (active) {
                                  if (_readingIdle != active) {
                                    _autoViewportEpoch++;
                                  }
                                  _readingIdle = active;
                                  _updateAuto();
                                },
                              )
                      : _loading || _window == null
                      ? const Center(child: CircularProgressIndicator())
                      : _window!.blocks.isEmpty
                      ? const Center(child: Text('这本书没有可阅读的正文'))
                      : ContinuousReader(
                          key: ValueKey('${_book!.id}:$_readerRevision'),
                          store: widget.store,
                          bookId: _book!.id,
                          chapter: _chapter!,
                          firstOrdinal: _chapterFirst,
                          lastOrdinal: _chapterLast,
                          targetOrdinal: _targetOrdinal,
                          targetOffset: _position,
                          experience: _experience,
                          onCenterTap: _restoreChrome,
                          hasPreviousChapter: _previousChapter != null,
                          hasNextChapter: _nextChapter != null,
                          onChapterTurn: (direction) async {
                            if (_book?.id != bookId ||
                                _readerRevision != revision) {
                              return;
                            }
                            final chapter = direction > 0
                                ? _nextChapter
                                : _previousChapter;
                            if (chapter != null) {
                              await _changeChapter(chapter);
                            }
                          },
                          onPageTurn: () {
                            if (_book?.id == bookId &&
                                _readerRevision == revision) {
                              setState(() {
                                _selection = null;
                                _visible = const [];
                              });
                            }
                          },
                          targetVisual: _visualPosition,
                          onVisualPosition: (visual) {
                            if (_book?.id == bookId &&
                                _readerRevision == revision) {
                              _visualPosition = visual;
                              _queuePositionSave();
                            }
                          },
                          fontSize: _fontSize,
                          options: _reading,
                          layoutRevision: (
                            _experience.panelSide,
                            _experience.panelFraction,
                            _experience.panelExpanded,
                            _experience.chromeHidden,
                            _experience.toolbarFloating,
                            _experience.toolbarCollapsed,
                          ),
                          occlusions: _toolbarOcclusions,
                          onReadingActive: (active) {
                            if (_readingIdle != active) _autoViewportEpoch++;
                            _readingIdle = active;
                            _updateAuto();
                          },
                          highlight: _highlight,
                          marksRevision: _quoteRevision,
                          onError: (error) => setState(() => _error = error),
                          onLink: (link) => unawaited(_openEpubLink(link)),
                          onPosition: (position) {
                            if (_book?.id == bookId &&
                                _readerRevision == revision) {
                              _positionChanged(position);
                            }
                          },
                          onVisible: (ranges) =>
                              _visibleChanged(bookId, revision, ranges),
                          onRead: (ranges) =>
                              _markRead(bookId, revision, ranges),
                          active: _routeVisible && _foreground && !_interacting,
                          onSelection: (selection) =>
                              setState(() => _selection = selection),
                          onSelectionRejected: (_) =>
                              setState(() => _selection = null),
                        ),
                ),
                if (!_experience.chromeHidden &&
                    _window != null &&
                    _window!.blocks.isNotEmpty &&
                    (_book!.kind != 'text' ||
                        _experience.readingMode != 'paged'))
                  ReaderFolio(
                    children: [
                      IconButton(
                        tooltip: '上一章',
                        onPressed: _loading || _previousChapter == null
                            ? null
                            : () => _changeChapter(_previousChapter!),
                        icon: const Icon(Icons.chevron_left),
                      ),
                      Expanded(
                        child: Text(
                          _reading.hideUnreadTitles
                              ? '第 ${(_chapter?.ordinal ?? 0) + 1} 节'
                              : _chapter?.title ?? '正文',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.center,
                        ),
                      ),
                      IconButton(
                        tooltip: '下一章',
                        onPressed: _loading || _nextChapter == null
                            ? null
                            : () => _changeChapter(_nextChapter!),
                        icon: const Icon(Icons.chevron_right),
                      ),
                    ],
                  ),
              ],
            );
            final panel = _panel();
            return ReaderWorkspace(
              value: _experience,
              toolbarBottomInset: _experience.chromeHidden
                  ? 0
                  : kMinInteractiveDimension,
              toolbarColor: _palette.toolbar,
              dividerColor: _palette.divider,
              reader: KeyedSubtree(key: _readerRegionKey, child: reader),
              panel: KeyedSubtree(key: _panelRegionKey, child: panel),
              toolbar: _toolbar(),
              collapsedToolbar: _collapsedToolbar(),
              toolbarKey: _toolbarKey,
              shortViewportKey: _shortReaderViewportKey,
              onChange: _workspaceChanged,
              onInteraction: (active) {
                if (!mounted ||
                    (active &&
                        (_book?.id != bookId || _readerRevision != revision))) {
                  return;
                }
                setState(() {
                  _interacting = active;
                  _selection = null;
                  _visible = const [];
                  _scopeEpoch++;
                });
                _updateAuto();
              },
              onSave: () => unawaited(_saveExperience()),
            );
          },
        );

  Widget _panel() => Material(
    key: const ValueKey('reader-companion-panel'),
    color: _palette.panel,
    child: Column(
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
          child: _readerActionHeading(
            title: const Text(
              '伴读',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontFamily: 'SimSun',
                fontWeight: FontWeight.w600,
                fontSize: 20,
              ),
            ),
            actions: [
              IconButton(
                key: const ValueKey('collapse-companion-panel'),
                tooltip: '收起伴读面板',
                style: IconButton.styleFrom(
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                constraints: const BoxConstraints.tightFor(
                  width: 32,
                  height: 36,
                ),
                padding: EdgeInsets.zero,
                onPressed: () {
                  _workspaceChanged(_experience.copyWith(panelExpanded: false));
                  unawaited(_saveExperience());
                },
                icon: const Icon(Icons.close_fullscreen, size: 18),
              ),
              IconButton(
                tooltip: '已读前文 / 已读管理',
                style: IconButton.styleFrom(
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                constraints: const BoxConstraints.tightFor(
                  width: 32,
                  height: 36,
                ),
                padding: EdgeInsets.zero,
                onPressed: _textAi ? _readRecall : null,
                icon: const Icon(Icons.manage_search, size: 20),
              ),
              IconButton(
                tooltip: '解释历史',
                style: IconButton.styleFrom(
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                constraints: const BoxConstraints.tightFor(
                  width: 32,
                  height: 36,
                ),
                padding: EdgeInsets.zero,
                onPressed: _history,
                icon: const Icon(Icons.history, size: 20),
              ),
              IconButton(
                tooltip: '本书伴读设置',
                style: IconButton.styleFrom(
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                constraints: const BoxConstraints.tightFor(
                  width: 32,
                  height: 36,
                ),
                padding: EdgeInsets.zero,
                onPressed: _companionSettings,
                icon: const Icon(Icons.tune, size: 20),
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        if (_experience.autoEnabled && _textAi)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 4),
            child: Text(
              _autoRunning
                  ? '自动伴读 · 稳定停留 ${_experience.delaySeconds} 秒后解释'
                  : '自动伴读已暂停 · 点击工具条 ▶ 继续',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: _palette.theme.textTheme.labelSmall,
            ),
          ),
        Expanded(
          child: Stack(
            fit: StackFit.expand,
            children: [
              NotificationListener<UserScrollNotification>(
                onNotification: (notification) {
                  if (notification.direction == ScrollDirection.forward) {
                    setState(() => _followOutput = false);
                  } else if (notification.metrics.extentAfter < 20) {
                    setState(() => _followOutput = true);
                  }
                  return false;
                },
                child: SingleChildScrollView(
                  controller: _panelScroll,
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 64),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (_markNotice != null)
                        Row(
                          children: [
                            Expanded(child: Text(_markNotice!)),
                            IconButton(
                              tooltip: '关闭保存提示',
                              onPressed: () =>
                                  setState(() => _markNotice = null),
                              icon: const Icon(Icons.close, size: 18),
                            ),
                          ],
                        ),
                      if (_rangeAnchor != null) ...[
                        Text(
                          '已固定起点 [${_rangeAnchor!.start}, ${_rangeAnchor!.end})，滚动或切章后选择终点片段。',
                        ),
                        TextButton(
                          onPressed: () => setState(() => _rangeAnchor = null),
                          child: const Text('取消跨窗口选文'),
                        ),
                      ],
                      if (_selection != null) ...[
                        MarginQuote(
                          sourceLocation:
                              '原文位置 [${_selection!.start}, ${_selection!.end})',
                          text: _selection!.displayText.length > 1200
                              ? '${_selection!.displayText.substring(0, 1200)}…'
                              : _selection!.displayText,
                        ),
                        const SizedBox(height: 6),
                        Wrap(
                          spacing: 8,
                          children: [
                            TextButton.icon(
                              onPressed: () => copyTextForUser(
                                context,
                                _selection!.displayText,
                              ),
                              icon: const Icon(Icons.copy, size: 16),
                              label: const Text('复制'),
                            ),
                            TextButton.icon(
                              onPressed: _saveQuote,
                              icon: const Icon(
                                Icons.format_underlined,
                                size: 16,
                              ),
                              label: const Text('保存划线'),
                            ),
                            TextButton.icon(
                              onPressed: () => _addReadingMark('note'),
                              icon: const Icon(
                                Icons.note_add_outlined,
                                size: 16,
                              ),
                              label: const Text('写笔记'),
                            ),
                            TextButton.icon(
                              onPressed: () => _textFilters(
                                initialText: _selection!.displayText,
                              ),
                              icon: const Icon(
                                Icons.filter_alt_outlined,
                                size: 16,
                              ),
                              label: const Text('过滤文本'),
                            ),
                            TextButton.icon(
                              onPressed: _rangeAnchor == null
                                  ? () => setState(
                                      () => _rangeAnchor = _selection,
                                    )
                                  : _finishRange,
                              icon: const Icon(Icons.expand, size: 16),
                              label: Text(
                                _rangeAnchor == null ? '固定选区起点' : '选到这里',
                              ),
                            ),
                            if (_book?.kind == 'text' &&
                                !_book!.path.toLowerCase().endsWith('.epub'))
                              TextButton.icon(
                                onPressed: () => _chapterRules(
                                  example: _selection!.displayText.trim(),
                                ),
                                icon: const Icon(Icons.rule, size: 16),
                                label: const Text('章节示例'),
                              ),
                          ],
                        ),
                      ] else if (!_showLive ||
                          _ai.current?.source.bookId != _book?.id)
                        Text(
                          _book?.kind == 'pdf'
                              ? '在 PDF 中选中文字即可解读。扫描页可直接阅读，暂不支持文字识别。文本过滤仅用于伴读。'
                              : _book?.kind == 'text' && _book!.units == 0
                              ? '这本书由图片组成。可按章节阅读，也可以用工具条记录灵感。'
                              : '拖动选中一段原文，再点「解释选文」。也可以直接解读当前页。',
                          style: const TextStyle(height: 1.7),
                        ),
                      if (_textAi && !_showLive && _selection == null)
                        Padding(
                          padding: const EdgeInsets.only(top: 12),
                          child: OutlinedButton.icon(
                            onPressed: _bookChat,
                            icon: const Icon(Icons.forum_outlined, size: 16),
                            label: const Text('聊聊这本书'),
                          ),
                        ),
                      if (_showLive &&
                          _ai.current?.source.bookId == _book?.id &&
                          _ai.current != null) ...[
                        const Divider(height: 28),
                        if (_liveSourceOutsideViewport)
                          const Text(
                            '本次回答对应之前的阅读位置，可点击“回到本次原文”查看。',
                            key: ValueKey('explanation-previous-position'),
                          ),
                        if (_ai.quotaNotice.isNotEmpty)
                          Text(
                            _ai.quotaNotice,
                            key: const ValueKey('companion-quota-notice'),
                          ),
                        ExplanationView(
                          value: _ai.current!,
                          scopeKey: _scopeRevision(),
                          canDisplay: _canDisplayExplanation,
                          scopeChanges: _scopeSignal,
                          onDiscuss: () => _discuss(_ai.current!),
                          onIdea: _ideaFromExplanation(_ai.current!),
                          onSource: (source) => unawaited(_jumpQuote(source)),
                          onRegenerate: _ai.busy
                              ? null
                              : () => _explain(previous: _ai.current),
                        ),
                      ],
                      if (_ai.busy && _ai.current?.source.bookId != _book?.id)
                        const Text('另一本书的解释正在生成，输出会保存在原书历史中。'),
                      if (_quotes.isNotEmpty) ...[
                        const Divider(height: 28),
                        TextButton.icon(
                          onPressed: _readingMarks,
                          icon: const Icon(Icons.bookmarks_outlined),
                          label: const Text('管理书签、划线与笔记'),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              if (_showLive &&
                  !_followOutput &&
                  _ai.current?.source.bookId == _book?.id)
                Positioned(
                  right: 12,
                  top: 8,
                  child: FilledButton.icon(
                    key: const ValueKey('follow-companion-output'),
                    onPressed: () {
                      setState(() => _followOutput = true);
                      _aiChanged();
                    },
                    icon: const Icon(Icons.vertical_align_bottom, size: 18),
                    label: const Text('跟随输出'),
                  ),
                ),
            ],
          ),
        ),
      ],
    ),
  );

  void _toggleChrome() {
    if (_loading || _book == null) return;
    setState(() {
      _experience = _experience.copyWith(
        chromeHidden: !_experience.chromeHidden,
      );
      _selection = null;
      _visible = const [];
      _scopeEpoch++;
      _autoViewportEpoch++;
      _readingIdle = false;
    });
    _updateAuto();
    unawaited(_saveExperience());
  }

  void _restoreChrome() {
    if (_experience.chromeHidden && _selection == null) _toggleChrome();
  }

  void _workspaceChanged(ReaderExperience value) {
    final geometry =
        value.panelExpanded != _experience.panelExpanded ||
        value.panelSide != _experience.panelSide ||
        value.panelFraction != _experience.panelFraction ||
        value.chromeHidden != _experience.chromeHidden ||
        value.toolbarCollapsed != _experience.toolbarCollapsed ||
        value.toolbarFloating != _experience.toolbarFloating;
    setState(() {
      _experience = value;
      if (geometry) {
        _visible = const [];
        _autoViewportEpoch++;
        _readingIdle = false;
      }
    });
    _syncSystemUi();
    _updateAuto();
  }

  Widget _collapsedToolbar({bool comic = false}) => Row(
    children: [
      if (_experience.chromeHidden)
        IconButton(
          tooltip: '返回书架',
          onPressed: _returnToShelf,
          style: IconButton.styleFrom(
            minimumSize: const Size(32, 36),
            padding: EdgeInsets.zero,
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          icon: const Icon(Icons.arrow_back, size: 20),
        ),
      _chromeToggle(),
      if (!comic)
        IconButton(
          key: const ValueKey('explain-visible'),
          tooltip: _ai.busy ? '停止生成' : '解释当前内容',
          style: IconButton.styleFrom(
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          constraints: const BoxConstraints.tightFor(width: 38, height: 44),
          padding: EdgeInsets.zero,
          onPressed: _ai.busy
              ? () {
                  _pauseAuto();
                  unawaited(_ai.stop());
                }
              : !_textReady
              ? null
              : () => _explain(currentScreen: true),
          icon: Icon(
            _ai.busy ? Icons.stop_circle_outlined : Icons.auto_awesome_outlined,
            size: 20,
          ),
        ),
      Expanded(
        child: IdeaActionButton(
          key: const ValueKey('book-ideas'),
          onPressed: () => _ideaCompose(),
        ),
      ),
    ],
  );

  Widget _chromeToggle() => IconButton(
    key: const ValueKey('toggle-reading-chrome'),
    style: IconButton.styleFrom(
      minimumSize: const Size(32, 36),
      padding: EdgeInsets.zero,
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    ),
    tooltip: _experience.chromeHidden ? '展开阅读栏' : '收起阅读栏',
    onPressed: _loading ? null : _toggleChrome,
    icon: Icon(
      _experience.chromeHidden ? Icons.unfold_more : Icons.unfold_less,
    ),
  );

  Widget _toolbar() => LayoutBuilder(
    builder: (context, bounds) {
      final largeText = MediaQuery.textScalerOf(context).scale(12) > 15;
      if (bounds.maxWidth < 245 || largeText) {
        return Row(
          mainAxisAlignment: MainAxisAlignment.spaceEvenly,
          children: [
            _chromeToggle(),
            IconButton(
              onPressed: _selectedExplanationAction,
              tooltip: _ai.busy ? '停止生成' : '解释选文',
              icon: Icon(_ai.busy ? Icons.stop_circle_outlined : Icons.subject),
            ),
            PopupMenuButton<VoidCallback>(
              tooltip: '更多阅读操作',
              onSelected: (action) => action(),
              itemBuilder: (_) => [
                PopupMenuItem(
                  key: const ValueKey('explain-visible'),
                  enabled: !_ai.busy && _textReady,
                  value: () => _explain(currentScreen: true),
                  child: const Text('解释当前内容'),
                ),
                PopupMenuItem(
                  key: const ValueKey('book-ideas'),
                  value: () => _ideaCompose(),
                  child: const Tooltip(
                    message: IdeaLabel.action,
                    child: IdeaLabel(),
                  ),
                ),
                if (_experience.autoEnabled && _textAi)
                  PopupMenuItem(
                    value: _toggleAutoReading,
                    child: Text(_autoRunning ? '暂停自动伴读' : '继续自动伴读'),
                  ),
              ],
            ),
          ],
        );
      }
      return Row(
        children: [
          _chromeToggle(),
          if (_experience.autoEnabled && _textAi)
            IconButton(
              constraints: const BoxConstraints.tightFor(width: 32, height: 40),
              padding: EdgeInsets.zero,
              tooltip: _autoRunning ? '暂停自动伴读' : '继续自动伴读',
              onPressed: _toggleAutoReading,
              icon: Icon(
                _autoRunning
                    ? Icons.pause_circle_outline
                    : Icons.play_circle_outline,
                size: 23,
              ),
            ),
          Expanded(
            child: FilledButton(
              style: FilledButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 2),
                textStyle: const TextStyle(fontSize: 12),
              ),
              onPressed: _selectedExplanationAction,
              child: Text(_ai.busy ? '停止生成' : '解释选文', maxLines: 1),
            ),
          ),
          const SizedBox(width: 4),
          Expanded(
            child: OutlinedButton(
              key: const ValueKey('explain-visible'),
              style: OutlinedButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 2),
                textStyle: const TextStyle(fontSize: 12),
              ),
              onPressed: _ai.busy || !_textReady
                  ? null
                  : () => _explain(currentScreen: true),
              child: const Text('解释当前内容', maxLines: 1),
            ),
          ),
          SizedBox(
            width: 64,
            child: IdeaActionButton(
              key: const ValueKey('book-ideas'),
              onPressed: () => _ideaCompose(),
            ),
          ),
        ],
      );
    },
  );

  VoidCallback? get _selectedExplanationAction {
    if (_ai.busy) {
      return () {
        _pauseAuto();
        unawaited(_ai.stop());
      };
    }
    return _textReady ? () => _explain() : null;
  }

  void _toggleAutoReading() {
    if (_autoRunning) {
      _pauseAuto();
    } else {
      _autoTracker.resume();
      setState(() => _autoRunning = true);
      _updateAuto();
    }
  }
}
