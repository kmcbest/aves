import 'package:aves/model/entry/entry.dart';
import 'package:aves/model/filters/covered/tag.dart';
import 'package:aves/model/filters/filters.dart';
import 'package:aves/model/filters/placeholder.dart';
import 'package:aves/model/settings/settings.dart';
import 'package:aves/model/source/collection_source.dart';
import 'package:aves/theme/durations.dart';
import 'package:aves/theme/icons.dart';
import 'package:aves/theme/themes.dart';
import 'package:aves/widgets/common/basic/divider.dart';
import 'package:aves/widgets/common/basic/scaffold.dart';
import 'package:aves/widgets/common/expandable_filter_row.dart';
import 'package:aves/widgets/common/extensions/build_context.dart';
import 'package:aves/widgets/common/identity/aves_filter_chip.dart';
import 'package:aves/widgets/dialogs/aves_confirmation_dialog.dart';
import 'package:aves/widgets/dialogs/filter_editors/merge_tags_dialog.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

@immutable
class TagEditorResult {
  final Map<AvesEntry, Set<CollectionFilter>> filtersByEntry;
  final bool goToNext;

  const new({
    required this.filtersByEntry,
    this.goToNext = false,
  });
}

class TagEditorPage extends StatefulWidget {
  static const routeName = '/info/tag_editor';

  final Map<AvesEntry, Set<TagFilter>> tagsByEntry;
  final String? initialText;

  const new({
    super.key,
    required this.tagsByEntry,
    this.initialText,
  });

  @override
  State<TagEditorPage> createState() => _TagEditorPageState();
}

class _TagEditorPageState extends State<TagEditorPage> {
  final TextEditingController _newTagTextController = TextEditingController();
  final FocusNode _newTagTextFocusNode = FocusNode();
  final ValueNotifier<String?> _expandedSectionNotifier = ValueNotifier(null);
  late final Map<AvesEntry, Set<CollectionFilter>> filtersByEntry;
  List<CollectionFilter> _topTags = [];
  final List<CollectionFilter> _userAddedFilters = [];
  bool _mergeMode = false;
  final Set<String> _selectedMergeTags = {};

  static final List<PlaceholderFilter> _placeholders = [
    PlaceholderFilter.country,
    PlaceholderFilter.state,
    PlaceholderFilter.place,
  ];

  @override
  void initState() {
    super.initState();
    filtersByEntry = widget.tagsByEntry.map((key, value) => MapEntry(key, value.cast<CollectionFilter>().toSet()));
    _expandedSectionNotifier.value = settings.tagEditorExpandedSection;
    _expandedSectionNotifier.addListener(() => settings.tagEditorExpandedSection = _expandedSectionNotifier.value);
    _initTopTags();
    final initialText = widget.initialText;
    if (initialText != null && initialText.isNotEmpty) {
      _newTagTextController.value = TextEditingValue(
        text: initialText,
        selection: TextSelection.collapsed(offset: initialText.length),
      );
    }
  }

  @override
  void dispose() {
    final source = context.read<CollectionSource?>();
    settings.removeObsoleteRecentTags(source);
    _newTagTextController.dispose();
    _newTagTextFocusNode.dispose();
    _expandedSectionNotifier.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final showCount = filtersByEntry.length > 1;
    final Map<CollectionFilter, int> entryCountByTag = {};
    filtersByEntry.entries.forEach((kv) {
      kv.value.forEach((tag) => entryCountByTag[tag] = (entryCountByTag[tag] ?? 0) + 1);
    });
    List<MapEntry<CollectionFilter, int>> sortedTags = _sortCurrentTags(entryCountByTag);

    final untaggedColor = Themes.backgroundTextColor(context);
    final source = context.read<CollectionSource?>();
    final canMerge = source != null;

    return PopScope(
      canPop: !_mergeMode && !_isModified,
      onPopInvokedWithResult: (didPop, result) async {
        if (didPop) return;

        if (_mergeMode) {
          _exitMergeMode();
          return;
        }

        final NavigatorState navigator = Navigator.of(context);
        if (await showConfirmationDialog(
          context: context,
          message: context.l10n.tagEditorDiscardDialogMessage,
        )) {
          navigator.pop();
        }
      },
      child: AvesScaffold(
        appBar: AppBar(
          title: Text(l10n.tagEditorPageTitle),
          actions: [
            if (canMerge)
              IconButton(
                icon: Icon(
                  AIcons.merge,
                  color: _mergeMode ? Theme.of(context).colorScheme.primary : null,
                ),
                onPressed: _toggleMergeMode,
                tooltip: l10n.mergeTagsTooltip,
              ),
            IconButton(
              icon: const Icon(AIcons.reset),
              onPressed: _reset,
              tooltip: l10n.resetTooltip,
            ),
            IconButton(
              icon: const Icon(AIcons.apply),
              onPressed: () => Navigator.maybeOf(context)?.pop<TagEditorResult>(TagEditorResult(filtersByEntry: filtersByEntry, goToNext: false)),
              tooltip: l10n.saveTooltip,
            ),
            const SizedBox(width: 16),
          ],
        ),
        body: SafeArea(
          child: ValueListenableBuilder<String?>(
            valueListenable: _expandedSectionNotifier,
            builder: (context, expandedSection, child) {
              return ValueListenableBuilder<TextEditingValue>(
                valueListenable: _newTagTextController,
                builder: (context, value, child) {
                  final upQuery = value.text.trim().toUpperCase();
                  bool containQuery(CollectionFilter v) => v.getLabel(context).toUpperCase().contains(upQuery);
                  final recentFilters = settings.recentTags.where(containQuery).toList();
                  final topTagFilters = _topTags.where(containQuery).toList();
                  final placeholderFilters = _placeholders.where(containQuery).toList();
                  return ListView(
                    children: [
                      Padding(
                        padding: const EdgeInsetsDirectional.only(start: 8, end: 16),
                        child: Row(
                          crossAxisAlignment: .end,
                          children: [
                            Expanded(
                              child: TextField(
                                controller: _newTagTextController,
                                focusNode: _newTagTextFocusNode,
                                decoration: InputDecoration(
                                  labelText: l10n.tagEditorPageNewTagFieldLabel,
                                ),
                                autofocus: true,
                                onSubmitted: (newTag) {
                                  _addCustomTag(newTag);
                                  _newTagTextFocusNode.requestFocus();
                                },
                              ),
                            ),
                            ValueListenableBuilder<TextEditingValue>(
                              valueListenable: _newTagTextController,
                              builder: (context, value, child) {
                                return IconButton(
                                  icon: const Icon(AIcons.add),
                                  onPressed: value.text.trim().isEmpty ? null : () => _addCustomTag(_newTagTextController.text),
                                  tooltip: l10n.tagEditorPageAddTagTooltip,
                                );
                              },
                            ),
                            Selector<Settings, bool>(
                              selector: (context, s) => s.tagEditorCurrentFilterSectionExpanded,
                              builder: (context, isExpanded, child) {
                                return IconButton(
                                  icon: Icon(isExpanded ? AIcons.collapse : AIcons.expand),
                                  onPressed: sortedTags.isEmpty ? null : () => settings.tagEditorCurrentFilterSectionExpanded = !isExpanded,
                                  tooltip: isExpanded ? MaterialLocalizations.of(context).expandedIconTapHint : MaterialLocalizations.of(context).collapsedIconTapHint,
                                );
                              },
                            ),
                          ],
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 16),
                        child: AnimatedCrossFade(
                          firstChild: ConstrainedBox(
                            constraints: const BoxConstraints(minHeight: AvesFilterChip.minChipHeight),
                            child: Center(
                              child: Row(
                                mainAxisSize: .min,
                                children: [
                                  Icon(AIcons.tagUntagged, color: untaggedColor),
                                  const SizedBox(width: 8),
                                  Text(
                                    l10n.filterNoTagLabel,
                                    style: TextStyle(color: untaggedColor),
                                  ),
                                ],
                              ),
                            ),
                          ),
                          secondChild: ExpandableFilterRow(
                            filters: sortedTags.map((kv) => kv.key).toList(),
                            isExpanded: context.select<Settings, bool>((v) => v.tagEditorCurrentFilterSectionExpanded),
                            showGenericIcon: false,
                            leadingBuilder: showCount
                                ? (filter) => _TagCount(
                                    count: sortedTags.firstWhere((kv) => kv.key == filter).value,
                                  )
                                : null,
                            onTap: (filter) {
                              if (filtersByEntry.keys.length > 1) {
                                // for multiple entries, set tag for all of them
                                filtersByEntry.forEach((entry, filters) => filters.add(filter));
                                setState(() {});
                              } else {
                                // for single entry, remove tag (like pressing on the remove icon)
                                _removeTag(filter);
                              }
                            },
                            onRemove: _removeTag,
                            onLongPress: null,
                          ),
                          crossFadeState: sortedTags.isEmpty ? CrossFadeState.showFirst : CrossFadeState.showSecond,
                          duration: ADurations.tagEditorTransition,
                        ),
                      ),
                      if (filtersByEntry.length == 1)
                        Row(
                          children: [
                            const Expanded(child: ThinDivider()),
                            Padding(
                              padding: const EdgeInsetsDirectional.only(end: 4),
                              child: IconButton(
                                icon: const Icon(AIcons.next),
                                onPressed: () => Navigator.maybeOf(context)?.pop<TagEditorResult>(TagEditorResult(filtersByEntry: filtersByEntry, goToNext: true)),
                                tooltip: l10n.nextTooltip,
                              ),
                            ),
                          ],
                        )
                      else
                        const ThinDivider(),
                      if (_mergeMode)
                        MergeTagsSelectionBar(
                          selectedTags: _selectedMergeTags,
                          onRemoveTag: _toggleMergeTag,
                          onCancel: _exitMergeMode,
                          onConfirm: _confirmMergeTags,
                        ),
                      _FilterRow(
                        title: l10n.statsTopTagsSectionTitle,
                        filters: topTagFilters,
                        expandedNotifier: _expandedSectionNotifier,
                        leadingBuilder: _mergeMode ? _buildMergeLeading : null,
                        headerAction: (canMerge && !_mergeMode && topTagFilters.length >= 2)
                            ? IconButton(
                                icon: Icon(AIcons.merge, color: Theme.of(context).colorScheme.primary),
                                onPressed: _toggleMergeMode,
                                tooltip: l10n.mergeTagsTooltip,
                              )
                            : null,
                        onTap: _onCandidateTap,
                        onLongPress: canMerge ? _onCandidateLongPress : null,
                      ),
                      _FilterRow(
                        title: l10n.tagEditorSectionRecent,
                        filters: recentFilters,
                        expandedNotifier: _expandedSectionNotifier,
                        leadingBuilder: _mergeMode ? _buildMergeLeading : null,
                        onTap: _onCandidateTap,
                        onLongPress: canMerge ? _onCandidateLongPress : null,
                      ),
                      _FilterRow(
                        title: l10n.tagEditorSectionPlaceholders,
                        filters: placeholderFilters,
                        expandedNotifier: _expandedSectionNotifier,
                        onTap: _addTag,
                      ),
                    ],
                  );
                },
              );
            },
          ),
        ),
      ),
    );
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

  List<MapEntry<CollectionFilter, int>> _sortCurrentTags(Map<CollectionFilter, int> entryCountByTag) {
    return entryCountByTag.entries.toList()..sort((kv1, kv2) {
      final filter1 = kv1.key;
      final filter2 = kv2.key;

      final recent1 = _userAddedFilters.indexOf(filter1);
      final recent2 = _userAddedFilters.indexOf(filter2);
      var c = recent2.compareTo(recent1);
      if (c != 0) return c;

      final count1 = kv1.value;
      final count2 = kv2.value;
      c = count2.compareTo(count1);
      if (c != 0) return c;

      return filter1.compareTo(filter2);
    });
  }

  bool get _isModified {
    for (final kv in filtersByEntry.entries) {
      final oldFilters = kv.key.tags.map(TagFilter.new).toSet();
      final newFilters = kv.value;
      if (newFilters.length != oldFilters.length || !newFilters.containsAll(oldFilters)) return true;
    }
    return false;
  }

  void _reset() {
    _userAddedFilters.clear();
    filtersByEntry.forEach((entry, tags) {
      final originalFilters = entry.tags.map(TagFilter.new).toSet();
      tags
        ..clear()
        ..addAll(originalFilters);
    });
    setState(() {});
  }

  void _addCustomTag(String newTag) {
    newTag = newTag.trim();
    if (newTag.isNotEmpty) {
      _addTag(TagFilter(newTag));
    }
  }

  void _addTag(CollectionFilter filter) {
    settings.recentTags = settings.recentTags
      ..remove(filter)
      ..insert(0, filter);
    _userAddedFilters
      ..remove(filter)
      ..add(filter);
    filtersByEntry.forEach((entry, tags) => tags.add(filter));
    _newTagTextController.clear();
    setState(() {});
  }

  void _removeTag(CollectionFilter filter) {
    _userAddedFilters.remove(filter);
    filtersByEntry.forEach((entry, filters) => filters.remove(filter));
    setState(() {});
  }

  void _toggleMergeMode() {
    setState(() {
      _mergeMode = !_mergeMode;
      if (!_mergeMode) {
        _selectedMergeTags.clear();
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

  void _onCandidateTap(CollectionFilter filter) {
    if (_mergeMode && filter is TagFilter) {
      _toggleMergeTag(filter.tag);
    } else {
      _addTag(filter);
    }
  }

  void _onCandidateLongPress(BuildContext context, CollectionFilter filter, Offset tapPosition) {
    if (filter is! TagFilter) return;
    HapticFeedback.selectionClick();
    setState(() {
      _mergeMode = true;
      _selectedMergeTags.add(filter.tag);
    });
  }

  Widget? _buildMergeLeading(CollectionFilter filter) {
    if (filter is! TagFilter) return null;
    final selected = _selectedMergeTags.contains(filter.tag);
    return Icon(
      selected ? AIcons.selected : AIcons.unselected,
      size: 18,
      color: selected ? Theme.of(context).colorScheme.primary : null,
    );
  }

  Future<void> _confirmMergeTags() async {
    final source = context.read<CollectionSource?>();
    if (source == null || _selectedMergeTags.length < 2) return;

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

    for (final entryFilters in filtersByEntry.values) {
      final hadReplaced = entryFilters.any((f) => f is TagFilter && tagsToReplace.contains(f.tag));
      if (hadReplaced) {
        entryFilters.removeWhere((f) => f is TagFilter && tagsToReplace.contains(f.tag));
        entryFilters.add(targetFilter);
      }
      if (result.applyToCurrent) {
        entryFilters.add(targetFilter);
      }
    }
    _userAddedFilters.removeWhere((f) => f is TagFilter && tagsToReplace.contains(f.tag));
    if (result.applyToCurrent && !_userAddedFilters.contains(targetFilter)) {
      _userAddedFilters.add(targetFilter);
    }

    setState(() {
      _topTags = source.topTagFilters;
      _mergeMode = false;
      _selectedMergeTags.clear();
    });
  }
}

class _FilterRow extends StatelessWidget {
  final String title;
  final List<CollectionFilter> filters;
  final ValueNotifier<String?> expandedNotifier;
  final Widget? Function(CollectionFilter)? leadingBuilder;
  final Widget? headerAction;
  final void Function(CollectionFilter filter) onTap;
  final OffsetFilterCallback? onLongPress;

  const new({
    required this.title,
    required this.filters,
    required this.expandedNotifier,
    this.leadingBuilder,
    this.headerAction,
    required this.onTap,
    this.onLongPress,
  });

  @override
  Widget build(BuildContext context) {
    return filters.isEmpty
        ? const SizedBox()
        : TitledExpandableFilterRow(
            title: title,
            filters: filters,
            expandedNotifier: expandedNotifier,
            showGenericIcon: false,
            leadingBuilder: leadingBuilder,
            headerAction: headerAction,
            onTap: onTap,
            onLongPress: onLongPress,
          );
  }
}

class _TagCount extends StatelessWidget {
  final int count;

  const new({
    required this.count,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 2, horizontal: 6),
      decoration: BoxDecoration(
        border: Border.fromBorderSide(
          BorderSide(
            color: DefaultTextStyle.of(context).style.color!,
          ),
        ),
        borderRadius: const BorderRadius.all(Radius.circular(123)),
      ),
      child: Text(
        '$count',
        style: const TextStyle(fontSize: AvesFilterChip.fontSize),
      ),
    );
  }
}
