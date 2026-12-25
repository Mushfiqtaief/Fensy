import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:fensy/common/common.dart';
import 'package:fensy/core/app_logger.dart';
import 'package:fensy/ui/icons/icons.dart';
import 'package:fensy/ui/models.dart';
import 'package:fensy/ui/scaffold.dart';
import 'package:fensy/ui/shape.dart';
import 'package:fensy/ui/surface.dart';
import 'package:fensy/ui/text_style.dart';
import 'package:fensy/ui/typography.dart';

class LogsView extends StatefulWidget {
  const LogsView({super.key});

  @override
  State<LogsView> createState() => _LogsViewState();
}

class _LogsViewState extends State<LogsView> {
  static String _savedTag = 'All';
  static LogLevel? _savedLevel;

  final _searchController = TextEditingController();
  final _scrollController = ScrollController();
  StreamSubscription? _sub;
  Timer? _throttleTimer;
  DateTime _lastUpdate = DateTime.fromMillisecondsSinceEpoch(0);
  bool _pendingUpdate = false;

  late String _selectedTag = _savedTag;
  late final LogLevel? _selectedLevel = _savedLevel;
  final bool _autoScroll = true;

  int _lastRevision = -1;
  String _lastQuery = '';
  String _lastTag = '';
  LogLevel? _lastLevel;
  int _lastTagRevision = -1;
  List<LogEntry> _cachedFiltered = const [];
  List<String> _cachedTags = const [];

  @override
  void initState() {
    super.initState();
    _sub = AppLogger.instance.logStream.listen((_) {
      _throttleUpdate();
    });
  }

  void _throttleUpdate() {
    if (_pendingUpdate) return;
    final now = DateTime.now();
    final diff = now.difference(_lastUpdate).inMilliseconds;
    if (diff >= 250) {
      _lastUpdate = now;
      if (mounted) setState(() {});
      _maybeAutoScroll();
    } else {
      _pendingUpdate = true;
      _throttleTimer?.cancel();
      _throttleTimer = Timer(Duration(milliseconds: 250 - diff), () {
        _pendingUpdate = false;
        _lastUpdate = DateTime.now();
        if (mounted) setState(() {});
        _maybeAutoScroll();
      });
    }
  }

  void _maybeAutoScroll() {
    if (_autoScroll) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_scrollController.hasClients) {
          final atBottom = _scrollController.position.pixels >=
              _scrollController.position.maxScrollExtent - 40;
          if (atBottom) {
            _scrollController.jumpTo(
              _scrollController.position.maxScrollExtent,
            );
          }
        }
      });
    }
  }

  @override
  void dispose() {
    _sub?.cancel();
    _throttleTimer?.cancel();
    _searchController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  List<LogEntry> _filteredLogs() {
    final rev = AppLogger.instance.revision;
    final query = _searchController.text.trim().toLowerCase();
    if (_lastRevision == rev &&
        _lastQuery == query &&
        _lastTag == _selectedTag &&
        _lastLevel == _selectedLevel) {
      return _cachedFiltered;
    }
    _lastRevision = rev;
    _lastQuery = query;
    _lastTag = _selectedTag;
    _lastLevel = _selectedLevel;

    final allLogs = AppLogger.instance.logs;
    _cachedFiltered = allLogs.where((entry) {
      if (_selectedTag != 'All' && entry.tag != _selectedTag) {
        return false;
      }
      if (_selectedLevel != null && entry.level != _selectedLevel) {
        return false;
      }
      if (query.isNotEmpty) {
        return entry.message.toLowerCase().contains(query) ||
            entry.tag.toLowerCase().contains(query);
      }
      return true;
    }).toList();

    return _cachedFiltered;
  }

  Color _levelColor(LogLevel level, ColorScheme colorScheme) {
    return switch (level) {
      LogLevel.error => const Color(0xFFFF453A),
      LogLevel.warning => const Color(0xFFFF8D28),
      LogLevel.info => colorScheme.onSurface,
      LogLevel.debug => colorScheme.onSurfaceVariant,
    };
  }

  void _copyLogs(List<LogEntry> logs) {
    final text = logs.map((e) => e.format()).join('\n');
    Clipboard.setData(ClipboardData(text: text));
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('Copied ${logs.length} logs to clipboard!')),
    );
  }

  Future<void> _copyFullPersistentLog() async {
    final text = await AppLogger.instance.readFullPersistentLog();
    if (!mounted) return;
    Clipboard.setData(ClipboardData(text: text));
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('Copied full persistent crash & session log!'),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final logs = _filteredLogs();

    final rev = AppLogger.instance.revision;
    if (_lastTagRevision != rev) {
      _lastTagRevision = rev;
      final dynamicTags = {
        for (final e in AppLogger.instance.logs)
          if (e.tag.isNotEmpty && e.tag != 'All') e.tag
      }.toList()
        ..sort();
      _cachedTags = dynamicTags;
    }

    final availableTags = ['All', ..._cachedTags];
    final activeTag =
        availableTags.contains(_selectedTag) ? _selectedTag : 'All';

    return CommonScaffold(
      title: 'Logs',
      iconActions: [
        IconButtonData(
          glyph: AppGlyphs.copy,
          tooltip: 'Copy Logs',
          onPressed: logs.isEmpty ? null : () => _copyLogs(logs),
        ),
        IconButtonData(
          glyph: AppGlyphs.delete,
          tooltip: 'Clear Logs',
          onPressed: () {
            AppLogger.instance.clear();
            setState(() {});
          },
        ),
      ],
      body: Padding(
        padding: EdgeInsets.only(
          top: context.contentTopPadding,
          bottom: context.bottomInset,
        ),
        child: Column(
        children: [
          // Filter & Search Controls
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _searchController,
                    onChanged: (_) => setState(() {}),
                    decoration: InputDecoration(
                      hintText: 'Filter logs...',
                      prefixIcon: const Icon(Icons.search, size: 20),
                      isDense: true,
                      filled: true,
                      fillColor: SurfaceLevel.card.colorOf(colorScheme),
                      border: AppShape.input.copyWith(
                        borderRadius: AppRadius.sm,
                        borderSide: BorderSide.none,
                      ),
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 10,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  decoration: ShapeDecoration(
                    shape: AppShape.sm,
                    color: SurfaceLevel.card.colorOf(colorScheme),
                  ),
                  child: DropdownButton<String>(
                    value: activeTag,
                    underline: const SizedBox(),
                    dropdownColor:
                        SurfaceLevel.floatingOf(colorScheme).colorOf(colorScheme),
                    borderRadius: AppRadius.sm,
                    icon: const Icon(Icons.arrow_drop_down, size: 20),
                    onChanged: (val) {
                      if (val != null) {
                        _savedTag = val;
                        setState(() => _selectedTag = val);
                      }
                    },
                    items: availableTags
                        .map(
                          (t) => DropdownMenuItem(
                            value: t,
                            child: Text(
                              t,
                              style: AppTextStyle.caption1.of(context),
                            ),
                          ),
                        )
                        .toList(),
                  ),
                ),
              ],
            ),
          ),

          // Persistent Disk Log Status Strip
          if (AppLogger.instance.hasPersistentStorage &&
              AppLogger.instance.logFilePath != null)
            Container(
              margin: const EdgeInsets.fromLTRB(16, 0, 16, 6),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
              decoration: ShapeDecoration(
                shape: AppShape.sm,
                color: SurfaceLevel.card.colorOf(colorScheme),
              ),
              child: Row(
                children: [
                  Icon(Icons.save_outlined, size: 16, color: colorScheme.primary),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Disk log',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppTextStyle.caption2.of(context).copyWith(
                            color: colorScheme.onSurfaceVariant,
                          ),
                    ),
                  ),
                  TextButton(
                    onPressed: _copyFullPersistentLog,
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    child: const Text('Copy'),
                  ),
                ],
              ),
            ),

          // Log Entries Container
          Expanded(
            child: Container(
              margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              decoration: ShapeDecoration(
                shape: AppShape.md,
                color: SurfaceLevel.inset.colorOf(colorScheme),
              ),
              clipBehavior: Clip.antiAlias,
              child: logs.isEmpty
                  ? Center(
                      child: Text(
                        'No logs',
                        style: AppTextStyle.subheadline
                            .of(context)
                            .copyWith(color: colorScheme.onSurfaceVariant),
                      ),
                    )
                  : SelectionArea(
                      child: ListView.builder(
                        controller: _scrollController,
                        padding: const EdgeInsets.all(12),
                        itemCount: logs.length,
                        itemBuilder: (context, index) {
                          final entry = logs[index];
                          return Padding(
                            padding: const EdgeInsets.symmetric(vertical: 2.5),
                            child: Text(
                              entry.format(),
                              style: AppTextStyle.caption1
                                  .of(context)
                                  .copyWith(
                                    color: _levelColor(entry.level, colorScheme),
                                    fontSize: 11.5,
                                    height: 1.35,
                                  )
                                  .toJetBrainsMono,
                            ),
                          );
                        },
                      ),
                    ),
            ),
          ),
        ],
      ),
      ),
    );
  }
}
