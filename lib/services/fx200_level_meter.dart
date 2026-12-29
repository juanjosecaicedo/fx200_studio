import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'fx200_device_settings.dart';

/// Peak level of the two USB audio channels of the pedal, in dBFS.
class Fx200UsbLevels {
  const Fx200UsbLevels(this.leftDb, this.rightDb);

  static const double floorDb = -60;

  final double leftDb;
  final double rightDb;

  /// Level of what the pedal plays: the loudest channel carrying EFFECTS.
  /// Null when SYSTEM sends no EFFECTS channel over USB.
  double? outputDb(Fx200GlobalSettings s) =>
      _loudest(left: !s.usbLeftDry, right: !s.usbRightDry);

  /// Level of the unprocessed guitar: the loudest channel carrying DRY.
  /// Null when SYSTEM sends no DRY channel over USB.
  double? inputDb(Fx200GlobalSettings s) =>
      _loudest(left: s.usbLeftDry, right: s.usbRightDry);

  double? _loudest({required bool left, required bool right}) {
    if (left && right) return math.max(leftDb, rightDb);
    if (left) return leftDb;
    return right ? rightDb : null;
  }
}

/// Turns a raw stream of interleaved stereo float32 LE samples into one
/// [Fx200UsbLevels] per [blockFrames], with a meter-like release.
class Fx200LevelAccumulator {
  Fx200LevelAccumulator({this.skipFrames = 0});

  /// 50 ms at 44.1 kHz.
  static const int blockFrames = 2205;
  static const double releaseDbPerBlock = 1.5;
  static const int _frameBytes = 8;

  /// Frames still to be ignored (opening the USB stream clicks).
  int skipFrames;

  final BytesBuilder _pending = BytesBuilder(copy: false);
  int _frames = 0;
  double _left = 0;
  double _right = 0;
  double _leftDb = Fx200UsbLevels.floorDb;
  double _rightDb = Fx200UsbLevels.floorDb;

  List<Fx200UsbLevels> add(List<int> chunk) {
    _pending.add(chunk);
    if (_pending.length < _frameBytes) return const <Fx200UsbLevels>[];
    final bytes = _pending.takeBytes();
    final data = ByteData.sublistView(bytes);
    final whole = bytes.length - bytes.length % _frameBytes;
    final out = <Fx200UsbLevels>[];
    for (var o = 0; o < whole; o += _frameBytes) {
      if (skipFrames > 0) {
        skipFrames--;
        continue;
      }
      _left = math.max(_left, data.getFloat32(o, Endian.little).abs());
      _right = math.max(_right, data.getFloat32(o + 4, Endian.little).abs());
      if (++_frames < blockFrames) continue;
      _leftDb = _release(_leftDb, _left);
      _rightDb = _release(_rightDb, _right);
      out.add(Fx200UsbLevels(_leftDb, _rightDb));
      _frames = 0;
      _left = _right = 0;
    }
    if (whole < bytes.length) _pending.add(bytes.sublist(whole));
    return out;
  }

  static double _release(double previousDb, double peak) {
    final db = peak <= 0
        ? Fx200UsbLevels.floorDb
        : 20 * math.log(peak) / math.ln10;
    return math
        .max(db, previousDb - releaseDbPerBlock)
        .clamp(Fx200UsbLevels.floorDb, 0.0);
  }
}

/// Name of the pedal's PipeWire capture node in the output of `pw-dump`, or
/// null. Matched by USB id, never by "default input": the meter must not end
/// up listening to the computer's microphone.
String? fx200CaptureNode(String pwDump) {
  final Object? decoded;
  try {
    decoded = jsonDecode(pwDump);
  } on FormatException {
    return null;
  }
  if (decoded is! List) return null;
  Map<dynamic, dynamic> props(Object? o) {
    final info = o is Map ? o['info'] : null;
    final p = info is Map ? info['props'] : null;
    return p is Map ? p : const <dynamic, dynamic>{};
  }

  final pedals = <Object?>{
    for (final o in decoded)
      if (o is Map &&
          props(o)['media.class'] == 'Audio/Device' &&
          props(o)['device.vendor.id'] == '0x34db' &&
          props(o)['device.product.id'] == '0x8001')
        o['id'],
  };
  for (final o in decoded) {
    final p = props(o);
    if (p['media.class'] == 'Audio/Source' &&
        pedals.contains(p['device.id']) &&
        p['node.name'] is String) {
      return p['node.name'] as String;
    }
  }
  return null;
}

/// Live levels measured on the pedal's USB audio. The stock firmware reports
/// no levels over its control channel, but the pedal is also a sound card.
/// Audio is only measured in memory, never stored. The stream retries while
/// the pedal's sound card is missing; cancelling it stops the capture.
///
/// Linux (PipeWire) only for now: elsewhere the stream is empty.
Stream<Fx200UsbLevels> fx200UsbLevels() {
  const retry = Duration(seconds: 3);
  Process? process;
  var cancelled = false;
  late final StreamController<Fx200UsbLevels> out;

  Future<void> run() async {
    while (!cancelled) {
      try {
        final dump = await Process.run('pw-dump', const <String>[]);
        final node = fx200CaptureNode(dump.stdout as String);
        if (node != null && !cancelled) {
          final p = await Process.start('pw-record', <String>[
            '--target', node, //
            '-P', '{ node.dont-fallback=true node.dont-reconnect=true }',
            '--format', 'f32', '--rate', '44100', '--channels', '2',
            '--latency', '20ms', '--raw', '-',
          ]);
          process = p;
          if (cancelled) p.kill();
          unawaited(p.stderr.drain<void>());
          final levels = Fx200LevelAccumulator(skipFrames: 8820);
          await for (final chunk in p.stdout) {
            if (cancelled) break;
            levels.add(chunk).forEach(out.add);
          }
          p.kill();
          process = null;
        }
      } on ProcessException {
        break; // no PipeWire tools: nothing to retry
      }
      if (!cancelled) await Future<void>.delayed(retry);
    }
    if (!out.isClosed) await out.close();
  }

  out = StreamController<Fx200UsbLevels>(
    onListen: () => Platform.isLinux ? run() : out.close(),
    onCancel: () {
      cancelled = true;
      process?.kill();
    },
  );
  return out.stream;
}
