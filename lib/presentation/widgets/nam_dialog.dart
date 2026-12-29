import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/fx200_models.dart';
import '../../core/l10n/l10n.dart';
import '../../core/theme/editor_theme.dart';
import '../../domain/entities/preset.dart';
import '../../models/nam_capture.dart';
import '../../services/fx200_firmware_updater.dart';
import '../../services/fx200_nam_image.dart';
import '../state/editor_notifier.dart';

Future<void> showNamDialog(BuildContext context) {
  return showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => const NamDialog(),
  );
}

enum _Phase { edit, running, done, failed }

/// NAM CAPTURES: chooses which `.nam` capture sounds with which AMP model and
/// writes them to the pedal's audio flash, booted in update mode.
class NamDialog extends ConsumerStatefulWidget {
  const NamDialog({
    super.key,
    this.store,
    this.pickCapture,
    this.pedalConnected = fx200UpdateModeConnected,
    this.write = fx200FlashAudio,
  });

  /// Injected by tests; defaults to the user's settings folder.
  final Fx200NamStore? store;
  final Future<({String name, Uint8List bytes})?> Function()? pickCapture;
  final bool Function() pedalConnected;
  final Stream<Fx200UpdateEvent> Function(Uint8List image) write;

  @override
  ConsumerState<NamDialog> createState() => _NamDialogState();
}

class _NamDialogState extends ConsumerState<NamDialog> {
  _Phase _phase = _Phase.edit;
  Fx200NamStore? _store;
  Fx200NamBase? _base;
  String? _baseError;
  List<Fx200NamSlot?> _slots = const <Fx200NamSlot?>[];
  bool _pending = false;
  bool _confirm = false;
  bool _deviceFound = false;
  String? _error;
  Timer? _poll;
  StreamSubscription<Fx200UpdateEvent>? _sub;
  int _done = 0;
  int _total = 0;
  String _step = '';

  @override
  void initState() {
    super.initState();
    final store = _store = widget.store ?? Fx200NamStore.forUser();
    try {
      _base = store?.loadBase();
    } on FormatException catch (e) {
      _baseError = e.message;
    }
    final base = _base;
    if (store != null && base != null) {
      final saved = store.loadSlots(base.slotCount);
      _slots = List<Fx200NamSlot?>.of(saved.slots);
      _pending = !saved.written;
      _deviceFound = widget.pedalConnected();
      _poll = Timer.periodic(const Duration(seconds: 1), (_) => _checkDevice());
    }
  }

  @override
  void dispose() {
    _poll?.cancel();
    _sub?.cancel();
    super.dispose();
  }

  void _checkDevice() {
    if (_phase == _Phase.running || !mounted) return;
    final found = widget.pedalConnected();
    if (found != _deviceFound) setState(() => _deviceFound = found);
  }

  static Future<({String name, Uint8List bytes})?> _openFile() async {
    final file = await openFile(
      acceptedTypeGroups: <XTypeGroup>[
        XTypeGroup(
          label: tr('NAM capture'),
          extensions: const <String>['nam', 'namb'],
        ),
      ],
    );
    if (file == null) return null;
    return (name: file.name, bytes: await File(file.path).readAsBytes());
  }

  void _edited() {
    _pending = true;
    _confirm = false;
    _error = null;
    if (_phase != _Phase.running) _phase = _Phase.edit;
    // Kept on disk right away, so closing the window loses nothing.
    try {
      _store?.saveSlots(_slots, written: false);
    } on FileSystemException catch (e) {
      _error = tr('Could not save the captures: {0}', [e.message]);
    }
  }

  int? _freeAmp() {
    final used = <int>{for (final s in _slots) ?s?.amp};
    for (var a = 1; a <= Fx200NamBase.ampCount; a++) {
      if (!used.contains(a)) return a;
    }
    return null;
  }

  Future<void> _choose(int i) async {
    try {
      final file = await (widget.pickCapture ?? _openFile)();
      if (file == null || !mounted) return;
      final capture = NamCapture.parse(file.bytes, fileName: file.name);
      setState(() {
        _slots[i] = Fx200NamSlot(
          amp: _slots[i]?.amp ?? _freeAmp()!,
          capture: capture,
        );
        _edited();
      });
    } on NamCaptureException catch (e) {
      if (mounted) setState(() => _error = tr(e.message));
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    }
  }

  bool get _canWrite =>
      _phase != _Phase.running &&
      _phase != _Phase.done &&
      _base != null &&
      _deviceFound &&
      _confirm;

  void _write() {
    final base = _base;
    if (base == null || !_canWrite) return;
    final editor = ref.read(editorProvider.notifier);
    final Uint8List image;
    try {
      image = base.build(_slots);
      _store?.saveSlots(_slots, written: false);
    } catch (e) {
      setState(() => _error = '$e');
      return;
    }
    editor.setFirmwareUpdateActive(true);
    setState(() {
      _phase = _Phase.running;
      _pending = true;
      _error = null;
      _done = 0;
      _total = 0;
      _step = 'Starting';
    });
    _sub = widget.write(image).listen((e) {
      if (!mounted) return;
      switch (e) {
        case Fx200UpdateProgress(:final done, :final total, :final step):
          setState(() {
            _done = done;
            _total = total;
            _step = step;
          });
        case Fx200UpdateDeviceInfo():
          break;
        case Fx200UpdateFinished(:final error):
          setState(() {
            _phase = error == null ? _Phase.done : _Phase.failed;
            _error = error;
            if (error == null) {
              _pending = false;
              try {
                _store?.saveSlots(_slots, written: true);
              } on FileSystemException catch (e) {
                _error = tr('Could not save the captures: {0}', [e.message]);
              }
            }
          });
          editor.setFirmwareUpdateActive(false);
      }
    });
  }

  Widget _slotRow(int i, FxEditorThemeExtension ext, TextTheme text) {
    final slot = _slots[i];
    final running = _phase == _Phase.running;
    final used = <int>{for (final s in _slots) ?s?.amp};
    return Container(
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: ext.blockSurface,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: ext.subtleBorder),
      ),
      child: Row(
        children: [
          SizedBox(width: 22, child: Text('${i + 1}', style: text.labelLarge)),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  slot?.capture.name ?? tr('Empty'),
                  overflow: TextOverflow.ellipsis,
                  style: text.bodyMedium?.copyWith(
                    color: slot == null ? ext.textMuted : null,
                  ),
                ),
                if (slot?.capture.includesCab ?? false)
                  Text(
                    tr('Includes the cabinet: switch the pedal CAB off'),
                    style: text.bodySmall?.copyWith(
                      color: ext.colorFor(EffectCategory.drive),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          if (slot != null)
            SizedBox(
              width: 190,
              child: DropdownButton<int>(
                key: ValueKey<String>('nam_amp_$i'),
                isExpanded: true,
                isDense: true,
                value: slot.amp,
                underline: const SizedBox.shrink(),
                style: text.bodySmall,
                onChanged: running
                    ? null
                    : (a) {
                        if (a == null || a == slot.amp) return;
                        setState(() {
                          _slots[i] = Fx200NamSlot(
                            amp: a,
                            capture: slot.capture,
                          );
                          _edited();
                        });
                      },
                items: [
                  for (var a = 1; a <= Fx200NamBase.ampCount; a++)
                    DropdownMenuItem<int>(
                      value: a,
                      enabled: a == slot.amp || !used.contains(a),
                      child: Text(
                        '$a · ${Fx200Models.ampModels[a - 1]}',
                        overflow: TextOverflow.ellipsis,
                        style: text.bodySmall?.copyWith(
                          color: a == slot.amp || !used.contains(a)
                              ? null
                              : ext.textMuted,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          IconButton(
            key: ValueKey<String>('nam_choose_$i'),
            tooltip: tr('Choose a .nam capture'),
            onPressed: running ? null : () => _choose(i),
            icon: const Icon(Icons.folder_open, size: 18),
          ),
          IconButton(
            tooltip: tr('Remove the capture'),
            onPressed: running || slot == null
                ? null
                : () => setState(() {
                    _slots[i] = null;
                    _edited();
                  }),
            icon: const Icon(Icons.delete_outline, size: 18),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final ext = Theme.of(context).extension<FxEditorThemeExtension>()!;
    final text = Theme.of(context).textTheme;
    final warn = ext.colorFor(EffectCategory.drive);
    final ok = ext.colorFor(EffectCategory.amp);
    final running = _phase == _Phase.running;
    final base = _base;

    Widget note(String s, {Color? color}) => Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Text(s, style: text.bodySmall?.copyWith(color: color)),
    );

    final children = <Widget>[
      if (base == null) ...[
        Text(
          _baseError == null
              ? tr('This computer has no NAM base for your pedal yet.')
              : tr('The NAM base cannot be used: {0}', [_baseError]),
          style: text.bodyMedium?.copyWith(color: warn),
        ),
        note(
          tr(
            'It is made from a copy of your own FX200 with fx200/nam_fijo/exportar_editor.py and goes in {0}',
            [_store?.dir.path ?? '?'],
          ),
        ),
      ] else ...[
        Text(
          tr(
            'Each capture replaces the sound of one AMP model. Only NAM A2 captures work (full or Lite).',
          ),
          style: text.bodySmall,
        ),
        const SizedBox(height: 10),
        for (var i = 0; i < _slots.length; i++) _slotRow(i, ext, text),
        if (_pending && !running && _phase != _Phase.failed)
          note(
            tr('These captures are not in the pedal yet: WRITE them.'),
            color: warn,
          ),
        const SizedBox(height: 10),
        Text(
          tr(
            'To write: plug the computer into its charger, turn the external amplifier down, switch the FX200 off for 10 seconds and hold VALUE while switching it on.',
          ),
          style: text.bodySmall,
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            Icon(
              _deviceFound ? Icons.check_circle : Icons.usb_off,
              size: 18,
              color: _deviceFound ? ok : ext.textMuted,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                _deviceFound
                    ? tr('FX200 in update mode detected')
                    : tr(
                        'Waiting for the FX200 in update mode (USB 0483:5703)...',
                      ),
                style: text.bodyMedium,
              ),
            ),
          ],
        ),
        if (!running && _phase != _Phase.done)
          CheckboxListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            value: _confirm,
            onChanged: (v) => setState(() => _confirm = v ?? false),
            title: Text(
              tr(
                'This is the pedal the NAM base was copied from, and I will not unplug it or switch it off until it finishes (about 2 minutes).',
              ),
              style: text.bodySmall,
            ),
          ),
        if (_phase != _Phase.edit) ...[
          const SizedBox(height: 10),
          LinearProgressIndicator(
            // The erase gives no progress of its own.
            value: running && _done == 0
                ? null
                : (_total == 0 ? 0 : _done / _total),
            minHeight: 6,
            valueColor: AlwaysStoppedAnimation<Color>(
              _phase == _Phase.failed ? warn : ok,
            ),
            backgroundColor: ext.blockSurface,
          ),
          const SizedBox(height: 6),
          Text(
            tr('{0} · {1} / {2} blocks', [tr(_step), _done, _total]),
            style: text.bodySmall,
          ),
        ],
        if (running)
          note(tr('Do not unplug or switch off the FX200.'), color: warn),
        if (_phase == _Phase.done)
          note(
            tr(
              'Captures written. Switch the FX200 off for 10 seconds, switch it on normally and choose one of these AMP models.',
            ),
            color: ok,
          ),
      ],
      if (_error != null)
        note(
          _phase == _Phase.failed
              ? tr(
                  '{0}\nThe pedal may be silent until a write finishes: switch it off, hold VALUE while switching it on and press RETRY.',
                  [_error],
                )
              : _error!,
          color: warn,
        ),
    ];

    return PopScope(
      canPop: !running,
      child: Dialog(
        backgroundColor: ext.panelSurface,
        insetPadding: const EdgeInsets.all(24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 640),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Container(
                padding: const EdgeInsets.fromLTRB(20, 14, 8, 12),
                decoration: BoxDecoration(
                  border: Border(bottom: BorderSide(color: ext.subtleBorder)),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(tr('NAM CAPTURES'), style: text.titleSmall),
                    ),
                    IconButton(
                      tooltip: running
                          ? tr('Wait for the update to finish')
                          : tr('Close'),
                      icon: const Icon(Icons.close, size: 18),
                      onPressed: running
                          ? null
                          : () => Navigator.of(context).pop(),
                    ),
                  ],
                ),
              ),
              Flexible(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: children,
                  ),
                ),
              ),
              if (base != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 4, 20, 16),
                  child: Align(
                    alignment: Alignment.centerRight,
                    child: FilledButton.icon(
                      style: FilledButton.styleFrom(backgroundColor: warn),
                      onPressed: _canWrite ? _write : null,
                      icon: const Icon(Icons.system_update_alt, size: 16),
                      label: Text(
                        _phase == _Phase.failed ? tr('RETRY') : tr('WRITE'),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
