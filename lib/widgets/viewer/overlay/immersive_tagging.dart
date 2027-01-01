import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math';
import 'dart:ui';

import 'package:aves/app_mode.dart';
import 'package:aves/model/entry/entry.dart';
import 'package:aves/model/entry/extensions/catalog.dart';
import 'package:aves/model/entry/extensions/info.dart';
import 'package:aves/model/entry/extensions/location.dart';
import 'package:aves/model/entry/extensions/metadata_edition.dart';
import 'package:aves/model/filters/covered/tag.dart';
import 'package:aves/model/filters/filters.dart';
import 'package:aves/model/settings/settings.dart';
import 'package:aves/model/source/collection_source.dart';
import 'package:aves/ref/metadata/xmp.dart';
import 'package:aves/services/common/services.dart';
import 'package:aves/theme/colors.dart';
import 'package:aves/theme/durations.dart';
import 'package:aves/theme/icons.dart';
import 'package:aves/utils/xmp_utils.dart';
import 'package:aves/widgets/common/action_mixins/feedback.dart';
import 'package:aves/widgets/common/action_mixins/permission_aware.dart';
import 'package:aves/widgets/common/extensions/build_context.dart';
import 'package:aves/widgets/dialogs/filter_editors/merge_tags_dialog.dart';
import 'package:aves/widgets/viewer/info/metadata/metadata_dir.dart';
import 'package:aves_model/aves_model.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

class ImmersiveTaggingModeNotifier extends ValueNotifier<bool> {
  new([super.value = false]);
}

class _TagSaveJob {
  final AvesEntry entry;
  final Set<String> newTags;
  final CollectionSource? source;
  final bool isMainMode;
  final String failureMessage;

  const new({
    required this.entry,
    required this.newTags,
    required this.source,
    required this.isMainMode,
    required this.failureMessage,
  });
}

class ImmersiveTagSaveQueue extends ChangeNotifier with FeedbackMixin, PermissionAwareMixin {
  final Queue<_TagSaveJob> _queue = Queue();
  final Map<int, Set<String>> _pendingTagsByEntryId = {};
  bool _processing = false;

  int get pendingCount => _queue.length;

  bool get isSaving => _processing;

  Set<String> getEffectiveTags(AvesEntry entry) => _pendingTagsByEntryId[entry.id] ?? entry.tags;

  void enqueue({
    required BuildContext context,
    required AvesEntry entry,
    required Set<String> newTags,
  }) {
    final current = getEffectiveTags(entry);
    if (newTags.length == current.length && newTags.every(current.contains)) return;

    final source = context.read<CollectionSource?>();
    final isMainMode = context.read<ValueNotifier<AppMode>>().value == .main;
    final failureMessage = context.l10n.genericFailureFeedback;

    final tagsCopy = Set<String>.of(newTags);
    _pendingTagsByEntryId[entry.id] = tagsCopy;

    // coalesce any not-yet-started queued job for the same entry
    _queue.removeWhere((job) => job.entry.id == entry.id);
    _queue.add(
      _TagSaveJob(
        entry: entry,
        newTags: tagsCopy,
        source: source,
        isMainMode: isMainMode,
        failureMessage: failureMessage,
      ),
    );
    notifyListeners();

    if (!_processing) {
      unawaited(_drain(context));
    }
  }

  Future<void> _drain(BuildContext context) async {
    if (_processing) return;
    _processing = true;
    notifyListeners();

    // Yield briefly so horizontal page transition, keyboard dismissal, and next-image decoding
    // complete smoothly before heavy native EXIF/IPTC/XMP file I/O starts.
    await Future.delayed(const Duration(milliseconds: 380));

    final pausedSources = <CollectionSource>{};
    final savedUrisBySource = <CollectionSource, Set<String>>{};
    try {
      while (_queue.isNotEmpty) {
        final job = _queue.removeFirst();
        notifyListeners();

        final entry = job.entry;
        final source = job.source;

        if (context.mounted) {
          final granted = await checkStoragePermission(context, {entry});
          if (!granted) {
            _clearPendingIfNoNewer(entry.id);
            continue;
          }
        }

        if (source != null && pausedSources.add(source)) {
          source.pauseMonitoring();
        }

        final obsoleteTags = Set<String>.of(entry.tags);
        try {
          final dataTypes = await entry.editTags(job.newTags);
          final success = dataTypes.isNotEmpty;
          if (success) {
            if (job.isMainMode && source != null) {
              savedUrisBySource.putIfAbsent(source, () => <String>{}).add(entry.uri);
              await source.refreshEntries({entry}, dataTypes);
              source.ignoreChangedUris({entry.uri});
              if (obsoleteTags.isNotEmpty) {
                source.invalidateTagFilterSummary(tags: obsoleteTags);
              }
            } else {
              const background = false;
              const persist = false;
              await entry.refresh(background: background, persist: persist, dataTypes: dataTypes, notifyVisualOnDateModified: false);
              await entry.catalog(background: background, force: dataTypes.contains(EntryDataType.catalog), persist: persist);
              await entry.locate(
                background: background,
                force: dataTypes.contains(EntryDataType.address),
                geocoderLocale: settings.avesLocale,
              );
            }
          } else if (context.mounted) {
            showFeedback(context, FeedbackType.warn, job.failureMessage);
          }
        } catch (error, stack) {
          await reportService.recordError(error, stack);
          if (context.mounted) {
            showFeedback(context, FeedbackType.warn, job.failureMessage);
          }
        } finally {
          _clearPendingIfNoNewer(entry.id);
        }
      }
    } finally {
      for (final source in pausedSources) {
        final savedUris = savedUrisBySource[source];
        if (savedUris != null && savedUris.isNotEmpty) {
          source.ignoreChangedUris(savedUris);
        }
        source.resumeMonitoring();
      }
      _processing = false;
      notifyListeners();
    }
  }

  void _clearPendingIfNoNewer(int entryId) {
    final hasQueued = _queue.any((job) => job.entry.id == entryId);
    if (!hasQueued) {
      _pendingTagsByEntryId.remove(entryId);
    }
  }
}

class ImmersiveTaggingOverlay extends StatefulWidget {
  final List<AvesEntry> entries;
  final int index;
  final AvesEntry entry;
  final bool hasCollection;
  final ImmersiveTagSaveQueue saveQueue;
  final ValueNotifier<String?> prefillTextNotifier;
  final ValueNotifier<EdgeInsets> viewportPaddingNotifier;
  final ValueListenable<bool> overlayVisibleNotifier;
  final VoidCallback onExit;
  final VoidCallback onRequestNext;
  final VoidCallback onRequestXmp;

  const new({
    super.key,
    required this.entries,
    required this.index,
    required this.entry,
    required this.hasCollection,
    required this.saveQueue,
    required this.prefillTextNotifier,
    required this.viewportPaddingNotifier,
    required this.overlayVisibleNotifier,
    required this.onExit,
    required this.onRequestNext,
    required this.onRequestXmp,
  });

  @override
  State<ImmersiveTaggingOverlay> createState() => ImmersiveTaggingOverlayState();
}

class ImmersiveTaggingOverlayState extends State<ImmersiveTaggingOverlay> with FeedbackMixin {
  final TextEditingController _newTagTextController = TextEditingController();
  final FocusNode _newTagFocusNode = FocusNode();
  final GlobalKey _topBarKey = GlobalKey();
  final GlobalKey _bottomDockKey = GlobalKey();

  late Set<String> _baselineTags;
  late Set<CollectionFilter> _draftFilters;
  final List<CollectionFilter> _userAddedFilters = [];
  List<CollectionFilter> _lastAddedFilters = [];
  List<CollectionFilter> _topTags = [];
  bool _mergeMode = false;
  final Set<String> _selectedMergeTags = {};

  double _dockPoolHeight = 160;
  double _dockOpacity = 0.50;
  _ImmersiveTagSize _tagSize = _ImmersiveTagSize.small;
  bool _topTagsExpanded = false;
  bool _showDcDescriptionOverlay = false;
  Future<String?>? _dcDescriptionFuture;
  bool _fitImageToWindow = false;
  bool _isPeeking = false;
  bool _committedCurrentEntry = false;
  bool _isPageTransitioning = false;
  Timer? _transitionTimer;

  // Cached ThemeData to avoid running ColorScheme.fromSeed() on every frame
  Color? _cachedSeedColor;
  Brightness? _cachedTargetBrightness;
  ThemeData? _cachedOverlayTheme;

  // Cached row-fitting count to avoid creating TextPainters on every build
  Object? _cachedFittingKey;
  int? _cachedFittingCount;

  static const List<double> _opacityPresets = [0.15, 0.30, 0.50, 0.70, 0.85];
  static const double _minPoolHeight = 60;
  static const double _maxPoolHeight = 300;

  bool get _isLastEntry => !widget.hasCollection || widget.index >= widget.entries.length - 1;

  bool get _isModified {
    final draftTags = _draftFilters.whereType<TagFilter>().map((f) => f.tag).toSet();
    return draftTags.length != _baselineTags.length || !draftTags.containsAll(_baselineTags);
  }

  @override
  void initState() {
    super.initState();
    _loadEntry(widget.entry);
    _initTopTags();
    widget.prefillTextNotifier.addListener(_onPrefillText);
    if (widget.prefillTextNotifier.value != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _onPrefillText());
    }
  }

  @override
  void didUpdateWidget(covariant ImmersiveTaggingOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.prefillTextNotifier != widget.prefillTextNotifier) {
      oldWidget.prefillTextNotifier.removeListener(_onPrefillText);
      widget.prefillTextNotifier.addListener(_onPrefillText);
    }
    if (oldWidget.entry != widget.entry) {
      _dismissKeyboard();
      if (!_committedCurrentEntry && _isModified) {
        _commitEntry(oldWidget.entry);
      }
      _loadEntry(widget.entry);
      _startPageTransitionSuspendBlur();
    }
  }

  void _startPageTransitionSuspendBlur() {
    _transitionTimer?.cancel();
    _isPageTransitioning = true;
    _transitionTimer = Timer(const Duration(milliseconds: 320), () {
      if (!mounted) return;
      setState(() => _isPageTransitioning = false);
    });
  }

  @override
  void dispose() {
    _transitionTimer?.cancel();
    widget.prefillTextNotifier.removeListener(_onPrefillText);
    widget.viewportPaddingNotifier.value = EdgeInsets.zero;
    final source = context.read<CollectionSource?>();
    settings.removeObsoleteRecentTags(source);
    _newTagTextController.dispose();
    _newTagFocusNode.dispose();
    super.dispose();
  }

  void _dismissKeyboard() {
    _newTagFocusNode.unfocus();
    FocusManager.instance.primaryFocus?.unfocus();
  }

  void _loadEntry(AvesEntry entry) {
    final effective = widget.saveQueue.getEffectiveTags(entry);
    _baselineTags = Set<String>.of(effective);
    _draftFilters = effective.map(TagFilter.new).cast<CollectionFilter>().toSet();
    _userAddedFilters.clear();
    _committedCurrentEntry = false;
    _showDcDescriptionOverlay = false;
    _dcDescriptionFuture = null;
    _newTagTextController.clear();
  }

  void _toggleDcDescriptionOverlay() {
    _dismissKeyboard();
    setState(() {
      _showDcDescriptionOverlay = !_showDcDescriptionOverlay;
      if (_showDcDescriptionOverlay) {
        _dcDescriptionFuture ??= _loadDublinCoreDescription(widget.entry);
      }
    });
  }

  Future<String?> _loadDublinCoreDescription(AvesEntry entry) async {
    // Fast path: synthetic description (reads XMP dc:description / IPTC / EXIF description)
    final overlay = await metadataFetchService.getOverlayMetadata(entry, {MetadataSyntheticField.description});
    final fastDesc = overlay.description?.trim();
    if (fastDesc != null && fastDesc.isNotEmpty) {
      return fastDesc;
    }

    // Fallback: inspect XMP directory directly for Dublin Core description entries
    if (!mounted) return null;
    final dirs = await entry.getMetadataDirectories(context);
    for (final kv in dirs) {
      if (kv.value.name != MetadataDirectory.xmpDirectory) continue;
      final allTags = kv.value.allTags;
      final prefixesJson = allTags['schemaRegistryPrefixes'];
      String dcPrefix = 'dc:';
      if (prefixesJson != null) {
        try {
          final decoded = jsonDecode(prefixesJson) as Map<String, Object?>;
          for (final p in decoded.entries) {
            if (p.value == XmpNamespaces.dc) {
              dcPrefix = p.key;
              break;
            }
          }
        } catch (_) {}
      }
      final values = <String>[];
      for (final tag in allTags.entries) {
        final key = tag.key;
        if (key == 'schemaRegistryPrefixes') continue;
        final lower = key.toLowerCase();
        if (lower == '${dcPrefix.toLowerCase()}description' ||
            lower.startsWith('${dcPrefix.toLowerCase()}description[') ||
            lower.startsWith('dc${XMP.propNamespaceSeparator}description')) {
          final v = tag.value.trim();
          if (v.isNotEmpty && !values.contains(v)) {
            values.add(v);
          }
        }
      }
      if (values.isNotEmpty) {
        return values.join('\n');
      }
    }
    return null;
  }

  void _prefillInputFromSelection(String selectedText) {
    final cleaned = selectedText.replaceAll(RegExp(r'[\u2068\u2069]'), '').trim();
    if (cleaned.isEmpty) return;
    Clipboard.setData(ClipboardData(text: cleaned));
    setState(() {
      _showDcDescriptionOverlay = false;
      _newTagTextController.value = TextEditingValue(
        text: cleaned,
        selection: TextSelection.collapsed(offset: cleaned.length),
      );
    });
    _newTagFocusNode.requestFocus();
  }

  void _initTopTags() {
    final source = context.read<CollectionSource?>();
    if (source == null) return;
    if (!source.tagsDirty) {
      _topTags = source.topTagFilters;
    } else {
      Future.delayed(const Duration(milliseconds: 350), () {
        if (!mounted) return;
        setState(() {
          _topTags = source.topTagFilters;
        });
      });
    }
  }

  void _onPrefillText() {
    final text = widget.prefillTextNotifier.value;
    if (text == null || text.isEmpty) return;
    widget.prefillTextNotifier.value = null;
    if (!mounted) return;
    _newTagTextController.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
    _newTagFocusNode.requestFocus();
    setState(() {});
  }

  void syncViewportPadding() {
    _scheduleViewportPaddingSync();
  }

  void _scheduleViewportPaddingSync() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (!_fitImageToWindow || _isPeeking) {
        if (widget.viewportPaddingNotifier.value != EdgeInsets.zero) {
          widget.viewportPaddingNotifier.value = EdgeInsets.zero;
        }
        return;
      }

      final screenHeight = MediaQuery.sizeOf(context).height;
      final topBox = _topBarKey.currentContext?.findRenderObject() as RenderBox?;
      final bottomBox = _bottomDockKey.currentContext?.findRenderObject() as RenderBox?;
      var topPad = topBox != null && topBox.hasSize ? topBox.size.height : 0.0;
      var bottomPad = bottomBox != null && bottomBox.hasSize ? bottomBox.size.height : 0.0;

      // Ensure at least 80px remains for the scaled image
      final maxTotal = max(0.0, screenHeight - 80.0);
      if (topPad + bottomPad > maxTotal) {
        final overflow = (topPad + bottomPad) - maxTotal;
        bottomPad = max(0.0, bottomPad - overflow);
      }

      final next = EdgeInsets.only(top: topPad, bottom: bottomPad);
      if (widget.viewportPaddingNotifier.value != next) {
        widget.viewportPaddingNotifier.value = next;
      }
    });
  }

  /// Called by EntryViewerStack on system back press.
  /// Returns true if handled internally (keyboard/overlay dismissed), false if ready to exit Immersive Mode.
  bool handleBackPressed() {
    if (_mergeMode) {
      _exitMergeMode();
      return true;
    }
    if (_showDcDescriptionOverlay) {
      setState(() => _showDcDescriptionOverlay = false);
      return true;
    }
    if (_newTagFocusNode.hasFocus || MediaQuery.viewInsetsOf(context).bottom > 0) {
      _dismissKeyboard();
      return true;
    }
    commitPendingChanges();
    return false;
  }

  void commitPendingChanges() {
    if (!_committedCurrentEntry && _isModified) {
      _commitEntry(widget.entry);
    }
  }

  void _commitEntry(AvesEntry entry) {
    final newTags = _draftFilters.whereType<TagFilter>().map((f) => f.tag).toSet();
    final newlyAdded = _draftFilters.whereType<TagFilter>().where((f) => !_baselineTags.contains(f.tag)).cast<CollectionFilter>().toList();
    if (newlyAdded.isNotEmpty) {
      _lastAddedFilters = newlyAdded;
    }
    _baselineTags = Set<String>.of(newTags);
    _committedCurrentEntry = true;
    widget.saveQueue.enqueue(
      context: context,
      entry: entry,
      newTags: newTags,
    );
  }

  void _onSaveAndNext() {
    _dismissKeyboard();
    if (_isModified) {
      _commitEntry(widget.entry);
    }
    if (_isLastEntry) {
      showFeedback(context, FeedbackType.info, context.l10n.immersiveTaggingDoneFeedback);
      widget.onExit();
    } else {
      _startPageTransitionSuspendBlur();
      widget.onRequestNext();
    }
  }

  void _onExitPressed() {
    _dismissKeyboard();
    commitPendingChanges();
    widget.onExit();
  }

  void _addCustomTag(String raw) {
    final tag = raw.trim();
    if (tag.isEmpty) return;
    _addTag(TagFilter(tag));
  }

  void _addTag(CollectionFilter filter) {
    settings.recentTags = settings.recentTags
      ..remove(filter)
      ..insert(0, filter);
    _userAddedFilters
      ..remove(filter)
      ..add(filter);
    _draftFilters.add(filter);
    _committedCurrentEntry = false;
    _newTagTextController.clear();
    setState(() {});
  }

  void _removeTag(CollectionFilter filter) {
    _userAddedFilters.remove(filter);
    _draftFilters.remove(filter);
    _committedCurrentEntry = false;
    setState(() {});
  }

  void _togglePoolTag(CollectionFilter filter) {
    if (_draftFilters.contains(filter)) {
      _removeTag(filter);
    } else {
      _addTag(filter);
    }
  }

  void _enterMergeMode([String? initialTag]) {
    setState(() {
      _mergeMode = true;
      if (initialTag != null) {
        _selectedMergeTags.add(initialTag);
      }
    });
  }

  void _exitMergeMode() {
    setState(() {
      _mergeMode = false;
      _selectedMergeTags.clear();
    });
  }

  void _toggleMergeTag(String tag) {
    setState(() {
      if (!_selectedMergeTags.remove(tag)) {
        _selectedMergeTags.add(tag);
      }
    });
  }

  void _onPoolTagLongPress(String tag) {
    HapticFeedback.selectionClick();
    _enterMergeMode(tag);
  }

  Future<void> _confirmMergeTags() async {
    final source = context.read<CollectionSource?>();
    if (source == null || _selectedMergeTags.length < 2) return;

    _dismissKeyboard();
    final selectedSnapshot = Set<String>.of(_selectedMergeTags);
    final result = await showAndExecuteMergeTags(
      context,
      source: source,
      selectedTags: selectedSnapshot,
      showApplyToCurrent: true,
    );
    if (result == null || !mounted) return;

    final targetFilter = TagFilter(result.targetTag);
    final tagsToReplace = selectedSnapshot.where((t) => t != result.targetTag).toSet();

    // Sync baseline with effective entry tags after library-wide merge
    _baselineTags = Set<String>.of(widget.saveQueue.getEffectiveTags(widget.entry));

    final hadReplacedInDraft = _draftFilters.any((f) => f is TagFilter && tagsToReplace.contains(f.tag));
    if (hadReplacedInDraft) {
      _draftFilters.removeWhere((f) => f is TagFilter && tagsToReplace.contains(f.tag));
      _draftFilters.add(targetFilter);
    }
    _userAddedFilters.removeWhere((f) => f is TagFilter && tagsToReplace.contains(f.tag));

    if (result.applyToCurrent) {
      if (!_draftFilters.contains(targetFilter)) {
        _draftFilters.add(targetFilter);
      }
      if (!_userAddedFilters.contains(targetFilter)) {
        _userAddedFilters.add(targetFilter);
      }
    }
    _committedCurrentEntry = !_isModified;
    _cachedFittingKey = null;

    setState(() {
      _topTags = source.topTagFilters;
      _mergeMode = false;
      _selectedMergeTags.clear();
    });
  }

  void _applyLastAddedTags() {
    if (_lastAddedFilters.isEmpty) return;
    for (final filter in _lastAddedFilters) {
      if (!_draftFilters.contains(filter)) {
        _draftFilters.add(filter);
        _userAddedFilters
          ..remove(filter)
          ..add(filter);
        settings.recentTags = settings.recentTags
          ..remove(filter)
          ..insert(0, filter);
      }
    }
    _committedCurrentEntry = false;
    setState(() {});
  }

  void _reset() {
    _userAddedFilters.clear();
    _draftFilters = _baselineTags.map(TagFilter.new).cast<CollectionFilter>().toSet();
    _committedCurrentEntry = false;
    setState(() {});
  }

  void _cycleOpacity() {
    final next = _opacityPresets.firstWhere(
      (v) => v > _dockOpacity + 0.01,
      orElse: () => _opacityPresets.first,
    );
    setState(() => _dockOpacity = next);
  }

  void _cycleTagSize() {
    const values = _ImmersiveTagSize.values;
    setState(() {
      _tagSize = values[(_tagSize.index + 1) % values.length];
    });
    _scheduleViewportPaddingSync();
  }

  void _toggleFitImage() {
    setState(() => _fitImageToWindow = !_fitImageToWindow);
    _scheduleViewportPaddingSync();
  }

  void _cycleDockHeight() {
    setState(() {
      if (_dockPoolHeight < 105) {
        _dockPoolHeight = 160;
      } else if (_dockPoolHeight < 220) {
        _dockPoolHeight = 270;
      } else {
        _dockPoolHeight = 68;
      }
    });
  }

  List<CollectionFilter> _sortedCurrentTags() {
    final list = _draftFilters.toList();
    list.sort((a, b) {
      final recentA = _userAddedFilters.indexOf(a);
      final recentB = _userAddedFilters.indexOf(b);
      final c = recentB.compareTo(recentA);
      if (c != 0) return c;
      return a.compareTo(b);
    });
    return list;
  }

  ThemeData _getOverlayTheme(ThemeData baseTheme, _ImmersivePalette palette, bool isLightCanvas) {
    final targetBrightness = isLightCanvas ? Brightness.light : Brightness.dark;
    final seedColor = baseTheme.colorScheme.primary;
    if (_cachedOverlayTheme != null && _cachedSeedColor == seedColor && _cachedTargetBrightness == targetBrightness) {
      return _cachedOverlayTheme!;
    }
    final colorScheme = ColorScheme.fromSeed(
      seedColor: seedColor,
      brightness: targetBrightness,
    );
    final theme = baseTheme.copyWith(
      brightness: targetBrightness,
      colorScheme: colorScheme,
      iconTheme: IconThemeData(color: palette.fgPrimary),
      textTheme: (isLightCanvas ? ThemeData.light() : ThemeData.dark()).textTheme,
    );
    _cachedSeedColor = seedColor;
    _cachedTargetBrightness = targetBrightness;
    _cachedOverlayTheme = theme;
    return theme;
  }

  @override
  Widget build(BuildContext context) {
    final viewPadding = MediaQuery.viewPaddingOf(context);
    final systemGestureBottom = MediaQuery.systemGestureInsetsOf(context).bottom;
    final bottomSafe = max(viewPadding.bottom, systemGestureBottom);

    _scheduleViewportPaddingSync();

    final baseTheme = Theme.of(context);

    return ValueListenableBuilder<bool>(
      valueListenable: widget.overlayVisibleNotifier,
      builder: (context, overlayVisible, _) {
        // Matches ViewerVerticalPageView background:
        // Dark theme is always black; Light theme toggles between white (overlayVisible=true)
        // and black (overlayVisible=false) when tapping the image.
        final isLightCanvas = baseTheme.brightness == Brightness.light && overlayVisible;
        final palette = isLightCanvas ? _ImmersivePalette.light : _ImmersivePalette.dark;
        final overlayTheme = _getOverlayTheme(baseTheme, palette, isLightCanvas);

        // Stack with ONLY top bar and bottom dock: the middle area has no widget,
        // so 100% of pan, zoom, horizontal swipe, and swipe-up XMP gestures pass through to the viewer!
        return Theme(
          data: overlayTheme,
          child: Stack(
            children: [
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: IgnorePointer(
                  ignoring: _isPeeking,
                  child: AnimatedOpacity(
                    opacity: _isPeeking ? 0.0 : 1.0,
                    duration: const Duration(milliseconds: 110),
                    child: KeyedSubtree(
                      key: _topBarKey,
                      child: _buildTopBar(context, palette),
                    ),
                  ),
                ),
              ),
              if (_showDcDescriptionOverlay && !_isPeeking)
                _buildDcDescriptionOverlay(context, palette),
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: AnimatedOpacity(
                  opacity: _isPeeking ? 0.04 : 1.0,
                  duration: const Duration(milliseconds: 110),
                  child: Builder(
                    builder: (context) {
                      final bottomInset = MediaQuery.viewInsetsOf(context).bottom;
                      return Padding(
                        key: _bottomDockKey,
                        padding: EdgeInsets.only(bottom: bottomInset > 0 ? bottomInset : 0),
                        child: RepaintBoundary(
                          child: _buildBottomDock(
                            context,
                            palette: palette,
                            bottomSafe: bottomInset > 0 ? 4 : bottomSafe,
                            keyboardOpen: bottomInset > 0,
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildTopBar(BuildContext context, _ImmersivePalette palette) {
    final l10n = context.l10n;
    final currentTags = _sortedCurrentTags();

    return Container(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            palette.topGradientStart,
            palette.topGradientMid,
            Colors.transparent,
          ],
        ),
      ),
      child: SafeArea(
        bottom: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 6, 12, 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  if (widget.hasCollection)
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                      decoration: BoxDecoration(
                        color: palette.badgeFill,
                        borderRadius: const BorderRadius.all(Radius.circular(12)),
                        border: Border.all(color: palette.pillBorder),
                      ),
                      child: Text(
                        '${widget.index + 1}/${widget.entries.length}',
                        style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: palette.fgPrimary),
                      ),
                    ),
                  if (_isModified) ...[
                    const SizedBox(width: 6),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                      decoration: BoxDecoration(
                        color: palette.unsavedFill,
                        borderRadius: const BorderRadius.all(Radius.circular(12)),
                        border: Border.all(color: palette.unsavedBorder),
                      ),
                      child: Text(
                        l10n.immersiveTaggingUnsaved,
                        style: TextStyle(fontSize: 11, color: palette.unsavedText, fontWeight: FontWeight.w500),
                      ),
                    ),
                  ],
                  const SizedBox(width: 8),
                  ListenableBuilder(
                    listenable: widget.saveQueue,
                    builder: (context, _) {
                      if (!widget.saveQueue.isSaving && widget.saveQueue.pendingCount == 0) {
                        return const SizedBox.shrink();
                      }
                      final count = widget.saveQueue.pendingCount + (widget.saveQueue.isSaving ? 1 : 0);
                      return Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          SizedBox(
                            width: 11,
                            height: 11,
                            child: CircularProgressIndicator(strokeWidth: 1.8, color: palette.fgSecondary),
                          ),
                          const SizedBox(width: 5),
                          Text(
                            '${l10n.immersiveTaggingSaving} ($count)',
                            style: TextStyle(fontSize: 11, color: palette.fgSecondary),
                          ),
                        ],
                      );
                    },
                  ),
                  const Spacer(),
                  _PillButton(
                    icon: AIcons.clear,
                    label: l10n.immersiveTaggingExit,
                    palette: palette,
                    onTap: _onExitPressed,
                  ),
                ],
              ),
              const SizedBox(height: 6),
              ConstrainedBox(
                constraints: BoxConstraints(maxHeight: _tagSize.topMaxHeight),
                child: currentTags.isEmpty
                    ? Padding(
                        padding: const EdgeInsets.symmetric(vertical: 3),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(AIcons.tagUntagged, size: 15, color: palette.fgMuted),
                            const SizedBox(width: 6),
                            Text(
                              l10n.filterNoTagLabel,
                              style: TextStyle(fontSize: _tagSize.poolFontSize, color: palette.fgMuted),
                            ),
                          ],
                        ),
                      )
                    : SingleChildScrollView(
                        child: Wrap(
                          spacing: _tagSize.spacing,
                          runSpacing: _tagSize.spacing,
                          children: currentTags.map((filter) {
                            return _ImmersiveTagChip(
                              key: Key('imm-cur-${filter.key}'),
                              filter: filter,
                              fontSize: _tagSize.topFontSize,
                              horizontalPadding: _tagSize.topHPad,
                              verticalPadding: _tagSize.topVPad,
                              borderWidth: _tagSize.topBorderWidth,
                              removeIconSize: _tagSize.removeIconSize,
                              background: palette.topChipFill,
                              textColor: palette.fgPrimary,
                              removeIconColor: palette.fgSecondary,
                              showRemoveIcon: true,
                              onTap: () => _removeTag(filter),
                            );
                          }).toList(),
                        ),
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildDcDescriptionOverlay(BuildContext context, _ImmersivePalette palette) {
    final l10n = context.l10n;
    final topBox = _topBarKey.currentContext?.findRenderObject() as RenderBox?;
    final bottomBox = _bottomDockKey.currentContext?.findRenderObject() as RenderBox?;
    final topOffset = (topBox != null && topBox.hasSize ? topBox.size.height : 110.0) + 8;
    final bottomOffset = (bottomBox != null && bottomBox.hasSize ? bottomBox.size.height : 260.0) + 8;

    return Positioned(
      top: topOffset,
      bottom: bottomOffset,
      left: 12,
      right: 12,
      child: Center(
        child: Material(
          color: palette.dockBase.withValues(alpha: max(_dockOpacity, 0.84)),
          shape: RoundedRectangleBorder(
            borderRadius: const BorderRadius.all(Radius.circular(14)),
            side: BorderSide(color: palette.pillBorder),
          ),
          elevation: 6,
          clipBehavior: Clip.antiAlias,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 280),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 8, 6, 6),
                  child: Row(
                    children: [
                      Icon(AIcons.description, size: 15, color: palette.fgSecondary),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          'Dublin Core • Description',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: palette.fgPrimary,
                          ),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      InkWell(
                        onTap: () {
                          setState(() => _showDcDescriptionOverlay = false);
                          widget.onRequestXmp();
                        },
                        borderRadius: const BorderRadius.all(Radius.circular(8)),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                          child: Text(
                            l10n.entryActionInfo,
                            style: TextStyle(fontSize: 11, color: Theme.of(context).colorScheme.primary, fontWeight: FontWeight.w500),
                          ),
                        ),
                      ),
                      const SizedBox(width: 2),
                      InkWell(
                        onTap: () => setState(() => _showDcDescriptionOverlay = false),
                        borderRadius: const BorderRadius.all(Radius.circular(10)),
                        child: Padding(
                          padding: const EdgeInsets.all(4),
                          child: Icon(AIcons.clear, size: 16, color: palette.fgSecondary),
                        ),
                      ),
                    ],
                  ),
                ),
                Divider(height: 1, color: palette.divider),
                Flexible(
                  child: FutureBuilder<String?>(
                    future: _dcDescriptionFuture,
                    builder: (context, snapshot) {
                      if (snapshot.connectionState == ConnectionState.waiting) {
                        return Padding(
                          padding: const EdgeInsets.all(16),
                          child: Center(
                            child: SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(strokeWidth: 2, color: palette.fgSecondary),
                            ),
                          ),
                        );
                      }
                      final desc = snapshot.data;
                      if (desc == null || desc.isEmpty) {
                        return Padding(
                          padding: const EdgeInsets.all(14),
                          child: Text(
                            '—',
                            style: TextStyle(fontSize: 13, color: palette.fgMuted),
                            textAlign: TextAlign.center,
                          ),
                        );
                      }
                      return SingleChildScrollView(
                        padding: const EdgeInsets.all(12),
                        child: SelectableText(
                          desc,
                          style: TextStyle(
                            fontSize: _tagSize.inputFontSize,
                            color: palette.fgPrimary,
                            height: 1.45,
                          ),
                          contextMenuBuilder: (menuContext, editableTextState) {
                            final value = editableTextState.textEditingValue;
                            final rawSelected = value.selection.textInside(value.text);
                            final selectedText = rawSelected.replaceAll(RegExp(r'[\u2068\u2069]'), '').trim();
                            final buttonItems = editableTextState.contextMenuButtonItems;
                            if (selectedText.isEmpty) {
                              return AdaptiveTextSelectionToolbar.buttonItems(
                                anchors: editableTextState.contextMenuAnchors,
                                buttonItems: buttonItems,
                              );
                            }

                            void onTagPressed() {
                              editableTextState.hideToolbar();
                              _prefillInputFromSelection(selectedText);
                            }

                            final totalCount = buttonItems.length + 1;
                            final buttons = <Widget>[
                              TextSelectionToolbarTextButton(
                                padding: TextSelectionToolbarTextButton.getPadding(0, totalCount),
                                onPressed: onTagPressed,
                                alignment: AlignmentDirectional.centerStart,
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    const Icon(AIcons.tag, size: 18),
                                    const SizedBox(width: 4),
                                    Text(l10n.tagPageTitle),
                                  ],
                                ),
                              ),
                              for (var i = 0; i < buttonItems.length; i++)
                                TextSelectionToolbarTextButton(
                                  padding: TextSelectionToolbarTextButton.getPadding(i + 1, totalCount),
                                  onPressed: buttonItems[i].onPressed,
                                  alignment: AlignmentDirectional.centerStart,
                                  child: Text(AdaptiveTextSelectionToolbar.getButtonLabel(context, buttonItems[i])),
                                ),
                            ];
                            return AdaptiveTextSelectionToolbar(
                              anchors: editableTextState.contextMenuAnchors,
                              children: buttons,
                            );
                          },
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildBottomDock(
    BuildContext context, {
    required _ImmersivePalette palette,
    required double bottomSafe,
    required bool keyboardOpen,
  }) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final effectivePoolHeight = keyboardOpen ? min(_dockPoolHeight, 108.0) : _dockPoolHeight;
    final opacityPct = (_dockOpacity * 100).round();
    // Only apply backdrop blur at higher opacities so <= 30% stays crystal clear,
    // and suspend blur briefly during horizontal page transitions / keyboard animation
    // to keep 120Hz scrolling smooth.
    final blurSigma = (settings.enableBlurEffect && !_isPageTransitioning && !keyboardOpen)
        ? (_dockOpacity < 0.45 ? 0.0 : (_dockOpacity < 0.65 ? 5.0 : 10.0))
        : 0.0;

    Widget dockContent = Container(
      decoration: BoxDecoration(
        color: palette.dockBase.withValues(alpha: _dockOpacity),
        border: Border(top: BorderSide(color: palette.divider)),
      ),
      padding: EdgeInsets.only(bottom: bottomSafe),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // Handle + Quick Controls Row
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 5, 8, 2),
            child: Row(
              children: [
                // Reuse newly added delta tags from previous image
                Tooltip(
                  message: l10n.immersiveTaggingReuseAddedTooltip,
                  child: Opacity(
                    opacity: _lastAddedFilters.isNotEmpty ? 1.0 : 0.42,
                    child: _PillButton(
                      icon: AIcons.add,
                      label: _lastAddedFilters.isNotEmpty
                          ? '${l10n.immersiveTaggingReuseAdded} (${_lastAddedFilters.length})'
                          : l10n.immersiveTaggingReuseAdded,
                      palette: palette,
                      onTap: _lastAddedFilters.isNotEmpty ? _applyLastAddedTags : null,
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                // Opacity cycle button (supports 15%, 30%, 50%, 70%, 85%)
                Tooltip(
                  message: l10n.immersiveTaggingOpacityTooltip,
                  child: _PillButton(
                    icon: AIcons.opacity,
                    label: '$opacityPct%',
                    palette: palette,
                    onTap: _cycleOpacity,
                  ),
                ),
                const SizedBox(width: 4),
                // Tag & text size cycle button (S / M / L)
                Tooltip(
                  message: l10n.immersiveTaggingSizeTooltip,
                  child: _PillButton(
                    icon: AIcons.text,
                    label: _tagSize.shortLabel,
                    palette: palette,
                    onTap: _cycleTagSize,
                  ),
                ),
                const SizedBox(width: 4),
                // Fullscreen vs Fit-to-Window toggle button
                Tooltip(
                  message: l10n.immersiveTaggingFitTooltip,
                  child: _PillButton(
                    icon: AIcons.aspectRatioLandscape,
                    label: '',
                    palette: palette,
                    active: _fitImageToWindow,
                    onTap: _toggleFitImage,
                  ),
                ),
                const SizedBox(width: 4),
                // Dublin Core Description overlay toggle button
                _PillButton(
                  icon: AIcons.info,
                  label: 'XMP',
                  palette: palette,
                  active: _showDcDescriptionOverlay,
                  onTap: _toggleDcDescriptionOverlay,
                ),
                // Draggable vertical handle centered between XMP and Peek
                Expanded(
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: _cycleDockHeight,
                    onVerticalDragUpdate: (details) {
                      setState(() {
                        _dockPoolHeight = (_dockPoolHeight - details.delta.dy).clamp(_minPoolHeight, _maxPoolHeight);
                      });
                    },
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      child: Center(
                        child: SizedBox(
                          width: 26,
                          height: 4,
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              color: palette.handleColor,
                              borderRadius: const BorderRadius.all(Radius.circular(4)),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                // Instant Hold-to-Peek button (NO Tooltip popup; closes keyboard immediately!)
                Listener(
                  onPointerDown: (_) {
                    _dismissKeyboard();
                    setState(() => _isPeeking = true);
                    _scheduleViewportPaddingSync();
                  },
                  onPointerUp: (_) {
                    setState(() => _isPeeking = false);
                    _scheduleViewportPaddingSync();
                  },
                  onPointerCancel: (_) {
                    setState(() => _isPeeking = false);
                    _scheduleViewportPaddingSync();
                  },
                  child: _PillButton(
                    icon: AIcons.show,
                    label: '',
                    palette: palette,
                    onTap: null,
                    interactiveLook: true,
                  ),
                ),
              ],
            ),
          ),

          // Input + Action Buttons Row
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 2, 10, 5),
            child: Row(
              children: [
                Expanded(
                  child: SizedBox(
                    height: 36,
                    child: TextField(
                      controller: _newTagTextController,
                      focusNode: _newTagFocusNode,
                      autofocus: false,
                      style: TextStyle(color: palette.fgPrimary, fontSize: _tagSize.inputFontSize),
                      cursorColor: palette.fgPrimary,
                      decoration: InputDecoration(
                        hintText: l10n.tagEditorPageNewTagFieldLabel,
                        hintStyle: TextStyle(color: palette.fgMuted, fontSize: _tagSize.inputFontSize),
                        isDense: true,
                        contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                        filled: true,
                        fillColor: palette.inputFill,
                        border: OutlineInputBorder(
                          borderRadius: const BorderRadius.all(Radius.circular(9)),
                          borderSide: BorderSide(color: palette.pillBorder),
                        ),
                        enabledBorder: OutlineInputBorder(
                          borderRadius: const BorderRadius.all(Radius.circular(9)),
                          borderSide: BorderSide(color: palette.pillBorder),
                        ),
                        focusedBorder: OutlineInputBorder(
                          borderRadius: const BorderRadius.all(Radius.circular(9)),
                          borderSide: BorderSide(color: theme.colorScheme.primary, width: 1.5),
                        ),
                      ),
                      textInputAction: TextInputAction.done,
                      onSubmitted: (newTag) {
                        _addCustomTag(newTag);
                        _newTagFocusNode.requestFocus();
                      },
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                ValueListenableBuilder<TextEditingValue>(
                  valueListenable: _newTagTextController,
                  builder: (context, value, _) {
                    final hasText = value.text.trim().isNotEmpty;
                    return IconButton(
                      visualDensity: VisualDensity.compact,
                      icon: const Icon(AIcons.add, size: 21),
                      color: palette.fgPrimary,
                      disabledColor: palette.fgDisabled,
                      onPressed: hasText ? () => _addCustomTag(_newTagTextController.text) : null,
                      tooltip: l10n.tagEditorPageAddTagTooltip,
                    );
                  },
                ),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  icon: const Icon(AIcons.reset, size: 19),
                  color: palette.fgPrimary,
                  disabledColor: palette.fgDisabled,
                  onPressed: _isModified ? _reset : null,
                  tooltip: l10n.resetTooltip,
                ),
                const SizedBox(width: 2),
                FilledButton.icon(
                  style: FilledButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 7),
                    minimumSize: const Size(0, 34),
                    shape: const RoundedRectangleBorder(
                      borderRadius: BorderRadius.all(Radius.circular(9)),
                    ),
                  ),
                  onPressed: _onSaveAndNext,
                  icon: Icon(_isLastEntry ? AIcons.apply : AIcons.next, size: 17),
                  label: Text(
                    _isLastEntry ? l10n.applyButtonLabel : l10n.nextTooltip,
                    style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                  ),
                ),
              ],
            ),
          ),

          Divider(height: 1, color: palette.divider),

          if (_mergeMode)
            MergeTagsSelectionBar(
              selectedTags: _selectedMergeTags,
              onRemoveTag: _toggleMergeTag,
              onCancel: _exitMergeMode,
              onConfirm: _confirmMergeTags,
              compact: true,
            ),

          // Scrollable Top Tags & Recent Pool (compact chips & smaller text)
          AnimatedContainer(
            duration: ADurations.tagEditorTransition,
            height: effectivePoolHeight,
            width: double.infinity,
            child: ValueListenableBuilder<TextEditingValue>(
              valueListenable: _newTagTextController,
              builder: (context, value, _) {
                final upQuery = value.text.trim().toUpperCase();
                bool matches(CollectionFilter f) => upQuery.isEmpty || f.getLabel(context).toUpperCase().contains(upQuery);
                final topTagFilters = _topTags.where(matches).take(30).toList();
                final recentFilters = settings.recentTags.where(matches).take(50).toList();

                return SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(10, 6, 10, 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (topTagFilters.isNotEmpty) ...[
                        _buildTopTagsSection(
                          context,
                          title: l10n.statsTopTagsSectionTitle,
                          filters: topTagFilters,
                          palette: palette,
                          forceExpanded: upQuery.isNotEmpty,
                        ),
                        const SizedBox(height: 8),
                      ],
                      if (recentFilters.isNotEmpty) ...[
                        Text(
                          l10n.tagEditorSectionRecent,
                          style: TextStyle(fontSize: _tagSize.sectionFontSize, fontWeight: FontWeight.w600, color: palette.fgSecondary),
                        ),
                        const SizedBox(height: 5),
                        _buildTagWrap(recentFilters, palette),
                      ],
                    ],
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );

    return ClipRRect(
      borderRadius: const BorderRadius.vertical(top: Radius.circular(16)),
      child: BackdropFilter(
        enabled: blurSigma > 0,
        filter: ImageFilter.blur(sigmaX: blurSigma, sigmaY: blurSigma),
        child: dockContent,
      ),
    );
  }

  Widget _buildTopTagsSection(
    BuildContext context, {
    required String title,
    required List<CollectionFilter> filters,
    required _ImmersivePalette palette,
    required bool forceExpanded,
  }) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final twoRowCount = _countItemsFittingRows(
          context: context,
          filters: filters,
          maxWidth: constraints.maxWidth,
          maxRows: 2,
        );
        final hasOverflow = twoRowCount < filters.length;
        final isExpanded = forceExpanded || _topTagsExpanded || !hasOverflow;
        final visibleFilters = isExpanded ? filters : filters.take(twoRowCount).toList();

        final canMerge = context.read<CollectionSource?>() != null;
        final highlightMerge = filters.length >= 2;
        final primary = Theme.of(context).colorScheme.primary;

        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Text(
                  title,
                  style: TextStyle(fontSize: _tagSize.sectionFontSize, fontWeight: FontWeight.w600, color: palette.fgSecondary),
                ),
                const Spacer(),
                if (canMerge && !_mergeMode)
                  InkWell(
                    onTap: _enterMergeMode,
                    borderRadius: const BorderRadius.all(Radius.circular(10)),
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                      decoration: BoxDecoration(
                        color: highlightMerge ? primary.withValues(alpha: 0.16) : Colors.transparent,
                        borderRadius: const BorderRadius.all(Radius.circular(10)),
                        border: Border.all(
                          color: highlightMerge ? primary.withValues(alpha: 0.5) : palette.pillBorder,
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            AIcons.merge,
                            size: 12.5,
                            color: highlightMerge ? primary : palette.fgSecondary,
                          ),
                          const SizedBox(width: 3),
                          Text(
                            context.l10n.mergeTagsActionLabel,
                            style: TextStyle(
                              fontSize: _tagSize.sectionFontSize,
                              fontWeight: FontWeight.w500,
                              color: highlightMerge ? primary : palette.fgSecondary,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                if (hasOverflow && !forceExpanded) ...[
                  const SizedBox(width: 4),
                  InkWell(
                    onTap: () => setState(() => _topTagsExpanded = !_topTagsExpanded),
                    borderRadius: const BorderRadius.all(Radius.circular(10)),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                      child: Icon(
                        _topTagsExpanded ? AIcons.collapse : AIcons.expand,
                        size: 16,
                        color: palette.fgSecondary,
                      ),
                    ),
                  ),
                ],
              ],
            ),
            const SizedBox(height: 5),
            _buildTagWrap(visibleFilters, palette),
          ],
        );
      },
    );
  }

  int _countItemsFittingRows({
    required BuildContext context,
    required List<CollectionFilter> filters,
    required double maxWidth,
    required int maxRows,
  }) {
    if (filters.isEmpty || maxWidth <= 0) return 0;
    final textDirection = Directionality.of(context);
    final textScaler = MediaQuery.textScalerOf(context);
    final cacheKey = (
      filters.length,
      filters.first.key,
      filters.last.key,
      maxWidth.round(),
      maxRows,
      _tagSize,
      textDirection,
      textScaler,
    );
    if (_cachedFittingKey == cacheKey && _cachedFittingCount != null) {
      return _cachedFittingCount!;
    }
    final textStyle = TextStyle(
      fontSize: _tagSize.poolFontSize,
      fontWeight: FontWeight.w500,
      height: 1.2,
    );
    final extraChipWidth = _tagSize.poolHPad * 2 + _tagSize.poolBorderWidth * 2 + 2;
    final spacing = _tagSize.spacing;

    var row = 1;
    var rowWidth = 0.0;
    var count = 0;

    for (final filter in filters) {
      final tp = TextPainter(
        text: TextSpan(text: filter.getLabel(context), style: textStyle),
        maxLines: 1,
        textDirection: textDirection,
        textScaler: textScaler,
      )..layout();
      final chipWidth = min(maxWidth, tp.width + extraChipWidth);
      tp.dispose();

      if (rowWidth > 0 && rowWidth + spacing + chipWidth > maxWidth) {
        row++;
        if (row > maxRows) break;
        rowWidth = chipWidth;
      } else {
        rowWidth = rowWidth == 0 ? chipWidth : rowWidth + spacing + chipWidth;
      }
      count++;
    }
    final result = max(1, count);
    _cachedFittingKey = cacheKey;
    _cachedFittingCount = result;
    return result;
  }

  Widget _buildTagWrap(List<CollectionFilter> filters, _ImmersivePalette palette) {
    final canMerge = context.read<CollectionSource?>() != null;
    final primary = Theme.of(context).colorScheme.primary;
    return Wrap(
      spacing: _tagSize.spacing,
      runSpacing: _tagSize.spacing,
      children: filters.map((filter) {
        final selectedInDraft = _draftFilters.contains(filter);
        final isTagFilter = filter is TagFilter;
        final isMergeSelected = _mergeMode && isTagFilter && _selectedMergeTags.contains(filter.tag);
        return Opacity(
          opacity: (!_mergeMode && selectedInDraft) ? 0.48 : 1.0,
          child: _ImmersiveTagChip(
            key: Key('imm-pool-${filter.key}'),
            filter: filter,
            fontSize: _tagSize.poolFontSize,
            horizontalPadding: _tagSize.poolHPad,
            verticalPadding: _tagSize.poolVPad,
            borderWidth: isMergeSelected ? _tagSize.poolBorderWidth + 0.5 : _tagSize.poolBorderWidth,
            removeIconSize: _tagSize.removeIconSize,
            background: isMergeSelected
                ? primary.withValues(alpha: 0.25)
                : (selectedInDraft ? palette.poolChipSelectedFill : palette.poolChipFill),
            textColor: palette.fgPrimary,
            removeIconColor: palette.fgSecondary,
            showRemoveIcon: false,
            mergeSelected: _mergeMode && isTagFilter ? isMergeSelected : null,
            onTap: () {
              if (_mergeMode && isTagFilter) {
                _toggleMergeTag(filter.tag);
              } else {
                _togglePoolTag(filter);
              }
            },
            onLongPress: canMerge && isTagFilter ? () => _onPoolTagLongPress(filter.tag) : null,
          ),
        );
      }).toList(),
    );
  }
}

enum _ImmersiveTagSize {
  small(
    shortLabel: 'S',
    poolFontSize: 11.5,
    poolHPad: 8.5,
    poolVPad: 3.5,
    poolBorderWidth: 1.3,
    topFontSize: 12.0,
    topHPad: 9.0,
    topVPad: 4.0,
    topBorderWidth: 1.4,
    removeIconSize: 13.0,
    sectionFontSize: 10.5,
    inputFontSize: 12.5,
    spacing: 5.0,
    topMaxHeight: 76.0,
  ),
  medium(
    shortLabel: 'M',
    poolFontSize: 12.8,
    poolHPad: 10.5,
    poolVPad: 5.5,
    poolBorderWidth: 1.6,
    topFontSize: 13.0,
    topHPad: 10.5,
    topVPad: 5.5,
    topBorderWidth: 1.6,
    removeIconSize: 14.5,
    sectionFontSize: 11.5,
    inputFontSize: 13.5,
    spacing: 6.0,
    topMaxHeight: 88.0,
  ),
  large(
    shortLabel: 'L',
    poolFontSize: 14.0,
    poolHPad: 13.0,
    poolVPad: 8.0,
    poolBorderWidth: 1.9,
    topFontSize: 14.0,
    topHPad: 13.0,
    topVPad: 8.0,
    topBorderWidth: 1.9,
    removeIconSize: 16.0,
    sectionFontSize: 12.5,
    inputFontSize: 14.5,
    spacing: 7.0,
    topMaxHeight: 104.0,
  );

  final String shortLabel;
  final double poolFontSize;
  final double poolHPad;
  final double poolVPad;
  final double poolBorderWidth;
  final double topFontSize;
  final double topHPad;
  final double topVPad;
  final double topBorderWidth;
  final double removeIconSize;
  final double sectionFontSize;
  final double inputFontSize;
  final double spacing;
  final double topMaxHeight;

  new({
    required this.shortLabel,
    required this.poolFontSize,
    required this.poolHPad,
    required this.poolVPad,
    required this.poolBorderWidth,
    required this.topFontSize,
    required this.topHPad,
    required this.topVPad,
    required this.topBorderWidth,
    required this.removeIconSize,
    required this.sectionFontSize,
    required this.inputFontSize,
    required this.spacing,
    required this.topMaxHeight,
  });
}

class _ImmersivePalette {
  final Color dockBase;
  final Color topGradientStart;
  final Color topGradientMid;
  final Color fgPrimary;
  final Color fgSecondary;
  final Color fgMuted;
  final Color fgDisabled;
  final Color divider;
  final Color handleColor;
  final Color badgeFill;
  final Color pillFill;
  final Color pillDisabledFill;
  final Color pillBorder;
  final Color inputFill;
  final Color topChipFill;
  final Color poolChipFill;
  final Color poolChipSelectedFill;
  final Color unsavedFill;
  final Color unsavedBorder;
  final Color unsavedText;

  const new({
    required this.dockBase,
    required this.topGradientStart,
    required this.topGradientMid,
    required this.fgPrimary,
    required this.fgSecondary,
    required this.fgMuted,
    required this.fgDisabled,
    required this.divider,
    required this.handleColor,
    required this.badgeFill,
    required this.pillFill,
    required this.pillDisabledFill,
    required this.pillBorder,
    required this.inputFill,
    required this.topChipFill,
    required this.poolChipFill,
    required this.poolChipSelectedFill,
    required this.unsavedFill,
    required this.unsavedBorder,
    required this.unsavedText,
  });

  static const dark = _ImmersivePalette(
    dockBase: Color(0xFF14141A),
    topGradientStart: Color(0xC7000000),
    topGradientMid: Color(0x6B000000),
    fgPrimary: Colors.white,
    fgSecondary: Colors.white70,
    fgMuted: Colors.white54,
    fgDisabled: Colors.white38,
    divider: Colors.white12,
    handleColor: Colors.white38,
    badgeFill: Color(0x8C000000),
    pillFill: Color(0x24FFFFFF),
    pillDisabledFill: Color(0x12FFFFFF),
    pillBorder: Colors.white24,
    inputFill: Color(0x1FFFFFFF),
    topChipFill: Color(0x8F000000),
    poolChipFill: Color(0x6B000000),
    poolChipSelectedFill: Color(0x29FFFFFF),
    unsavedFill: Color(0x40FFC107),
    unsavedBorder: Color(0x99FFD740),
    unsavedText: Colors.amberAccent,
  );

  static const light = _ImmersivePalette(
    dockBase: Color(0xFFF5F5F9),
    topGradientStart: Color(0xE0FFFFFF),
    topGradientMid: Color(0x80FFFFFF),
    fgPrimary: Color(0xDE000000),
    fgSecondary: Color(0x99000000),
    fgMuted: Color(0x73000000),
    fgDisabled: Color(0x42000000),
    divider: Color(0x1F000000),
    handleColor: Color(0x42000000),
    badgeFill: Color(0xD9FFFFFF),
    pillFill: Color(0xCCFFFFFF),
    pillDisabledFill: Color(0x66FFFFFF),
    pillBorder: Color(0x33000000),
    inputFill: Color(0xD9FFFFFF),
    topChipFill: Color(0xE0FFFFFF),
    poolChipFill: Color(0xD9FFFFFF),
    poolChipSelectedFill: Color(0x24000000),
    unsavedFill: Color(0x33F59E0B),
    unsavedBorder: Color(0x99D97706),
    unsavedText: Color(0xFFB45309),
  );
}

/// Compact, high-contrast tag chip that preserves Aves filter outline colors
/// and adapts cleanly to both dark and light viewer canvases.
class _ImmersiveTagChip extends StatefulWidget {
  final CollectionFilter filter;
  final double fontSize;
  final double horizontalPadding;
  final double verticalPadding;
  final double borderWidth;
  final double removeIconSize;
  final Color background;
  final Color textColor;
  final Color removeIconColor;
  final bool showRemoveIcon;
  final bool? mergeSelected;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;

  const new({
    super.key,
    required this.filter,
    required this.fontSize,
    required this.horizontalPadding,
    required this.verticalPadding,
    required this.borderWidth,
    required this.removeIconSize,
    required this.background,
    required this.textColor,
    required this.removeIconColor,
    required this.showRemoveIcon,
    this.mergeSelected,
    required this.onTap,
    this.onLongPress,
  });

  @override
  State<_ImmersiveTagChip> createState() => _ImmersiveTagChipState();
}

class _ImmersiveTagChipState extends State<_ImmersiveTagChip> {
  Future<Color>? _colorFuture;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _colorFuture = widget.filter.color(context);
  }

  @override
  void didUpdateWidget(covariant _ImmersiveTagChip oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.filter != widget.filter) {
      _colorFuture = widget.filter.color(context);
    }
  }

  @override
  Widget build(BuildContext context) {
    final fallbackColor = context.read<AvesColorsData>().neutral;
    final label = widget.filter.getLabel(context);

    return FutureBuilder<Color>(
      future: _colorFuture,
      builder: (context, snapshot) {
        final primary = Theme.of(context).colorScheme.primary;
        final outlineColor = widget.mergeSelected == true ? primary : (snapshot.data ?? fallbackColor);
        return Material(
          color: widget.background,
          shape: StadiumBorder(
            side: BorderSide(color: outlineColor, width: widget.borderWidth),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: widget.onTap,
            onLongPress: widget.onLongPress,
            child: Padding(
              padding: EdgeInsets.symmetric(
                horizontal: widget.horizontalPadding,
                vertical: widget.verticalPadding,
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (widget.mergeSelected != null) ...[
                    Icon(
                      widget.mergeSelected! ? AIcons.selected : AIcons.unselected,
                      size: widget.removeIconSize,
                      color: widget.mergeSelected! ? primary : widget.removeIconColor,
                    ),
                    const SizedBox(width: 4),
                  ],
                  Flexible(
                    child: Text(
                      label,
                      style: TextStyle(
                        fontSize: widget.fontSize,
                        color: widget.textColor,
                        fontWeight: FontWeight.w500,
                        height: 1.2,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (widget.showRemoveIcon) ...[
                    const SizedBox(width: 4),
                    Icon(AIcons.clear, size: widget.removeIconSize, color: widget.removeIconColor),
                  ],
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _PillButton extends StatelessWidget {
  final IconData icon;
  final String label;
  final _ImmersivePalette palette;
  final VoidCallback? onTap;
  final bool interactiveLook;
  final bool active;

  const new({
    required this.icon,
    required this.label,
    required this.palette,
    required this.onTap,
    this.interactiveLook = false,
    this.active = false,
  });

  @override
  Widget build(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    final child = Container(
      padding: EdgeInsets.symmetric(horizontal: label.isEmpty ? 7 : 8, vertical: 3.5),
      decoration: BoxDecoration(
        color: active
            ? primary.withValues(alpha: 0.28)
            : (onTap != null || interactiveLook)
            ? palette.pillFill
            : palette.pillDisabledFill,
        borderRadius: const BorderRadius.all(Radius.circular(11)),
        border: Border.all(color: active ? primary : palette.pillBorder),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 13.5, color: palette.fgPrimary),
          if (label.isNotEmpty) ...[
            const SizedBox(width: 3.5),
            Text(
              label,
              style: TextStyle(fontSize: 11, fontWeight: FontWeight.w500, color: palette.fgPrimary),
            ),
          ],
        ],
      ),
    );
    if (onTap == null) return child;
    return InkWell(
      onTap: onTap,
      borderRadius: const BorderRadius.all(Radius.circular(11)),
      child: child,
    );
  }
}
