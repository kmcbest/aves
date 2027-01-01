import 'package:aves/model/entry/entry.dart';
import 'package:aves/model/filters/covered/tag.dart';
import 'package:aves/model/filters/filters.dart';
import 'package:aves/model/settings/settings.dart';
import 'package:aves/model/source/collection_source.dart';
import 'package:aves/theme/icons.dart';
import 'package:aves/widgets/collection/entry_set_action_delegate.dart';
import 'package:aves/widgets/common/extensions/build_context.dart';
import 'package:aves/widgets/dialogs/aves_dialog.dart';
import 'package:material_ui/material_ui.dart';

@immutable
class MergeTagsResult {
  final String targetTag;
  final bool applyToCurrent;

  const new({
    required this.targetTag,
    required this.applyToCurrent,
  });
}

Future<MergeTagsResult?> showAndExecuteMergeTags(
  BuildContext context, {
  required CollectionSource source,
  required Set<String> selectedTags,
  bool showApplyToCurrent = true,
}) async {
  if (selectedTags.length < 2) return null;

  final result = await showAvesDialog<MergeTagsResult>(
    context: context,
    builder: (context) => MergeTagsDialog(
      source: source,
      selectedTags: selectedTags,
      showApplyToCurrent: showApplyToCurrent,
    ),
    routeSettings: const RouteSettings(name: MergeTagsDialog.routeName),
  );
  if (result == null || !context.mounted) return null;

  final targetTag = result.targetTag;
  final tagsToReplace = selectedTags.where((t) => t != targetTag).toSet();
  if (tagsToReplace.isNotEmpty) {
    final todoEntries = <AvesEntry>{};
    for (final entry in source.visibleEntries) {
      if (entry.tags.any(tagsToReplace.contains)) {
        todoEntries.add(entry);
      }
    }

    if (todoEntries.isNotEmpty) {
      final newTagsByEntry = Map<AvesEntry, Set<String>>.fromEntries(
        todoEntries.map((entry) {
          final newTags = Set<String>.of(entry.tags)
            ..removeAll(tagsToReplace)
            ..add(targetTag);
          return MapEntry(entry, newTags);
        }),
      );
      await EntrySetActionDelegate().doEditTags(context, newTagsByEntry);
    }

    // Update recent tags to replace merged-away tags with targetTag without duplicates
    final updatedRecent = <CollectionFilter>[];
    final targetFilter = TagFilter(targetTag);
    for (final f in settings.recentTags) {
      if (f is TagFilter && tagsToReplace.contains(f.tag)) {
        if (!updatedRecent.contains(targetFilter)) {
          updatedRecent.add(targetFilter);
        }
      } else if (!updatedRecent.contains(f)) {
        updatedRecent.add(f);
      }
    }
    settings.recentTags = updatedRecent;
  }

  return result;
}

class MergeTagsDialog extends StatefulWidget {
  static const routeName = '/dialog/merge_tags';

  final CollectionSource source;
  final Set<String> selectedTags;
  final bool showApplyToCurrent;

  const new({
    super.key,
    required this.source,
    required this.selectedTags,
    this.showApplyToCurrent = true,
  });

  @override
  State<MergeTagsDialog> createState() => _MergeTagsDialogState();
}

class _MergeTagsDialogState extends State<MergeTagsDialog> {
  static const String _customSentinel = '\u0000__custom__';

  late final List<MapEntry<String, int>> _sortedTagCounts;
  late String _selectedOption;
  final TextEditingController _customController = TextEditingController();
  final FocusNode _customFocusNode = FocusNode();
  bool _applyToCurrent = true;

  @override
  void initState() {
    super.initState();
    _sortedTagCounts = widget.selectedTags
        .map((tag) => MapEntry(tag, widget.source.tagEntryCount(TagFilter(tag))))
        .toList()
      ..sort((a, b) {
        final c = b.value.compareTo(a.value);
        return c != 0 ? c : a.key.compareTo(b.key);
      });
    _selectedOption = _sortedTagCounts.first.key;
  }

  @override
  void dispose() {
    _customController.dispose();
    _customFocusNode.dispose();
    super.dispose();
  }

  bool get _isCustom => _selectedOption == _customSentinel;

  String get _effectiveTarget => _isCustom ? _customController.text.trim() : _selectedOption;

  int _computeEntriesToModify(String targetTag) {
    if (targetTag.isEmpty) return 0;
    final tagsToReplace = widget.selectedTags.where((t) => t != targetTag).toSet();
    if (tagsToReplace.isEmpty) return 0;
    var count = 0;
    for (final entry in widget.source.visibleEntries) {
      if (entry.tags.any(tagsToReplace.contains)) {
        count++;
      }
    }
    return count;
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final target = _effectiveTarget;
    final isValid = target.isNotEmpty;
    final modifyCount = _computeEntriesToModify(target);

    final int existingOutsideCount = (_isCustom && target.isNotEmpty && !widget.selectedTags.contains(target))
        ? widget.source.tagEntryCount(TagFilter(target))
        : 0;

    return AvesDialog(
      title: l10n.mergeTagsDialogTitle(widget.selectedTags.length),
      scrollableContent: [
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 0, 24, 12),
          child: Text(
            l10n.mergeTagsDialogMessage,
            style: theme.textTheme.bodyMedium?.copyWith(color: colorScheme.onSurfaceVariant),
          ),
        ),
        for (var i = 0; i < _sortedTagCounts.length; i++) _buildExistingOption(context, _sortedTagCounts[i], isRecommended: i == 0),
        _buildCustomOption(context, existingOutsideCount: existingOutsideCount),
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 8, 24, 4),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            decoration: BoxDecoration(
              color: colorScheme.surfaceContainerHighest.withValues(alpha: 0.6),
              borderRadius: const BorderRadius.all(Radius.circular(10)),
            ),
            child: Row(
              children: [
                Icon(AIcons.merge, size: 16, color: colorScheme.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    l10n.mergeTagsDialogImpactSummary(modifyCount),
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: colorScheme.onSurface,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        if (widget.showApplyToCurrent)
          CheckboxListTile(
            value: _applyToCurrent,
            onChanged: (v) => setState(() => _applyToCurrent = v ?? true),
            title: Text(
              l10n.mergeTagsDialogApplyToCurrent,
              style: theme.textTheme.bodyMedium,
            ),
            controlAffinity: ListTileControlAffinity.leading,
            contentPadding: const EdgeInsets.symmetric(horizontal: 16),
            dense: true,
          ),
      ],
      actions: [
        const CancelButton(),
        TextButton(
          onPressed: isValid ? _submit : null,
          child: Text(l10n.mergeTagsActionLabel),
        ),
      ],
    );
  }

  Widget _buildExistingOption(BuildContext context, MapEntry<String, int> item, {required bool isRecommended}) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final selected = _selectedOption == item.key;

    return InkWell(
      onTap: () => setState(() => _selectedOption = item.key),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
        child: Row(
          children: [
            Icon(
              selected ? AIcons.selected : AIcons.unselected,
              size: 20,
              color: selected ? colorScheme.primary : colorScheme.onSurfaceVariant,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    item.key,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      fontWeight: selected ? FontWeight.w600 : FontWeight.normal,
                    ),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  if (isRecommended)
                    Text(
                      context.l10n.mergeTagsDialogRecommendedHelper,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: colorScheme.primary,
                        fontSize: 11,
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
              decoration: BoxDecoration(
                color: colorScheme.surfaceContainerHighest,
                borderRadius: const BorderRadius.all(Radius.circular(12)),
              ),
              child: Text(
                '${item.value}',
                style: theme.textTheme.labelSmall?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCustomOption(BuildContext context, {required int existingOutsideCount}) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final selected = _isCustom;

    return InkWell(
      onTap: () {
        if (!_isCustom) {
          setState(() => _selectedOption = _customSentinel);
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) _customFocusNode.requestFocus();
          });
        }
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  selected ? AIcons.selected : AIcons.unselected,
                  size: 20,
                  color: selected ? colorScheme.primary : colorScheme.onSurfaceVariant,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    l10n.mergeTagsDialogCustomOption,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      fontWeight: selected ? FontWeight.w600 : FontWeight.normal,
                    ),
                  ),
                ),
              ],
            ),
            if (selected)
              Padding(
                padding: const EdgeInsets.only(left: 32, top: 8),
                child: TextField(
                  controller: _customController,
                  focusNode: _customFocusNode,
                  decoration: InputDecoration(
                    labelText: l10n.mergeTagsDialogCustomFieldLabel,
                    helperText: existingOutsideCount > 0 ? l10n.mergeTagsDialogExistingTargetHelper(existingOutsideCount) : null,
                    isDense: true,
                  ),
                  onChanged: (_) => setState(() {}),
                  onSubmitted: (_) {
                    if (_effectiveTarget.isNotEmpty) _submit();
                  },
                ),
              ),
          ],
        ),
      ),
    );
  }

  void _submit() {
    final target = _effectiveTarget;
    if (target.isEmpty) return;
    Navigator.maybeOf(context)?.pop<MergeTagsResult>(
      MergeTagsResult(
        targetTag: target,
        applyToCurrent: widget.showApplyToCurrent && _applyToCurrent,
      ),
    );
  }
}

/// Compact selection bar shown when selecting 2+ tags to merge.
class MergeTagsSelectionBar extends StatelessWidget {
  final Set<String> selectedTags;
  final void Function(String tag) onRemoveTag;
  final VoidCallback onCancel;
  final VoidCallback onConfirm;
  final bool compact;

  const new({
    super.key,
    required this.selectedTags,
    required this.onRemoveTag,
    required this.onCancel,
    required this.onConfirm,
    this.compact = false,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final count = selectedTags.length;
    final canMerge = count >= 2;

    return Container(
      margin: compact ? const EdgeInsets.fromLTRB(10, 4, 10, 4) : const EdgeInsets.fromLTRB(12, 6, 12, 4),
      padding: EdgeInsets.symmetric(horizontal: compact ? 10 : 12, vertical: compact ? 6 : 8),
      decoration: BoxDecoration(
        color: colorScheme.primaryContainer.withValues(alpha: compact ? 0.45 : 0.35),
        borderRadius: const BorderRadius.all(Radius.circular(12)),
        border: Border.all(color: colorScheme.primary.withValues(alpha: 0.45)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Icon(AIcons.merge, size: 16, color: colorScheme.primary),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  count == 0 ? l10n.mergeTagsSelectionHint : l10n.mergeTagsSelectedCount(count),
                  style: TextStyle(
                    fontSize: compact ? 11.5 : 12.5,
                    fontWeight: FontWeight.w500,
                    color: colorScheme.onSurface,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              TextButton(
                onPressed: onCancel,
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  minimumSize: const Size(0, 28),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                child: Text(
                  l10n.cancelTooltip,
                  style: TextStyle(fontSize: compact ? 11.5 : 12.5),
                ),
              ),
              const SizedBox(width: 4),
              FilledButton(
                onPressed: canMerge ? onConfirm : null,
                style: FilledButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  minimumSize: const Size(0, 28),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                child: Text(
                  count > 0 ? '${l10n.mergeTagsActionLabel} ($count)' : l10n.mergeTagsActionLabel,
                  style: TextStyle(fontSize: compact ? 11.5 : 12.5, fontWeight: FontWeight.w600),
                ),
              ),
            ],
          ),
          if (selectedTags.isNotEmpty) ...[
            const SizedBox(height: 6),
            Wrap(
              spacing: 6,
              runSpacing: 4,
              children: selectedTags.map((tag) {
                return Material(
                  color: colorScheme.primary.withValues(alpha: 0.16),
                  shape: StadiumBorder(
                    side: BorderSide(color: colorScheme.primary.withValues(alpha: 0.45)),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: () => onRemoveTag(tag),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Flexible(
                            child: Text(
                              tag,
                              style: TextStyle(
                                fontSize: compact ? 11 : 12,
                                color: colorScheme.onSurface,
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          const SizedBox(width: 4),
                          Icon(AIcons.clear, size: 12, color: colorScheme.onSurfaceVariant),
                        ],
                      ),
                    ),
                  ),
                );
              }).toList(),
            ),
          ],
        ],
      ),
    );
  }
}
