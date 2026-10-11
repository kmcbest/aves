import 'dart:async';
import 'dart:math' as math;

import 'package:aves/model/entry/entry.dart';
import 'package:aves/model/entry/extensions/images.dart';
import 'package:aves/model/entry/extensions/keys.dart';
import 'package:aves/model/filters/covered/stored_album.dart';
import 'package:aves/model/source/collection_source.dart';
import 'package:aves/ref/mime_types.dart';
import 'package:aves/services/common/image_op_events.dart';
import 'package:aves/services/common/services.dart';
import 'package:aves/services/media/enums.dart';
import 'package:aves/theme/icons.dart';
import 'package:aves/theme/themes.dart';
import 'package:aves/utils/android_file_utils.dart';
import 'package:aves/widgets/common/action_mixins/feedback.dart';
import 'package:aves/widgets/common/action_mixins/permission_aware.dart';
import 'package:aves/widgets/common/basic/scaffold.dart';
import 'package:aves/widgets/common/extensions/build_context.dart';
import 'package:aves/widgets/dialogs/pick_dialogs/album_pick_page.dart';
import 'package:aves/widgets/filter_grids/common/enums.dart';
import 'package:aves_model/aves_model.dart';
import 'package:flutter/material.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:provider/provider.dart';

enum StitchDirection {
  vertical,
  horizontal,
}

class StitchPage extends StatefulWidget {
  static const routeName = '/dialog/stitch';

  final List<AvesEntry> initialEntries;

  const new({
    super.key,
    required this.initialEntries,
  });

  @override
  State<StitchPage> createState() => _StitchPageState();
}

class _StitchPageState extends State<StitchPage> with FeedbackMixin, PermissionAwareMixin {
  late List<AvesEntry> _entries;
  StitchDirection _direction = StitchDirection.vertical;
  bool _scaleMatching = true;
  String _mimeType = MimeTypes.jpeg;
  int _quality = 95;
  String? _customDestinationAlbum;

  static const _supportedMimeTypes = [
    MimeTypes.jpeg,
    MimeTypes.png,
  ];

  @override
  void initState() {
    super.initState();
    _entries = List.of(widget.initialEntries);
  }

  String get _destinationAlbum {
    return _customDestinationAlbum ?? _entries.firstOrNull?.directory ?? androidFileUtils.picturesPath;
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;

    return AvesScaffold(
      appBar: AppBar(
        title: Text(l10n.entryActionStitch),
        actions: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: FilledButton.tonalIcon(
              onPressed: _entries.length >= 2 ? _save : null,
              icon: const Icon(AIcons.apply),
              label: Text(l10n.stitchSave),
            ),
          ),
        ],
      ),
      body: SafeArea(
        child: Material(
          color: Colors.transparent,
          child: Column(
            children: [
              Expanded(
                child: _buildPreviewArea(context),
              ),
              const Divider(height: 1),
              Container(
                constraints: BoxConstraints(
                  maxHeight: MediaQuery.of(context).size.height * 0.45,
                ),
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _buildDirectionAndScaleSection(context),
                      const SizedBox(height: 16),
                      _buildReorderSection(context),
                      const SizedBox(height: 16),
                      _buildExportOptionsSection(context),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // Live preview with zoom & pan
  Widget _buildPreviewArea(BuildContext context) {
    if (_entries.isEmpty) return const SizedBox();

    final isVertical = _direction == StitchDirection.vertical;

    int previewWidth;
    int previewHeight;

    if (isVertical) {
      final maxWidth = _entries.map((e) => e.displaySize.width).reduce(math.max).round();
      previewWidth = maxWidth;
      if (_scaleMatching) {
        previewHeight = _entries.map((e) {
          final w = e.displaySize.width;
          return w > 0 ? (e.displaySize.height * (maxWidth / w)) : e.displaySize.height;
        }).fold<double>(0, (a, b) => a + b).round();
      } else {
        previewHeight = _entries.map((e) => e.displaySize.height).fold<double>(0, (a, b) => a + b).round();
      }
    } else {
      final maxHeight = _entries.map((e) => e.displaySize.height).reduce(math.max).round();
      previewHeight = maxHeight;
      if (_scaleMatching) {
        previewWidth = _entries.map((e) {
          final h = e.displaySize.height;
          return h > 0 ? (e.displaySize.width * (maxHeight / h)) : e.displaySize.width;
        }).fold<double>(0, (a, b) => a + b).round();
      } else {
        previewWidth = _entries.map((e) => e.displaySize.width).fold<double>(0, (a, b) => a + b).round();
      }
    }

    final stitchedAspectRatio = (previewWidth > 0 && previewHeight > 0) ? previewWidth / previewHeight : 1.0;

    return Container(
      color: Themes.thirdLayerColor(context),
      child: Stack(
        children: [
          Positioned.fill(
            child: InteractiveViewer(
              minScale: 0.5,
              maxScale: 5.0,
              child: Center(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: AspectRatio(
                    aspectRatio: stitchedAspectRatio,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withValues(alpha: 0.35),
                            blurRadius: 16,
                            offset: const Offset(0, 4),
                          ),
                        ],
                      ),
                      child: isVertical
                          ? _buildVerticalStitchPreview(context, previewWidth)
                          : _buildHorizontalStitchPreview(context, previewHeight),
                    ),
                  ),
                ),
              ),
            ),
          ),
          Positioned(
            right: 12,
            bottom: 12,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              decoration: BoxDecoration(
                color: Colors.black.withValues(alpha: 0.65),
                borderRadius: BorderRadius.circular(16),
              ),
              child: Text(
                '$previewWidth × $previewHeight',
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  fontFeatures: [FontFeature.tabularFigures()],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildVerticalStitchPreview(BuildContext context, int maxWidth) {
    return Column(
      children: _entries.map((entry) {
        final entryWidth = entry.displaySize.width;
        final entryHeight = entry.displaySize.height;

        final int flex;
        if (_scaleMatching) {
          flex = (entryWidth > 0 ? (entryHeight * maxWidth / entryWidth) : entryHeight).round().clamp(1, 1000000);
        } else {
          flex = entryHeight.round().clamp(1, 1000000);
        }

        final double widthFactor;
        if (_scaleMatching || maxWidth <= 0 || entryWidth <= 0) {
          widthFactor = 1.0;
        } else {
          widthFactor = (entryWidth / maxWidth).clamp(0.05, 1.0);
        }

        return Expanded(
          flex: flex,
          child: FractionallySizedBox(
            widthFactor: widthFactor,
            child: Image(
              image: entry.getThumbnail(extent: 300),
              fit: BoxFit.cover,
            ),
          ),
        );
      }).toList(),
    );
  }

  Widget _buildHorizontalStitchPreview(BuildContext context, int maxHeight) {
    return Row(
      children: _entries.map((entry) {
        final entryWidth = entry.displaySize.width;
        final entryHeight = entry.displaySize.height;

        final int flex;
        if (_scaleMatching) {
          flex = (entryHeight > 0 ? (entryWidth * maxHeight / entryHeight) : entryWidth).round().clamp(1, 1000000);
        } else {
          flex = entryWidth.round().clamp(1, 1000000);
        }

        final double heightFactor;
        if (_scaleMatching || maxHeight <= 0 || entryHeight <= 0) {
          heightFactor = 1.0;
        } else {
          heightFactor = (entryHeight / maxHeight).clamp(0.05, 1.0);
        }

        return Expanded(
          flex: flex,
          child: FractionallySizedBox(
            heightFactor: heightFactor,
            child: Image(
              image: entry.getThumbnail(extent: 300),
              fit: BoxFit.cover,
            ),
          ),
        );
      }).toList(),
    );
  }

  // Direction and scale matching controls
  Widget _buildDirectionAndScaleSection(BuildContext context) {
    final l10n = context.l10n;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SegmentedButton<StitchDirection>(
          segments: [
            ButtonSegment(
              value: StitchDirection.vertical,
              icon: const Icon(Symbols.table_rows),
              label: Text(l10n.stitchDirectionVertical),
            ),
            ButtonSegment(
              value: StitchDirection.horizontal,
              icon: const Icon(Symbols.view_column),
              label: Text(l10n.stitchDirectionHorizontal),
            ),
          ],
          selected: {_direction},
          onSelectionChanged: (newSelection) {
            setState(() => _direction = newSelection.first);
          },
        ),
        const SizedBox(height: 8),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: Text(l10n.stitchScaleMatching),
          subtitle: Text(
            l10n.stitchScaleMatchingSubtitle,
            style: TextStyle(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
              fontSize: 12,
            ),
          ),
          value: _scaleMatching,
          onChanged: (v) => setState(() => _scaleMatching = v),
        ),
      ],
    );
  }

  // Thumbnails and reordering controls (supports drag-and-drop & buttons)
  Widget _buildReorderSection(BuildContext context) {
    final l10n = context.l10n;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Text(
              '${l10n.stitchOrder} (${_entries.length})',
              style: const TextStyle(fontWeight: FontWeight.bold),
            ),
            const Spacer(),
            TextButton.icon(
              onPressed: _entries.length > 1
                  ? () => setState(() => _entries = _entries.reversed.toList())
                  : null,
              icon: const Icon(AIcons.reverse, size: 16),
              label: Text(l10n.stitchReverse),
            ),
          ],
        ),
        const SizedBox(height: 8),
        SizedBox(
          height: 104,
          child: ReorderableListView.builder(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 4),
            itemCount: _entries.length,
            onReorderItem: (oldIndex, newIndex) {
              setState(() {
                _entries.insert(newIndex, _entries.removeAt(oldIndex));
              });
            },
            itemBuilder: (context, index) {
              final entry = _entries[index];
              return Container(
                key: ValueKey(entry.uri),
                width: 76,
                height: 100,
                margin: const EdgeInsets.symmetric(horizontal: 4),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: Theme.of(context).colorScheme.outlineVariant,
                  ),
                ),
                clipBehavior: Clip.antiAlias,
                child: Stack(
                  children: [
                    Positioned.fill(
                      child: Image(
                        image: entry.getThumbnail(extent: 150),
                        fit: BoxFit.cover,
                      ),
                    ),
                    Positioned(
                      left: 0,
                      right: 0,
                      bottom: 0,
                      child: Container(
                        height: 24,
                        color: Colors.black54,
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                          children: [
                            if (index > 0)
                              GestureDetector(
                                onTap: () {
                                  setState(() {
                                    final item = _entries.removeAt(index);
                                    _entries.insert(index - 1, item);
                                  });
                                },
                                child: const Icon(AIcons.previous, size: 16, color: Colors.white),
                              )
                            else
                              const SizedBox(width: 16),
                            Text(
                              '#${index + 1}',
                              style: const TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.bold,
                                color: Colors.white,
                              ),
                            ),
                            if (index < _entries.length - 1)
                              GestureDetector(
                                onTap: () {
                                  setState(() {
                                    final item = _entries.removeAt(index);
                                    _entries.insert(index + 1, item);
                                  });
                                },
                                child: const Icon(AIcons.next, size: 16, color: Colors.white),
                              )
                            else
                              const SizedBox(width: 16),
                          ],
                        ),
                      ),
                    ),
                    if (_entries.length > 2)
                      Positioned(
                        top: 2,
                        right: 2,
                        child: GestureDetector(
                          onTap: () => setState(() => _entries.removeAt(index)),
                          child: Container(
                            decoration: const BoxDecoration(
                              color: Colors.black54,
                              shape: BoxShape.circle,
                            ),
                            padding: const EdgeInsets.all(2),
                            child: const Icon(
                              Icons.close,
                              size: 14,
                              color: Colors.white,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              );
            },
          ),
        ),
      ],
    );
  }

  // Export settings (MIME type, quality, album)
  Widget _buildExportOptionsSection(BuildContext context) {
    final l10n = context.l10n;
    final colorScheme = Theme.of(context).colorScheme;
    final albumPath = _destinationAlbum;
    final albumName = albumPath.isNotEmpty ? pContext.basename(albumPath) : '';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Text(
              l10n.exportEntryDialogFormat,
              style: const TextStyle(fontWeight: FontWeight.bold),
            ),
            const SizedBox(width: 16),
            ..._supportedMimeTypes.map((mime) {
              final isSelected = _mimeType == mime;
              final label = mime == MimeTypes.jpeg ? 'JPEG' : 'PNG';
              return Padding(
                padding: const EdgeInsets.only(right: 8),
                child: ChoiceChip(
                  label: Text(label),
                  selected: isSelected,
                  onSelected: (selected) {
                    if (selected) setState(() => _mimeType = mime);
                  },
                ),
              );
            }),
          ],
        ),
        if (_mimeType == MimeTypes.jpeg) ...[
          const SizedBox(height: 8),
          Row(
            children: [
              Text(
                l10n.exportEntryDialogQuality,
                style: const TextStyle(fontWeight: FontWeight.bold),
              ),
              Expanded(
                child: Slider(
                  value: _quality.toDouble(),
                  min: 10,
                  max: 100,
                  divisions: 18,
                  label: '$_quality%',
                  onChanged: (v) => setState(() => _quality = v.round()),
                ),
              ),
              SizedBox(
                width: 44,
                child: Text(
                  '$_quality%',
                  textAlign: TextAlign.end,
                  style: TextStyle(
                    color: colorScheme.onSurfaceVariant,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            ],
          ),
        ],
        const SizedBox(height: 8),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(AIcons.album),
          title: Text(
            albumName.isNotEmpty ? '${l10n.stitchSave}: $albumName' : l10n.stitchSave,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          subtitle: Text(
            albumPath.isNotEmpty ? albumPath : '-',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 11, color: colorScheme.onSurfaceVariant),
          ),
          trailing: OutlinedButton(
            onPressed: _pickAlbum,
            child: Text(l10n.applyButtonLabel),
          ),
        ),
      ],
    );
  }

  Future<void> _pickAlbum() async {
    final filter = await pickAlbum(
      context: context,
      moveType: MoveType.export,
      chipTypes: {AlbumChipType.stored},
      initialGroup: null,
    );
    if (filter is StoredAlbumFilter) {
      setState(() => _customDestinationAlbum = filter.album);
    }
  }

  Future<void> _save() async {
    final destinationAlbum = _destinationAlbum;
    if (destinationAlbum.isEmpty) return;

    if (!await checkStoragePermissionForAlbums(context, {destinationAlbum})) return;

    final source = context.read<CollectionSource>();
    source.pauseMonitoring();

    var success = false;
    await showOpReport<ExportOpEvent>(
      context: context,
      opStream: mediaEditService.stitch(
        _entries,
        destinationAlbum: destinationAlbum,
        mimeType: _mimeType,
        quality: _quality,
        direction: _direction == StitchDirection.vertical ? 'vertical' : 'horizontal',
        scaleMatching: _scaleMatching,
        nameConflictStrategy: NameConflictStrategy.rename,
      ),
      itemCount: 1,
      onDone: (processed) async {
        source.resumeMonitoring();
        final successOps = processed.where((op) => op.success).toSet();
        if (successOps.isNotEmpty) {
          success = true;
          final newUris = successOps.map((op) => op.newFields[EntryFields.uri] as String).toSet();
          await source.refreshUris(newUris);
          showFeedback(context, FeedbackType.info, context.l10n.genericSuccessFeedback);
        } else {
          showFeedback(context, FeedbackType.warn, context.l10n.genericFailureFeedback);
        }
      },
    );

    if (success && mounted) {
      Navigator.maybeOf(context)?.pop();
    }
  }
}
