import 'package:better_keep/components/universal_image.dart';
import 'package:better_keep/dialogs/delete_dialog.dart';
import 'package:better_keep/dialogs/snackbar.dart';
import 'package:better_keep/utils/l10n_helper.dart';
import 'package:better_keep/utils/logger.dart';
import 'package:better_keep/utils/utils.dart';
import 'package:flutter/material.dart';
import 'package:better_keep/models/note.dart';
import 'package:better_keep/models/note_attachment.dart';
import 'package:better_keep/models/note_image.dart';
import 'package:better_keep/models/sketch.dart';
import 'package:better_keep/pages/sketch_page.dart';

@visibleForTesting
const Key imageViewerHeroFrameKey = Key('image-viewer-hero-frame');

double _finitePositiveDimension(double value, [double fallback = 1.0]) {
  if (value.isFinite && value > 0) return value;
  if (fallback.isFinite && fallback > 0) return fallback;
  return 1.0;
}

/// Returns the largest finite image frame that fits inside [viewport] while
/// preserving [aspectRatio]. Invalid geometry falls back to a square.
@visibleForTesting
Size calculateImageViewerFrameSize(Size viewport, double aspectRatio) {
  final viewportWidth = _finitePositiveDimension(viewport.width);
  final viewportHeight = _finitePositiveDimension(viewport.height);
  final safeAspectRatio = aspectRatio.isFinite && aspectRatio > 0
      ? aspectRatio
      : 1.0;
  final viewportRatio = viewportWidth / viewportHeight;

  final size = safeAspectRatio >= viewportRatio
      ? Size(viewportWidth, viewportWidth / safeAspectRatio)
      : Size(viewportHeight * safeAspectRatio, viewportHeight);
  if (!size.width.isFinite ||
      !size.height.isFinite ||
      size.width <= 0 ||
      size.height <= 0) {
    final side = viewportWidth < viewportHeight
        ? viewportWidth
        : viewportHeight;
    return Size.square(side);
  }
  return size;
}

class ImageViewer extends StatefulWidget {
  final Note note;
  final NoteImage image;
  final NoteAttachment? attachment;
  final String? heroTag;
  final bool previewOnly;

  const ImageViewer({
    super.key,
    required this.note,
    required this.image,
    this.attachment,
    this.heroTag,
    this.previewOnly = false,
  });

  @override
  State<ImageViewer> createState() => _ImageViewerState();
}

class _ImageViewerState extends State<ImageViewer> {
  late NoteImage _currentImage;
  bool _deleting = false;

  @override
  void initState() {
    super.initState();
    _currentImage = widget.image;
  }

  @override
  Widget build(BuildContext context) {
    final backgroundColor = Theme.of(context).colorScheme.surface;
    return Scaffold(
      backgroundColor: backgroundColor,
      appBar: AppBar(
        backgroundColor: backgroundColor,
        leading: BackButton(onPressed: () => Navigator.pop(context)),
        actions: widget.previewOnly
            ? null
            : [
                IconButton(
                  icon: const Icon(Icons.edit),
                  onPressed: _onScribble,
                  tooltip: context.l10n.scribble,
                ),
                IconButton(
                  icon: const Icon(Icons.delete),
                  onPressed: _onDelete,
                  tooltip: context.l10n.delete,
                ),
              ],
      ),
      body: LayoutBuilder(
        builder: (context, constraints) {
          final mediaSize = MediaQuery.sizeOf(context);
          final viewport = Size(
            _finitePositiveDimension(constraints.maxWidth, mediaSize.width),
            _finitePositiveDimension(constraints.maxHeight, mediaSize.height),
          );
          final imageFrame = calculateImageViewerFrameSize(
            viewport,
            _currentImage.ratio,
          );

          return InteractiveViewer(
            child: SizedBox(
              width: viewport.width,
              height: viewport.height,
              child: Center(
                child: Hero(
                  tag:
                      widget.heroTag ??
                      "image_${widget.note.id}_${_currentImage.src}",
                  child: SizedBox(
                    key: imageViewerHeroFrameKey,
                    width: imageFrame.width,
                    height: imageFrame.height,
                    child: ColoredBox(
                      color: backgroundColor,
                      child: UniversalImage(
                        path: _currentImage.src,
                        fit: BoxFit.contain,
                        passwordProtectedDecoder:
                            widget.note.locked && widget.note.unlocked
                            ? widget.note.decryptAttachmentForSession
                            : null,
                        errorBuilder: (context, error, stackTrace) {
                          return const Center(
                            child: Icon(Icons.error, color: Colors.red),
                          );
                        },
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  Future<void> _onDelete() async {
    if (_deleting) return;
    final confirm = await showDeleteDialog(
      context,
      title: context.l10n.deleteImage,
      message: context.l10n.deleteImageConfirmation,
    );

    if (confirm != true || !mounted || _deleting) return;
    _deleting = true;
    try {
      await widget.note.removeImage(widget.image);
      // Back may have closed the viewer meanwhile.
      if (mounted && (ModalRoute.of(context)?.isCurrent ?? false)) {
        Navigator.pop(context);
      }
    } catch (error, stackTrace) {
      AppLogger.error('Failed to delete image', error, stackTrace);
      if (mounted) snackbar(context.l10n.errorSavingNote, Colors.red);
    } finally {
      _deleting = false;
    }
  }

  void _onScribble() {
    showPage(
      context,
      SketchPage(
        note: widget.note,
        sketch: SketchData(
          backgroundImage: _currentImage.src,
          aspectRatio: _currentImage.ratio,
        ),
        sourceAttachment: widget.attachment,
      ),
    );
  }
}
