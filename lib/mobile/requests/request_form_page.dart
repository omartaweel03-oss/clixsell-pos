import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../../l10n/product_request_strings.dart';
import '../../services/api_http.dart';
import '../../services/product_request_client.dart';
import '../../theme/app_theme.dart';
import 'request_draft_store.dart';

/// What a request screen starts with (from an unknown barcode, a photo with no match, or typed by hand).
class RequestPrefill {
  const RequestPrefill({
    required this.source,
    this.name,
    this.nameEn,
    this.brand,
    this.size,
    this.flavor,
    this.barcode,
    this.photo,
  });

  /// PHOTO_AI, BARCODE_SCAN or MANUAL.
  final String source;
  final String? name;
  final String? nameEn;
  final String? brand;
  final String? size;
  final String? flavor;
  final String? barcode;

  /// The prepared JPEG (already decoded, resized and re-encoded on the phone). Sent only if the cashier agrees.
  final Uint8List? photo;
}

/// The cashier's product request. There is deliberately NO price, cost, stock or supplier field: the manager
/// decides those on the desktop when approving.
class RequestFormPage extends StatefulWidget {
  const RequestFormPage({
    super.key,
    required this.api,
    required this.drafts,
    this.prefill,
    this.takePhoto,
    this.maxImageBytes = 1572864,
  });

  final ProductRequestApi api;
  final RequestDraftStore drafts;
  final RequestPrefill? prefill;

  /// Opens the camera for a (new) photo; null when the device has none.
  final Future<Uint8List?> Function()? takePhoto;
  final int maxImageBytes;

  @override
  State<RequestFormPage> createState() => _RequestFormPageState();
}

class _RequestFormPageState extends State<RequestFormPage> {
  final _form = GlobalKey<FormState>();
  final _name = TextEditingController();
  final _nameEn = TextEditingController();
  final _brand = TextEditingController();
  final _size = TextEditingController();
  final _flavor = TextEditingController();
  final _barcode = TextEditingController();
  final _note = TextEditingController();

  late String _source = widget.prefill?.source ?? 'MANUAL';
  late String _clientId = ProductRequestDraft.newClientId();
  Uint8List? _photo;
  bool _attachPhoto = false;
  bool _busy = false;
  bool _restored = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    final p = widget.prefill;
    if (p != null) {
      _name.text = p.name ?? p.nameEn ?? '';
      _nameEn.text = p.nameEn ?? '';
      _brand.text = p.brand ?? '';
      _size.text = p.size ?? '';
      _flavor.text = p.flavor ?? '';
      _barcode.text = p.barcode ?? '';
      _photo = p.photo;
    } else {
      _restoreDraft();
    }
  }

  Future<void> _restoreDraft() async {
    final d = await widget.drafts.load();
    if (d == null || !mounted) return;
    setState(() {
      _clientId = d
          .clientRequestId; // the SAME id: if an earlier attempt arrived, the server recognises it
      _source = d.source;
      _name.text = d.name;
      _nameEn.text = d.nameEn ?? '';
      _brand.text = d.brand ?? '';
      _size.text = d.size ?? '';
      _flavor.text = d.flavor ?? '';
      _barcode.text = d.barcode ?? '';
      _note.text = d.note ?? '';
      _restored = true;
    });
  }

  @override
  void dispose() {
    for (final c in [_name, _nameEn, _brand, _size, _flavor, _barcode, _note]) {
      c.dispose();
    }
    super.dispose();
  }

  ProductRequestDraft _draft() => ProductRequestDraft(
    clientRequestId: _clientId,
    name: _name.text.trim(),
    source: _source,
    nameEn: _nameEn.text,
    brand: _brand.text,
    size: _size.text,
    flavor: _flavor.text,
    barcode: _barcode.text,
    note: _note.text,
  );

  String? Function(String?) _max(
    int max,
    ProductRequestStrings t, {
    bool required = false,
  }) => (v) {
    final s = (v ?? '').trim();
    if (required && s.isEmpty) return t.nameRequired;
    if (s.length > max) return t.tooLong(max);
    return null;
  };

  Future<void> _discard() async {
    await widget.drafts.clear();
    if (!mounted) return;
    setState(() {
      _restored = false;
      _clientId = ProductRequestDraft.newClientId();
      for (final c in [
        _name,
        _nameEn,
        _brand,
        _size,
        _flavor,
        _barcode,
        _note,
      ]) {
        c.clear();
      }
      _source = 'MANUAL';
    });
  }

  Future<void> _newPhoto() async {
    final take = widget.takePhoto;
    if (take == null || _busy) return;
    final p = await take();
    if (p == null || !mounted) return;
    setState(() {
      _photo = p;
      _attachPhoto = true; // the cashier took it for this request
    });
  }

  Future<void> _reviewAndSend() async {
    final t = ProductRequestStrings.of(context);
    if (_busy) return; // rapid taps
    if (!(_form.currentState?.validate() ?? false)) return;
    final photo = _attachPhoto ? _photo : null;
    if (photo != null && photo.length > widget.maxImageBytes) {
      setState(() => _error = t.error('IMAGE_TOO_LARGE'));
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        key: const Key('requestConfirmDialog'),
        title: Text(t.confirmTitle),
        content: Text(t.confirmBody),
        actions: [
          TextButton(
            key: const Key('requestConfirmCancel'),
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(t.cancel),
          ),
          FilledButton(
            key: const Key('requestConfirmSend'),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(t.send),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    await _send(photo);
  }

  Future<void> _send(Uint8List? photo) async {
    final t = ProductRequestStrings.of(context);
    final draft = _draft();
    setState(() {
      _busy = true;
      _error = null;
    });
    // kept on the phone BEFORE sending: a lost answer, a closed app or an expired session never loses it
    await widget.drafts.save(draft);
    try {
      final r = await widget.api.submit(draft, photo);
      await widget.drafts.clear();
      if (!mounted) return;
      setState(() => _busy = false);
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          key: const Key('requestSentDialog'),
          icon: const Icon(
            Icons.check_circle_rounded,
            color: AppColors.success,
          ),
          title: Text(t.sentTitle),
          content: Text(r.replayed ? t.alreadySent : t.sentBody),
          actions: [
            FilledButton(
              key: const Key('requestSentClose'),
              onPressed: () => Navigator.of(ctx).pop(),
              child: Text(t.close),
            ),
          ],
        ),
      );
      if (mounted) Navigator.of(context).pop(r.request);
    } on ApiException catch (e) {
      if (!mounted) return;
      String message;
      if (e.isNetworkError) {
        message = t
            .notSentNetwork; // honest: NOT saved on the server, kept here, same id on retry
      } else if (e.isUnauthorized) {
        message = t.sessionExpired;
      } else if (e.code == 'CLIENT_REQUEST_ID_REUSED') {
        // an EARLIER version of this request did arrive; this edited copy gets a new id
        _clientId = ProductRequestDraft.newClientId();
        await widget.drafts.save(_draft());
        message = t.error(e.code);
      } else {
        message = t.error(e.code);
        if (e.code == 'PRODUCT_ALREADY_EXISTS' ||
            e.code == 'REQUEST_ALREADY_PENDING_FOR_BARCODE') {
          await widget.drafts.clear(); // nothing left to send
        }
      }
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = message;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = ProductRequestStrings.of(context);
    final photo = _photo;
    return Scaffold(
      appBar: AppBar(title: Text(t.newRequest)),
      body: SafeArea(
        child: Form(
          key: _form,
          // every field is built (not a lazy list): validation must see the fields scrolled out of view too
          child: SingleChildScrollView(
            key: const Key('requestForm'),
            padding: const EdgeInsets.all(AppSpacing.md),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (_restored)
                  Card(
                    key: const Key('requestDraftRestored'),
                    color: AppColors.infoSoft,
                    child: ListTile(
                      title: Text(t.draftRestored),
                      trailing: TextButton(
                        key: const Key('requestDraftDiscard'),
                        onPressed: _busy ? null : _discard,
                        child: Text(t.discardDraft),
                      ),
                    ),
                  ),
                Text(
                  t.formIntro,
                  style: const TextStyle(color: AppColors.textSecondary),
                ),
                const SizedBox(height: AppSpacing.md),
                TextFormField(
                  key: const Key('requestName'),
                  controller: _name,
                  decoration: InputDecoration(labelText: t.name),
                  validator: _max(120, t, required: true),
                  textInputAction: TextInputAction.next,
                ),
                TextFormField(
                  key: const Key('requestNameEn'),
                  controller: _nameEn,
                  decoration: InputDecoration(labelText: t.nameEn),
                  validator: _max(120, t),
                ),
                TextFormField(
                  key: const Key('requestBrand'),
                  controller: _brand,
                  decoration: InputDecoration(labelText: t.brand),
                  validator: _max(60, t),
                ),
                TextFormField(
                  key: const Key('requestSize'),
                  controller: _size,
                  decoration: InputDecoration(labelText: t.size),
                  validator: _max(30, t),
                ),
                TextFormField(
                  key: const Key('requestFlavor'),
                  controller: _flavor,
                  decoration: InputDecoration(labelText: t.flavor),
                  validator: _max(60, t),
                ),
                TextFormField(
                  key: const Key('requestBarcode'),
                  controller: _barcode,
                  keyboardType: TextInputType.number,
                  decoration: InputDecoration(labelText: t.barcode),
                  validator: (v) {
                    final s = (v ?? '').trim();
                    if (s.isEmpty) return null;
                    return RegExp(r'^\d{8,14}$').hasMatch(s)
                        ? null
                        : t.barcodeInvalid;
                  },
                ),
                TextFormField(
                  key: const Key('requestNote'),
                  controller: _note,
                  maxLines: 3,
                  decoration: InputDecoration(labelText: t.note),
                  validator: _max(300, t),
                ),
                const SizedBox(height: AppSpacing.md),
                Text(
                  t.photo,
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: AppSpacing.xs),
                Text(
                  t.photoNote,
                  style: const TextStyle(
                    color: AppColors.textMuted,
                    fontSize: 12,
                  ),
                ),
                if (photo != null) ...[
                  const SizedBox(height: AppSpacing.sm),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(AppSpacing.radiusMd),
                    child: Image.memory(
                      photo,
                      key: const Key('requestPhotoPreview'),
                      height: 160,
                      fit: BoxFit.contain,
                      gaplessPlayback: true,
                    ),
                  ),
                  SwitchListTile(
                    key: const Key('requestAttachPhoto'),
                    contentPadding: EdgeInsets.zero,
                    title: Text(t.attachPhoto),
                    value: _attachPhoto,
                    onChanged: _busy
                        ? null
                        : (v) => setState(() => _attachPhoto = v),
                  ),
                  Wrap(
                    spacing: AppSpacing.sm,
                    children: [
                      TextButton.icon(
                        key: const Key('requestRemovePhoto'),
                        onPressed: _busy
                            ? null
                            : () => setState(() {
                                _photo = null;
                                _attachPhoto = false;
                              }),
                        icon: const Icon(Icons.delete_outline),
                        label: Text(t.removePhoto),
                      ),
                      if (widget.takePhoto != null)
                        TextButton.icon(
                          key: const Key('requestRetakePhoto'),
                          onPressed: _busy ? null : _newPhoto,
                          icon: const Icon(Icons.photo_camera_outlined),
                          label: Text(t.retakePhoto),
                        ),
                    ],
                  ),
                ] else ...[
                  Text(t.noPhoto, key: const Key('requestNoPhoto')),
                  if (widget.takePhoto != null)
                    Align(
                      alignment: AlignmentDirectional.centerStart,
                      child: TextButton.icon(
                        key: const Key('requestTakePhoto'),
                        onPressed: _busy ? null : _newPhoto,
                        icon: const Icon(Icons.photo_camera_outlined),
                        label: Text(t.retakePhoto),
                      ),
                    ),
                ],
                if (_error != null) ...[
                  const SizedBox(height: AppSpacing.md),
                  Text(
                    _error!,
                    key: const Key('requestError'),
                    style: const TextStyle(color: AppColors.danger),
                  ),
                ],
                const SizedBox(height: AppSpacing.lg),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    key: const Key('requestReviewSend'),
                    onPressed: _busy ? null : _reviewAndSend,
                    icon: _busy
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.send_rounded),
                    label: Text(_busy ? t.sending : t.review),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
