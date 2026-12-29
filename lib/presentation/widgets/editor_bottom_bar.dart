import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/theme/editor_theme.dart';
import '../../domain/entities/preset.dart';
import '../../core/l10n/l10n.dart';
import '../../services/fx200_level_meter.dart';
import '../state/device_settings_notifier.dart';
import '../state/usb_levels_provider.dart';

/// Bottom global control bar: BPM / Tap Tempo and IN/OUT meters.
///
/// There is no OUTPUT control: the `0xAE` frame it used to write is the
/// expression pedal's VOLUME range, not a global output level.
class EditorBottomBar extends StatefulWidget {
  const EditorBottomBar({
    super.key,
    required this.bpm,
    required this.onBpmChanged,
  });

  final double bpm;
  final ValueChanged<double> onBpmChanged;

  @override
  State<EditorBottomBar> createState() => _EditorBottomBarState();
}

class _EditorBottomBarState extends State<EditorBottomBar> {
  DateTime? _lastTap;

  void _handleTapTempo() {
    final now = DateTime.now();
    final prev = _lastTap;
    _lastTap = now;
    if (prev == null) return;
    final ms = now.difference(prev).inMilliseconds;
    if (ms >= 230 && ms <= 1500) {
      widget.onBpmChanged((60000.0 / ms).roundToDouble().clamp(40.0, 260.0));
    }
  }

  @override
  Widget build(BuildContext context) {
    final ext = Theme.of(context).extension<FxEditorThemeExtension>()!;
    final delayColor = ext.colorFor(EffectCategory.delay);

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      decoration: BoxDecoration(
        color: ext.panelSurface,
        border: Border(top: BorderSide(color: ext.subtleBorder)),
      ),
      child: Wrap(
        spacing: 18,
        runSpacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          // BPM & Tap Tempo
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(tr('TEMPO'), style: Theme.of(context).textTheme.labelSmall),
              const SizedBox(width: 6),
              IconButton(
                icon: const Icon(Icons.remove, size: 15),
                visualDensity: VisualDensity.compact,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(),
                onPressed: () => widget.onBpmChanged(widget.bpm - 1),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: Text(
                  tr('{0} BPM', [widget.bpm.round()]),
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: delayColor,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              IconButton(
                icon: const Icon(Icons.add, size: 15),
                visualDensity: VisualDensity.compact,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(),
                onPressed: () => widget.onBpmChanged(widget.bpm + 1),
              ),
              const SizedBox(width: 6),
              OutlinedButton(
                onPressed: _handleTapTempo,
                style: OutlinedButton.styleFrom(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 4,
                  ),
                  minimumSize: Size.zero,
                ),
                child: Text(
                  tr('TAP'),
                  style: Theme.of(context).textTheme.labelSmall
                      ?.copyWith(color: ext.textPrimary),
                ),
              ),
            ],
          ),

          // IN / OUT Level Meters
          const _LevelMeters(),
        ],
      ),
    );
  }
}

/// IN / OUT meters fed by the pedal's USB audio. A meter without a real
/// reading is dimmed and says why instead of showing a made-up level.
class _LevelMeters extends ConsumerWidget {
  const _LevelMeters();

  Future<void> _enableInput(BuildContext context, WidgetRef ref) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(tr('Measure the input level?')),
        content: Text(
          tr(
            'The right USB AUDIO channel will carry the DRY guitar and the left one the EFFECTS. The sound of the pedal does not change, but computer recordings will have the dry guitar on the right. You can undo it in SYSTEM > USB AUDIO.',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(tr('Cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(tr('Enable')),
          ),
        ],
      ),
    );
    if (ok != true || !context.mounted) return;
    // Read again: SYSTEM may have changed while the dialog was open.
    final global = ref.read(deviceSettingsProvider).global;
    if (global == null) return;
    ref
        .read(deviceSettingsProvider.notifier)
        .updateGlobal(global.withUsbLeftDry(false).withUsbRightDry(true));
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final levels = ref.watch(meterLevelsProvider);
    final measuring = levels.inDb != null || levels.outDb != null;
    final noReading = tr(
      'No reading: the USB audio of the pedal is not available',
    );
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _LevelMeter(
          key: const ValueKey('meter_in'),
          label: tr('IN'),
          db: levels.inDb,
          hint: measuring ? tr('Click to measure the input level') : noReading,
          onTap: measuring && levels.inDb == null
              ? () => _enableInput(context, ref)
              : null,
        ),
        const SizedBox(width: 12),
        _LevelMeter(
          key: const ValueKey('meter_out'),
          label: tr('OUT'),
          db: levels.outDb,
          hint: measuring
              ? tr('SYSTEM > USB AUDIO sends no EFFECTS channel')
              : noReading,
        ),
      ],
    );
  }
}

class _LevelMeter extends StatelessWidget {
  const _LevelMeter({
    super.key,
    required this.label,
    required this.db,
    required this.hint,
    this.onTap,
  });

  final String label;
  final double? db;

  /// Why there is no reading.
  final String hint;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final ext = Theme.of(context).extension<FxEditorThemeExtension>()!;
    final value = db;
    const floor = Fx200UsbLevels.floorDb;
    return Tooltip(
      message: value == null
          ? hint
          : tr('{0} dBFS (USB audio)', [value.round()]),
      child: InkWell(
        onTap: onTap,
        child: Opacity(
          opacity: value == null ? 0.45 : 1,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(label, style: Theme.of(context).textTheme.labelSmall),
              const SizedBox(width: 6),
              SizedBox(
                width: 96,
                height: 10,
                child: CustomPaint(
                  painter: _LevelMeterPainter(
                    level: value == null ? 0 : 1 - value / floor,
                    ext: ext,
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

class _LevelMeterPainter extends CustomPainter {
  const _LevelMeterPainter({required this.level, required this.ext});

  final double level;
  final FxEditorThemeExtension ext;

  @override
  void paint(Canvas canvas, Size size) {
    final bgPaint = Paint()..color = ext.blockSurface;
    canvas.drawRRect(
      RRect.fromRectAndRadius(Offset.zero & size, const Radius.circular(3)),
      bgPaint,
    );

    const segments = 12;
    final segWidth = (size.width - (segments - 1) * 2) / segments;
    final activeCount = (level * segments).round().clamp(0, segments);

    for (var i = 0; i < activeCount; i++) {
      // 5 dB per segment: amber from -15 dBFS, red from -5 dBFS.
      final color = i >= 11
          ? ext.meterPeak
          : (i >= 9 ? ext.meterMid : ext.meterLow);
      final rect = Rect.fromLTWH(
        i * (segWidth + 2),
        1.5,
        segWidth,
        size.height - 3,
      );
      canvas.drawRRect(
        RRect.fromRectAndRadius(rect, const Radius.circular(1.5)),
        Paint()..color = color,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _LevelMeterPainter oldDelegate) =>
      oldDelegate.level != level;
}
