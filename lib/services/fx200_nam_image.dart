import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../core/app_dirs.dart';
import '../models/nam_capture.dart';

/// One capture place in the pedal: [capture] sounds when AMP model [amp]
/// (1..58, the pedal's own numbering) is selected.
class Fx200NamSlot {
  const Fx200NamSlot({required this.amp, required this.capture});
  final int amp;
  final NamCapture capture;

  Map<String, Object> toJson() => <String, Object>{
    'amp': amp,
    'name': capture.name,
    'gain': capture.gain,
    'cab': capture.includesCab,
    'weights': base64Encode(capture.weights),
  };

  factory Fx200NamSlot.fromJson(Map<String, dynamic> j) {
    final weights = base64Decode(j['weights'] as String);
    if (weights.length != NamCapture.weightBytes) {
      throw const FormatException('Bad capture size.');
    }
    return Fx200NamSlot(
      amp: j['amp'] as int,
      capture: NamCapture(
        name: j['name'] as String,
        weights: weights,
        gain: (j['gain'] as num).toDouble(),
        includesCab: j['cab'] == true,
      ),
    );
  }
}

/// The audio flash (U701, 4 MB) of the user's own pedal with the NAM engine
/// installed, plus where its captures live. Made by
/// `fx200/nam_fijo/exportar_editor.py`; it holds data of that unit, so it is
/// kept in the settings folder and never shipped with the app.
class Fx200NamBase {
  Fx200NamBase._(
    this.bytes,
    this.version,
    this._weights,
    this._table,
    this._map,
  );

  static const int imageSize = 0x400000;
  static const int ampCount = 58;
  static const int unmapped = 0xff;

  /// Flash areas the official firmware leaves empty: captures and their tables
  /// can only be inside them.
  static const List<(int, int)> _free = <(int, int)>[
    (0xf8a00, 0x100000),
    (0x3f4000, 0x400000),
  ];

  final Uint8List bytes;
  final String version;
  final List<int> _weights;
  final int _table;
  final int _map;

  int get slotCount => _weights.length;

  factory Fx200NamBase.parse(Uint8List bytes, String manifest) {
    final j = jsonDecode(manifest) as Map<String, dynamic>;
    if (j['format'] != 1 || bytes.length != imageSize) {
      throw const FormatException('Unknown NAM base.');
    }
    if (sha256.convert(bytes).toString() != j['sha256']) {
      throw const FormatException('The NAM base is damaged.');
    }
    final weights = (j['weights'] as List<dynamic>).cast<int>();
    final base = Fx200NamBase._(
      bytes,
      j['version'] as String,
      weights,
      j['table'] as int,
      j['map'] as int,
    );
    base._check();
    return base;
  }

  void _check() {
    final d = ByteData.sublistView(bytes);
    int u32(int o) => d.getUint32(o, Endian.little);
    final ranges = <(int, int)>[
      for (final w in _weights) (w, w + NamCapture.weightBytes),
      (_table, _table + 8 * slotCount),
      (_map, _map + ampCount + 1),
    ]..sort((a, b) => a.$1.compareTo(b.$1));
    var last = 0;
    var ok =
        slotCount > 0 &&
        ascii.decode(bytes.sublist(0, 4), allowInvalid: true) == 'FCFB' &&
        u32(0x1000) == 0x412000d1 &&
        u32(0x2000) == 0x20048000;
    for (final (start, end) in ranges) {
      ok =
          ok && start >= last && _free.any((f) => start >= f.$1 && end <= f.$2);
      last = end;
    }
    // The engine's own table must point at those weights.
    for (var i = 0; ok && i < slotCount; i++) {
      ok = u32(_table + 8 * i) == 0x60000000 + _weights[i];
    }
    for (var a = 0; ok && a <= ampCount; a++) {
      ok = bytes[_map + a] == unmapped || bytes[_map + a] < slotCount;
    }
    if (!ok) throw const FormatException('The NAM base is not consistent.');
  }

  /// The whole flash with [slots] (null = empty place) installed. Only the
  /// weights, their volume and the AMP map differ from the base.
  Uint8List build(List<Fx200NamSlot?> slots) {
    if (slots.length != slotCount) {
      throw ArgumentError('Expected $slotCount places.');
    }
    final out = Uint8List.fromList(bytes);
    final d = ByteData.sublistView(out);
    out.fillRange(_map, _map + ampCount + 1, unmapped);
    for (var i = 0; i < slots.length; i++) {
      final s = slots[i];
      if (s == null) continue;
      final c = s.capture;
      if (s.amp < 1 || s.amp > ampCount || out[_map + s.amp] != unmapped) {
        throw ArgumentError('AMP ${s.amp} is invalid or repeated.');
      }
      if (c.weights.length != NamCapture.weightBytes ||
          !(c.gain >= 0.09 && c.gain <= 10.01)) {
        throw ArgumentError('Capture "${c.name}" is not valid.');
      }
      out.setRange(
        _weights[i],
        _weights[i] + NamCapture.weightBytes,
        c.weights,
      );
      // Rounded like the image builder, so both tools give the same bytes.
      d.setFloat32(
        _table + 8 * i + 4,
        double.parse(c.gain.toStringAsFixed(8)),
        Endian.little,
      );
      out[_map + s.amp] = i;
    }
    return out;
  }
}

/// `nam/` in the settings folder: the base and the captures chosen by the
/// user. All access is synchronous: files are small and local.
class Fx200NamStore {
  Fx200NamStore(this.dir);

  static Fx200NamStore? forUser() {
    final d = fx200SettingsDir();
    if (d == null) return null;
    return Fx200NamStore(Directory('${d.path}${Platform.pathSeparator}nam'));
  }

  final Directory dir;

  File _file(String name) => File('${dir.path}${Platform.pathSeparator}$name');

  /// Null when no base was installed; throws [FormatException] if unusable.
  Fx200NamBase? loadBase() {
    final bin = _file('base.bin'), json = _file('base.json');
    if (!bin.existsSync() || !json.existsSync()) return null;
    try {
      return Fx200NamBase.parse(bin.readAsBytesSync(), json.readAsStringSync());
    } on FormatException {
      rethrow;
    } catch (e) {
      throw FormatException('Unknown NAM base ($e).');
    }
  }

  /// Saved places. `written` is false while a write to the pedal has not
  /// finished.
  ({bool written, List<Fx200NamSlot?> slots}) loadSlots(int count) {
    final f = _file('slots.json');
    if (f.existsSync()) {
      try {
        final j = jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
        final list = (j['slots'] as List<dynamic>)
            .map(
              (e) => e == null
                  ? null
                  : Fx200NamSlot.fromJson(e as Map<String, dynamic>),
            )
            .toList();
        if (list.length == count) {
          return (written: j['written'] == true, slots: list);
        }
      } catch (_) {
        // Damaged file: start with empty places; nothing is sent by itself.
      }
    }
    return (written: false, slots: List<Fx200NamSlot?>.filled(count, null));
  }

  void saveSlots(List<Fx200NamSlot?> slots, {required bool written}) {
    dir.createSync(recursive: true);
    final tmp = _file('slots.json.tmp');
    tmp.writeAsStringSync(
      jsonEncode(<String, Object>{
        'written': written,
        'slots': <Object?>[for (final s in slots) s?.toJson()],
      }),
      flush: true,
    );
    tmp.renameSync(_file('slots.json').path);
  }
}
