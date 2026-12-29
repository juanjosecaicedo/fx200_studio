import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fx200_studio/core/theme/editor_theme.dart';
import 'package:fx200_studio/domain/entities/preset.dart';
import 'package:fx200_studio/presentation/state/device_settings_notifier.dart';
import 'package:fx200_studio/presentation/state/editor_notifier.dart';
import 'package:fx200_studio/presentation/state/editor_state.dart';
import 'package:fx200_studio/presentation/state/usb_levels_provider.dart';
import 'package:fx200_studio/presentation/widgets/editor_bottom_bar.dart';
import 'package:fx200_studio/services/fx200_device_settings.dart';
import 'package:fx200_studio/services/fx200_level_meter.dart';
import 'package:material_ui/material_ui.dart';

Fx200GlobalSettings _settings({bool leftDry = false, bool rightDry = false}) =>
    Fx200GlobalSettings.fromBody(Uint8List(Fx200GlobalSettings.length))
        .withUsbLeftDry(leftDry)
        .withUsbRightDry(rightDry);

Uint8List _audio(int frames, double left, double right) {
  final d = ByteData(frames * 8);
  for (var i = 0; i < frames; i++) {
    d.setFloat32(i * 8, left, Endian.little);
    d.setFloat32(i * 8 + 4, right, Endian.little);
  }
  return d.buffer.asUint8List();
}

class _Editor extends EditorNotifier {
  _Editor(this.connected);
  final bool connected;
  @override
  EditorState build() => EditorState(
    preset: null,
    selectedBlockId: null,
    catalog: const <CatalogModel>[],
    isHardwareConnected: connected,
  );
}

class _Settings extends DeviceSettingsNotifier {
  _Settings(this.initial);
  final Fx200GlobalSettings initial;
  @override
  DeviceSettingsState build() => DeviceSettingsState(global: initial);
  @override
  void updateGlobal(Fx200GlobalSettings next) =>
      state = state.copyWith(global: next);
}

Map<String, Object?> _node(int id, Map<String, Object?> props) =>
    <String, Object?>{
      'id': id,
      'info': <String, Object?>{'props': props},
    };

void main() {
  group('Fx200LevelAccumulator', () {
    const block = Fx200LevelAccumulator.blockFrames;

    test('measures each channel, whatever the chunk sizes', () {
      final meter = Fx200LevelAccumulator();
      final audio = _audio(block, 0.1, -0.5);
      final out = <Fx200UsbLevels>[];
      for (var i = 0; i < audio.length; i += 1001) {
        final end = i + 1001 < audio.length ? i + 1001 : audio.length;
        out.addAll(meter.add(audio.sublist(i, end)));
      }
      expect(out, hasLength(1));
      expect(out.single.leftDb, closeTo(-20, 0.01));
      expect(out.single.rightDb, closeTo(-6.02, 0.01));
    });

    test('skips the opening click and falls gradually to silence', () {
      final meter = Fx200LevelAccumulator(skipFrames: 10);
      expect(meter.add(_audio(10, 1, 1)), isEmpty);
      expect(meter.add(_audio(block, 0.1, 0)).single.leftDb, closeTo(-20, .01));
      final silent = meter.add(_audio(block * 40, 0, 0));
      expect(silent.first.leftDb, closeTo(-21.5, 0.01));
      expect(silent.last.leftDb, Fx200UsbLevels.floorDb);
    });
  });

  test('IN and OUT follow the EFFECTS / DRY routing of SYSTEM', () {
    const l = Fx200UsbLevels(-10, -30);
    expect(l.outputDb(_settings()), -10);
    expect(l.inputDb(_settings()), isNull);
    expect(l.outputDb(_settings(rightDry: true)), -10);
    expect(l.inputDb(_settings(rightDry: true)), -30);
    expect(l.inputDb(_settings(leftDry: true)), -10);
    expect(l.outputDb(_settings(leftDry: true, rightDry: true)), isNull);
  });

  test('only the capture node of the pedal is accepted', () {
    final mic = _node(5, {
      'media.class': 'Audio/Source',
      'device.id': 4,
      'node.name': 'laptop_mic',
    });
    final pedal = _node(94, {
      'media.class': 'Audio/Device',
      'device.vendor.id': '0x34db',
      'device.product.id': '0x8001',
    });
    final sink = _node(107, {
      'media.class': 'Audio/Sink',
      'device.id': 94,
      'node.name': 'fx200_out',
    });
    final source = _node(109, {
      'media.class': 'Audio/Source',
      'device.id': 94,
      'node.name': 'fx200_in',
    });
    expect(
      fx200CaptureNode(jsonEncode([mic, sink, source, pedal])),
      'fx200_in',
    );
    expect(fx200CaptureNode(jsonEncode([mic, pedal, sink])), isNull);
    expect(fx200CaptureNode(jsonEncode([mic])), isNull);
    expect(fx200CaptureNode('not json'), isNull);
  });

  Future<ProviderContainer> pump(
    WidgetTester tester, {
    required bool connected,
    required Stream<Fx200UsbLevels> Function() source,
  }) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          editorProvider.overrideWith(() => _Editor(connected)),
          deviceSettingsProvider.overrideWith(() => _Settings(_settings())),
          usbLevelsSourceProvider.overrideWithValue(source),
        ],
        child: MaterialApp(
          theme: buildFxEditorTheme(),
          home: Scaffold(body: EditorBottomBar(bpm: 120, onBpmChanged: (_) {})),
        ),
      ),
    );
    return ProviderScope.containerOf(
      tester.element(find.byType(EditorBottomBar)),
    );
  }

  testWidgets('meters show readings, and IN can be enabled', (tester) async {
    final levels = StreamController<Fx200UsbLevels>();
    addTearDown(levels.close);
    final container = await pump(
      tester,
      connected: true,
      source: () => levels.stream,
    );
    expect(find.byTooltip('Click to measure the input level'), findsNothing);

    levels.add(const Fx200UsbLevels(-12, -40));
    await tester.pumpAndSettle();
    expect(find.byTooltip('-12 dBFS (USB audio)'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('meter_in')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(container.read(deviceSettingsProvider).global!.usbRightDry, isFalse);

    await tester.tap(find.byKey(const ValueKey('meter_in')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Enable'));
    await tester.pumpAndSettle();
    final s = container.read(deviceSettingsProvider).global!;
    expect((s.usbLeftDry, s.usbRightDry), (false, true));
    expect(find.byTooltip('-40 dBFS (USB audio)'), findsOneWidget);
  });

  testWidgets('nothing is captured or shown while disconnected', (
    tester,
  ) async {
    var opened = false;
    await pump(
      tester,
      connected: false,
      source: () {
        opened = true;
        return const Stream<Fx200UsbLevels>.empty();
      },
    );
    await tester.pumpAndSettle();
    expect(opened, isFalse);
    expect(
      find.byTooltip('No reading: the USB audio of the pedal is not available'),
      findsNWidgets(2),
    );
  });
}
