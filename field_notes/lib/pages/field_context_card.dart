import 'dart:io';

import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:intl/intl.dart';

import '../note.dart';
import '../fn_theme.dart';
import '../note_media.dart';

class FieldContextCard extends StatefulWidget {
  const FieldContextCard({
    super.key,
    required this.note,
    required this.onSaved,
    this.media,
    this.capture,
  });
  final Note note;
  final Future<void> Function() onSaved;
  final NoteMediaStore? media;
  final Future<FieldLocation> Function()? capture;
  @override
  State<FieldContextCard> createState() => _FieldContextCardState();
}

class _FieldContextCardState extends State<FieldContextCard> {
  bool busy = false;
  String activity = '';
  late final store = widget.media ?? NoteMediaStore();
  void message(String text) {
    if (mounted)
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> addPhoto(ImageSource source) async {
    if (busy) return;
    if (widget.note.photos.length >= 100) {
      message('This note already has 100 photos. Start another note for more.');
      return;
    }
    setState(() {
      busy = true;
      activity = 'Saving photos...';
    });
    final added = <NotePhoto>[];
    try {
      await store.markPending(widget.note.id);
      final files = source == ImageSource.camera
          ? [
              await ImagePicker().pickImage(
                source: source,
                requestFullMetadata: false,
              ),
            ]
          : await ImagePicker().pickMultiImage(requestFullMetadata: false);
      if (!mounted) {
        await store.clearPending();
        return;
      }
      if (widget.note.photos.length + files.whereType<XFile>().length > 100)
        throw StateError('Choose fewer photos. Each note can save up to 100.');
      for (final f in files.whereType<XFile>()) {
        added.add(await store.copyPhoto(f));
      }
      widget.note.photos.addAll(added);
      await widget.onSaved();
      await store.clearPending();
    } catch (error) {
      for (final p in added) {
        widget.note.photos.remove(p);
        await store.deleteOwned(p);
      }
      message(
        error is StateError
            ? error.message.toString()
            : 'Photo could not be saved. Your original photo is unchanged.',
      );
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> removePhoto(NotePhoto photo) async {
    final yes = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Remove this photo?'),
        content: const Text(
          'Removes the copy saved with this note. Your camera or gallery original is not changed.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('Remove'),
          ),
        ],
      ),
    );
    if (yes != true || !mounted) return;
    final index = widget.note.photos.indexOf(photo);
    widget.note.photos.remove(photo);
    try {
      await widget.onSaved();
    } catch (_) {
      widget.note.photos.insert(index, photo);
      message('Could not save the change. The photo is kept.');
      return;
    }
    try {
      await store.deleteOwned(photo);
    } catch (_) {
      message('Removed from note. The unused local copy could not be cleared.');
    }
    if (mounted) setState(() {});
  }

  Future<void> location() async {
    if (busy) return;
    final yes = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Save your location now?'),
        content: const Text(
          'This saves where the phone is now, not where an older recording was made. Saved only with this note. The phone system location service may use the internet to find village/place names. No background tracking or automatic recording upload.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('Capture location'),
          ),
        ],
      ),
    );
    if (yes != true || !mounted) return;
    setState(() {
      busy = true;
      activity = 'Getting a fresh location...';
    });
    final previous = widget.note.location;
    try {
      final fix = await (widget.capture?.call() ?? captureFieldLocation());
      widget.note.location = fix;
      await widget.onSaved();
      if (fix.needsReview)
        message(
          'Approximate location saved. Check the accuracy and add the correct place name.',
        );
    } catch (e) {
      widget.note.location = previous;
      message(
        e is StateError ? e.message.toString() : 'Could not get a fresh location. Nothing was replaced. Try outdoors or add a place name.',
      );
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> place() async {
    final ctrl = TextEditingController(text: widget.note.placeLabel);
    final value = await showDialog<String>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Place name / correction'),
        content: TextField(
          controller: ctrl,
          decoration: const InputDecoration(
            hintText: 'Village, field or landmark',
            helperText: 'Your label, separate from measured coordinates.',
          ),
          maxLength: 200,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, ctrl.text.trim()),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    ctrl.dispose();
    if (value == null) return;
    final previous = widget.note.placeLabel;
    widget.note.placeLabel = value;
    try {
      await widget.onSaved();
    } catch (_) {
      widget.note.placeLabel = previous;
      message('Could not save the place name.');
    }
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final n = widget.note, p = n.location;
    return Card(
      color: FnColors.card,
      shape: FnShape.card,
      elevation: 0,
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('Field photos', style: FnText.title),
            const SizedBox(height: 8),
            const Text(
              'Saved only on this phone. Take a field photo or choose from your gallery.',
            ),
            Wrap(
              spacing: 8,
              children: [
                TextButton.icon(
                  onPressed: busy ? null : () => addPhoto(ImageSource.camera),
                  icon: const Icon(Icons.add_a_photo_outlined),
                  label: const Text('Take photo'),
                ),
                TextButton.icon(
                  onPressed: busy ? null : () => addPhoto(ImageSource.gallery),
                  icon: const Icon(Icons.photo_library_outlined),
                  label: const Text('Add photos'),
                ),
              ],
            ),
            if (n.photos.isNotEmpty)
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final photo in n.photos)
                    SizedBox(
                      width: 128,
                      child: Column(
                        children: [
                          GestureDetector(
                            onTap: () => showDialog<void>(
                              context: context,
                              builder: (c) => Dialog(
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Flexible(
                                      child: InteractiveViewer(
                                        child: Image.file(
                                          File(photo.path),
                                          errorBuilder: (a, b, c) => const Text(
                                            'Photo missing from phone',
                                          ),
                                        ),
                                      ),
                                    ),
                                    TextButton(
                                      onPressed: () => Navigator.pop(c),
                                      child: const Text('Close'),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                            child: Image.file(
                              File(photo.path),
                              width: 128,
                              height: 96,
                              fit: BoxFit.cover,
                              errorBuilder: (a, b, c) => const SizedBox(
                                height: 96,
                                child: Center(child: Text('Photo missing')),
                              ),
                            ),
                          ),
                          TextButton(
                            onPressed: busy ? null : () => removePhoto(photo),
                            child: const Text('Remove'),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            const ExpansionTile(
              tilePadding: EdgeInsets.zero,
              title: Text('Photo storage & sharing'),
              children: [
                Text(
                  'Photos are resized to 2048 px and hidden location metadata is removed. Your camera/gallery originals stay unchanged. Restorable backups include saved photos and any location; share only with people you choose.',
                ),
              ],
            ),
            const Divider(),
            Text(
              n.placeLabel.isNotEmpty
                  ? n.placeLabel
                  : p?.resolvedPlace.isNotEmpty == true
                  ? p!.resolvedPlace
                  : 'Place name not found',
              style: FnText.title,
            ),
            if (n.placeLabel.isNotEmpty)
              const Text('Your place label', style: FnText.caption)
            else if (p?.resolvedPlace.isNotEmpty == true)
              const Text(
                'Phone-suggested place - check village and area',
                style: FnText.caption,
              )
            else
              const Text(
                'Add a village or place name below. A GPS fix alone does not name the village.',
                style: FnText.caption,
              ),
            const SizedBox(height: 8),
            if (p == null)
              const Text('No measured location saved.')
            else ...[
              Text(
                '${p.needsReview ? "Approximate - check location" : "Phone location"} · +/- ${p.accuracyMeters.round()} m',
                style: TextStyle(
                  fontWeight: FontWeight.w600,
                  color: p.needsReview ? FnColors.workingInk : FnColors.primary,
                ),
              ),
              Text(
                'Captured ${DateFormat('d MMM yyyy, h:mm a').format(p.measuredAt.toLocal())}',
                style: FnText.caption,
              ),
              const SizedBox(height: 4),
              const Text(
                'Location at capture, not proof of an older visit.',
                style: FnText.caption,
              ),
              if (p.needsReview)
                const Text(
                  'Not an exact field boundary.',
                  style: FnText.caption,
                ),
              ExpansionTile(
                tilePadding: EdgeInsets.zero,
                title: const Text('Coordinates & accuracy info'),
                children: [
                  SelectableText(p.coordinates),
                  const Text(
                    'Accuracy is a phone estimate, not a guarantee. Place names in speech are not a GPS fix.',
                  ),
                ],
              ),
              TextButton(
                onPressed: busy
                    ? null
                    : () async {
                        final old = n.location;
                        n.location = null;
                        try {
                          await widget.onSaved();
                        } catch (_) {
                          n.location = old;
                          message('Could not remove location.');
                        }
                        if (mounted) setState(() {});
                      },
                child: const Text('Remove saved location'),
              ),
            ],
            Wrap(
              spacing: 8,
              children: [
                TextButton.icon(
                  onPressed: busy ? null : location,
                  icon: const Icon(Icons.my_location),
                  label: const Text('Capture current location'),
                ),
                TextButton(
                  onPressed: busy ? null : place,
                  child: const Text('Add / correct place name'),
                ),
              ],
            ),
            if (busy) ...[
              const SizedBox(height: 8),
              Text(activity, style: FnText.caption),
              const SizedBox(height: 8),
              const LinearProgressIndicator(),
            ],
          ],
        ),
      ),
    );
  }
}
