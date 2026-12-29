import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// Why a file cannot be used as a pedal capture. [message] is an English UI
/// text, translated when shown.
class NamCaptureException implements Exception {
  const NamCaptureException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// A NAM A2-Lite capture: the only kind the engine in the pedal can run
/// (`fx200/nam_bench/motor/a2lite-b16`). The checks mirror `captura.py`, the
/// tool that made the captures already proven on the pedal.
class NamCapture {
  const NamCapture({
    required this.name,
    required this.weights,
    required this.gain,
    this.includesCab = false,
  });

  static const int weightCount = 1871;
  static const int weightBytes = weightCount * 4;

  final String name;

  /// [weightCount] little-endian float32.
  final Uint8List weights;

  /// Volume correction that brings the capture to -18 dB, like the plugins.
  final double gain;

  /// The capture already has a cabinet: the pedal's CAB should be off.
  final bool includesCab;

  static final List<int> _kernels = <int>[
    ...List<int>.filled(14, 6),
    15,
    15,
    ...List<int>.filled(7, 6),
  ];
  static const List<int> _dilationRun = <int>[1, 3, 7, 17, 41, 101, 239];
  static const List<int> _dilations = <int>[
    ..._dilationRun,
    ..._dilationRun,
    1,
    13,
    ..._dilationRun,
  ];

  /// Reads a `.nam` (JSON) or `.namb` (binary) file.
  factory NamCapture.parse(Uint8List bytes, {required String fileName}) {
    final base = fileName.replaceFirst(RegExp(r'\.namb?$'), '');
    if (bytes.length > 4 &&
        ascii.decode(bytes.sublist(0, 4), allowInvalid: true) == 'BMAN') {
      return _parseBinary(bytes, base);
    }
    final Object? root;
    try {
      root = jsonDecode(utf8.decode(bytes));
    } on FormatException {
      throw const NamCaptureException('This is not a valid .nam file.');
    }
    if (root is! Map<String, dynamic>) {
      throw const NamCaptureException('This is not a valid .nam file.');
    }
    final models = <Object?>[];
    if (root['architecture'] == 'SlimmableContainer') {
      final config = root['config'];
      final subs = config is Map ? config['submodels'] : null;
      if (subs is! List) {
        throw const NamCaptureException('The capture has an unknown format.');
      }
      for (final s in subs) {
        models.add(s is Map ? s['model'] : null);
      }
    } else {
      models.add(root);
    }
    String? why;
    for (final m in models) {
      final problem = _problem(m);
      if (problem != null) {
        why ??= problem;
        continue;
      }
      final model = m as Map<String, dynamic>;
      final own = model['metadata'], outer = root['metadata'];
      Object? meta(String key) =>
          (own is Map ? own[key] : null) ?? (outer is Map ? outer[key] : null);
      final name = meta('name');
      return NamCapture(
        name: name is String && name.trim().isNotEmpty ? name.trim() : base,
        weights: _pack(model['weights'] as List<dynamic>),
        gain: _gainFor(meta('loudness')),
        includesCab: '${meta('gear_type')}'.toLowerCase().contains('cab'),
      );
    }
    throw NamCaptureException(why ?? 'The capture is empty.');
  }

  /// Null when [m] is exactly A2-Lite, otherwise the reason.
  static String? _problem(Object? m) {
    const unknown = 'The capture has an unknown format.';
    const notA2 =
        'This capture is not NAM A2. The pedal only runs A2 captures (full or Lite).';
    const variant = 'This A2 variant is not supported by the pedal.';
    if (m is! Map<String, dynamic>) return unknown;
    final config = m['config'];
    if (m['architecture'] != 'WaveNet') return notA2;
    if (config is! Map) return unknown;
    final layers = config['layers'];
    if (layers is! List || layers.isEmpty) return unknown;
    final l = layers.first;
    if (layers.length != 1 || l is! Map) return notA2;
    if (!_same(l['kernel_sizes'], _kernels) ||
        !_same(l['dilations'], _dilations)) {
      return notA2;
    }
    if (l['channels'] != 3 || l['bottleneck'] != 3) {
      return 'This A2 capture has no Lite version and is too heavy for the pedal.';
    }
    final n = _kernels.length;
    final gating = l['gating_mode'];
    final secondary = l['secondary_activation'];
    final head1x1 = l['head1x1'], layer1x1 = l['layer1x1'];
    if (head1x1 is! Map || layer1x1 is! Map) return unknown;
    final ok =
        l['input_size'] == 1 &&
        l['condition_size'] == 1 &&
        _same(l['head'], const <String, Object>{
          'out_channels': 1,
          'kernel_size': 16,
          'bias': true,
        }) &&
        _same(
          l['activation'],
          List<Object>.filled(n, const <String, Object>{
            'type': 'LeakyReLU',
            'negative_slope': 0.01,
          }),
        ) &&
        (!l.containsKey('gating_mode') ||
            _same(gating, List<String>.filled(n, 'none'))) &&
        (secondary == null || (secondary is List && !secondary.any(_truthy))) &&
        !l.entries.any(
          (e) =>
              '${e.key}'.endsWith('_film') &&
              !(e.value is Map && (e.value as Map)['active'] == false),
        ) &&
        head1x1['active'] == false &&
        layer1x1['active'] == true &&
        (layer1x1['groups'] ?? 1) == 1 &&
        (l['groups_input'] ?? 1) == 1 &&
        (l['groups_input_mixin'] ?? 1) == 1 &&
        !_truthy(l['slimmable']) &&
        !_truthy(config['head']);
    if (!ok) return variant;
    if ((m['sample_rate'] ?? 48000) != 48000) {
      return 'The capture must be made at 48000 Hz.';
    }
    final w = m['weights'];
    if (w is! List ||
        w.length != weightCount ||
        !w.every((x) => x is num && x.abs() <= 3.4028234663852886e38)) {
      return 'The capture is damaged.';
    }
    return null;
  }

  static bool _truthy(Object? v) =>
      !(v == null ||
          v == false ||
          v == 0 ||
          v == '' ||
          (v is Iterable && v.isEmpty) ||
          (v is Map && v.isEmpty));

  static bool _same(Object? a, Object? b) {
    if (a is List && b is List) {
      if (a.length != b.length) return false;
      for (var i = 0; i < a.length; i++) {
        if (!_same(a[i], b[i])) return false;
      }
      return true;
    }
    if (a is Map && b is Map) {
      return a.length == b.length &&
          a.keys.every((k) => b.containsKey(k) && _same(a[k], b[k]));
    }
    return a == b;
  }

  static Uint8List _pack(List<dynamic> w) {
    final d = ByteData(weightBytes);
    for (var i = 0; i < weightCount; i++) {
      d.setFloat32(i * 4, (w[i] as num).toDouble(), Endian.little);
    }
    return d.buffer.asUint8List();
  }

  static double _gainFor(Object? loudness) {
    final db = loudness is num && loudness.isFinite ? -18.0 - loudness : 0.0;
    return math.pow(10, db.clamp(-20.0, 20.0) / 20).toDouble();
  }

  /// `tone-3000/nam-binary-loader` format, A2-Lite only: the model description
  /// must be byte for byte the known one.
  static NamCapture _parseBinary(Uint8List b, String name) {
    const damaged = NamCaptureException(
      'The capture is damaged or is not A2-Lite.',
    );
    if (b.length != 7980) throw damaged;
    final d = ByteData.sublistView(b);
    int u32(int i) => d.getUint32(i * 4, Endian.little);
    final crcInput = Uint8List(b.length - 4)
      ..setRange(0, 24, b)
      ..setRange(24, b.length - 4, b, 28);
    if (u32(1) & 0xffff != 1 ||
        u32(2) != b.length ||
        u32(3) != 496 ||
        u32(4) != weightCount ||
        u32(6) != _crc32(crcInput) ||
        sha256.convert(b.sublist(80, 496)).toString() !=
            'e1313e361ed34f088bafef37485d7abbd42a2ab06dd697ad654ac3ed180cd9b1' ||
        d.getFloat64(36, Endian.little) != 48000) {
      throw damaged;
    }
    for (var i = 0; i < weightCount; i++) {
      if (!d.getFloat32(496 + i * 4, Endian.little).isFinite) throw damaged;
    }
    return NamCapture(
      name: name,
      weights: b.sublist(496),
      gain: _gainFor(b[35] & 1 == 1 ? d.getFloat64(44, Endian.little) : null),
    );
  }

  static int _crc32(Uint8List b) {
    var c = 0xffffffff;
    for (final x in b) {
      c ^= x;
      for (var i = 0; i < 8; i++) {
        c = c & 1 == 1 ? (c >> 1) ^ 0xedb88320 : c >> 1;
      }
    }
    return c ^ 0xffffffff;
  }
}
