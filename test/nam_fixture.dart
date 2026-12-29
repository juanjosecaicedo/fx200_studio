import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:fx200_studio/models/nam_capture.dart';

/// A2 model with invented weights; [channels] 3 is Lite, 8 is full.
Map<String, Object?> namModel({int channels = 3, double seed = 0}) {
  const run = <int>[1, 3, 7, 17, 41, 101, 239];
  return <String, Object?>{
    'version': '0.7.0',
    'architecture': 'WaveNet',
    'sample_rate': 48000,
    'metadata': <String, Object?>{'loudness': -12.0},
    'config': <String, Object?>{
      'head': null,
      'layers': <Object?>[
        <String, Object?>{
          'input_size': 1,
          'condition_size': 1,
          'channels': channels,
          'bottleneck': channels,
          'kernel_sizes': <int>[
            for (var i = 0; i < 23; i++) i == 14 || i == 15 ? 15 : 6,
          ],
          'dilations': <int>[...run, ...run, 1, 13, ...run],
          'activation': <Object?>[
            for (var i = 0; i < 23; i++)
              <String, Object?>{'type': 'LeakyReLU', 'negative_slope': 0.01},
          ],
          'head': <String, Object?>{
            'out_channels': 1,
            'kernel_size': 16,
            'bias': true,
          },
          'head1x1': <String, Object?>{'active': false},
          'layer1x1': <String, Object?>{'active': true, 'groups': 1},
          'conv_pre_film': <String, Object?>{'active': false},
        },
      ],
    },
    'weights': <double>[
      for (var i = 0; i < NamCapture.weightCount; i++) seed + i / 4096,
    ],
  };
}

Uint8List namFile(Object? json) =>
    Uint8List.fromList(utf8.encode(jsonEncode(json)));

/// Full A2 file as published: full and Lite versions together.
Map<String, Object?> namContainer({String gear = 'amp_cab'}) =>
    <String, Object?>{
      'architecture': 'SlimmableContainer',
      'metadata': <String, Object?>{'name': 'Test Amp', 'gear_type': gear},
      'config': <String, Object?>{
        'submodels': <Object?>[
          <String, Object?>{'model': namModel(channels: 8)},
          <String, Object?>{'model': namModel()},
        ],
      },
    };

const List<int> fixtureWeights = <int>[0xf8a00, 0x3f5000];
const int fixtureTable = 0x3f4100;
const int fixtureMap = 0x3f4200;

/// Invented 4 MB audio flash with two capture places.
Uint8List namBaseBytes() {
  final b = Uint8List(0x400000)..fillRange(0, 0x400000, 0xff);
  final d = ByteData.sublistView(b);
  b.setAll(0, 'FCFB'.codeUnits);
  d.setUint32(0x1000, 0x412000d1, Endian.little);
  d.setUint32(0x2000, 0x20048000, Endian.little);
  for (var i = 0; i < fixtureWeights.length; i++) {
    d.setUint32(
      fixtureTable + 8 * i,
      0x60000000 + fixtureWeights[i],
      Endian.little,
    );
    d.setFloat32(fixtureTable + 8 * i + 4, 1, Endian.little);
  }
  return b;
}

String namManifest(Uint8List base, {Map<String, Object?>? change}) =>
    jsonEncode(<String, Object?>{
      'format': 1,
      'version': 'test',
      'sha256': sha256.convert(base).toString(),
      'weights': fixtureWeights,
      'table': fixtureTable,
      'map': fixtureMap,
      ...?change,
    });
