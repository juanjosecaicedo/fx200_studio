import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../services/fx200_level_meter.dart';
import 'device_settings_notifier.dart';
import 'editor_notifier.dart';

/// Where the levels come from; replaced in tests.
final usbLevelsSourceProvider = Provider<Stream<Fx200UsbLevels> Function()>(
  (ref) => fx200UsbLevels,
);

/// Measured only while the pedal is connected and the meters are on screen.
final usbLevelsProvider = StreamProvider.autoDispose<Fx200UsbLevels>((ref) {
  final connected = ref.watch(
    editorProvider.select((s) => s.isHardwareConnected),
  );
  if (!connected) return const Stream<Fx200UsbLevels>.empty();
  return ref.watch(usbLevelsSourceProvider)();
});

/// What the IN / OUT meters show, in dBFS; null = no real reading.
typedef MeterLevels = ({double? inDb, double? outDb});

final meterLevelsProvider = Provider.autoDispose<MeterLevels>((ref) {
  final connected = ref.watch(
    editorProvider.select((s) => s.isHardwareConnected),
  );
  final levels = ref.watch(usbLevelsProvider).value;
  final global = ref.watch(deviceSettingsProvider.select((d) => d.global));
  if (!connected || levels == null || global == null) {
    return (inDb: null, outDb: null);
  }
  return (inDb: levels.inputDb(global), outDb: levels.outputDb(global));
});
