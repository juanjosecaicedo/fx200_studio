import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:fx200_studio/models/nam_capture.dart';
import 'package:fx200_studio/services/fx200_audio_writer.dart';
import 'package:fx200_studio/services/fx200_firmware.dart';
import 'package:fx200_studio/services/fx200_nam_image.dart';
import 'package:fx200_studio/services/fx200_protocol.dart';

import 'nam_fixture.dart';

NamCapture _parse(Object? json) =>
    NamCapture.parse(namFile(json), fileName: 'My amp.nam');

Matcher _fails(String part) => throwsA(
  isA<NamCaptureException>().having(
    (e) => e.message,
    'message',
    contains(part),
  ),
);

/// Pedal in update mode that keeps what is written to its audio flash.
class _Pedal implements Fx200UpdatePort {
  _Pedal({this.deafBlock, this.deafTimes = 0, this.name = 'FX200'});
  final int? deafBlock;
  final int deafTimes;
  final String name;
  int _ignored = 0;
  final List<int> ops = <int>[];
  final List<List<int>> erases = <List<int>>[];
  final Uint8List flash = Uint8List(0x400000);
  final List<({int opcode, Uint8List body})> _out = [];

  @override
  void send(Uint8List packet) {
    expect(Fx200Protocol.verifyFrame(packet), isTrue);
    final op = packet[5];
    final body = packet.sublist(6, 5 + (packet[3] | packet[4] << 8));
    ops.add(op);
    void answer(int o, List<int> b) =>
        _out.add((opcode: o, body: Uint8List.fromList(b)));
    switch (op) {
      case 0x00:
        answer(0x01, [...name.codeUnits, 0, 0, ...'V1.0.0'.codeUnits]);
      case 0xaa:
        answer(0xab, [0xff]);
      case 0x02:
        erases.add(body);
        flash.fillRange(0, flash.length, 0xff);
        answer(0x03, [1]);
      case 0x06:
        final i = body[0] << 8 | body[1];
        if (i == deafBlock && _ignored < deafTimes) {
          _ignored++;
          return;
        }
        flash.setAll(i * 512, body.sublist(2));
        answer(0x07, [1]);
      case 0x0c:
        answer(0x0d, [0xff]);
      case 0xff:
        break;
      default:
        fail('unexpected command $op');
    }
  }

  @override
  ({int opcode, Uint8List body})? receive(int timeoutMs) =>
      _out.isEmpty ? null : _out.removeAt(0);
}

void main() {
  group('NamCapture', () {
    test('takes the Lite version of a full A2 file', () {
      final c = _parse(namContainer());
      expect(c.name, 'Test Amp');
      expect(c.includesCab, isTrue);
      expect(c.weights.length, NamCapture.weightBytes);
      final d = ByteData.sublistView(c.weights);
      expect(d.getFloat32(4 * 4096 ~/ 4, Endian.little), 1024 / 4096);
      expect(c.gain, closeTo(math.pow(10, -6 / 20), 1e-12));
    });

    test('a plain Lite file uses its file name', () {
      final c = _parse(namModel());
      expect((c.name, c.includesCab), ('My amp', false));
    });

    test('rejects what the pedal cannot run, saying why', () {
      expect(() => _parse(namModel(channels: 8)), _fails('too heavy'));
      expect(() => _parse(namModel()..['architecture'] = 'LSTM'), _fails('A2'));
      expect(
        () => _parse(namModel()..['sample_rate'] = 44100),
        _fails('48000'),
      );
      expect(
        () => _parse(namModel()..['weights'] = <double>[1, 2]),
        _fails('damaged'),
      );
      expect(() => _parse(<int>[1]), _fails('valid'));
      expect(() => _parse(<String, Object?>{}), _fails('A2'));
      final film = namModel();
      final layer = ((film['config']! as Map)['layers'] as List).first as Map;
      layer['conv_pre_film'] = <String, Object?>{'active': true};
      expect(() => _parse(film), _fails('variant'));
      expect(
        () => NamCapture.parse(
          Uint8List.fromList('BMAN1234'.codeUnits),
          fileName: 'x.namb',
        ),
        _fails('damaged'),
      );
      expect(
        () => NamCapture.parse(
          Uint8List.fromList(<int>[0xff, 0xfe, 1, 2, 3]),
          fileName: 'x.nam',
        ),
        _fails('valid'),
      );
    });
  });

  group('Fx200NamBase', () {
    final bytes = namBaseBytes();
    final a = _parse(namModel()), b = _parse(namModel(seed: 1));

    test('writes weights, volume and AMP map, and nothing else', () {
      final base = Fx200NamBase.parse(bytes, namManifest(bytes));
      final out = base.build([
        Fx200NamSlot(amp: 58, capture: a),
        Fx200NamSlot(amp: 1, capture: b),
      ]);
      const n = NamCapture.weightBytes;
      expect(out.sublist(fixtureWeights[0], fixtureWeights[0] + n), a.weights);
      expect(out.sublist(fixtureWeights[1], fixtureWeights[1] + n), b.weights);
      expect(out[fixtureMap + 58], 0);
      expect(out[fixtureMap + 1], 1);
      expect(
        ByteData.sublistView(out).getFloat32(fixtureTable + 4, Endian.little),
        closeTo(a.gain, 1e-6),
      );
      for (var i = 0; i < out.length; i++) {
        if (out[i] == bytes[i]) continue;
        final expected =
            fixtureWeights.any((w) => i >= w && i < w + n) ||
            (i >= fixtureTable && i < fixtureTable + 16 && i % 8 >= 4) ||
            (i >= fixtureMap && i <= fixtureMap + 58);
        if (!expected) fail('changed 0x${i.toRadixString(16)}');
      }
    });

    test('empty places leave their AMP with the original sound', () {
      final base = Fx200NamBase.parse(bytes, namManifest(bytes));
      final out = base.build([null, null]);
      expect(out.sublist(fixtureMap, fixtureMap + 59), everyElement(0xff));
    });

    test('refuses repeated or impossible AMPs', () {
      final base = Fx200NamBase.parse(bytes, namManifest(bytes));
      for (final amps in const <(int, int)>[(3, 3), (0, 1), (59, 1)]) {
        expect(
          () => base.build([
            Fx200NamSlot(amp: amps.$1, capture: a),
            Fx200NamSlot(amp: amps.$2, capture: b),
          ]),
          throwsArgumentError,
        );
      }
    });

    test('refuses a damaged base or one that would touch the firmware', () {
      final bad = Uint8List.fromList(bytes)..[5] ^= 1;
      expect(
        () => Fx200NamBase.parse(bad, namManifest(bytes)),
        throwsFormatException,
      );
      for (final change in <Map<String, Object?>>[
        {'format': 2},
        {'map': 0x2000},
        {'table': 0x3f4104},
        {
          'weights': [0x3f5000, 0xf8a00],
        },
        {
          'weights': [0xf8a00, 0x3ff000],
        },
      ]) {
        expect(
          () => Fx200NamBase.parse(bytes, namManifest(bytes, change: change)),
          throwsFormatException,
          reason: '$change',
        );
      }
    });

    test('the store remembers the captures', () {
      final dir = Directory.systemTemp.createTempSync('nam_store');
      addTearDown(() => dir.deleteSync(recursive: true));
      final store = Fx200NamStore(dir);
      expect(store.loadBase(), isNull);
      expect(store.loadSlots(2).slots, [null, null]);
      store.saveSlots([null, Fx200NamSlot(amp: 9, capture: b)], written: true);
      final r = store.loadSlots(2);
      expect(r.written, isTrue);
      expect(r.slots[0], isNull);
      expect((r.slots[1]!.amp, r.slots[1]!.capture.gain), (9, b.gain));
      expect(r.slots[1]!.capture.weights, b.weights);
      expect(store.loadSlots(7).slots, everyElement(isNull));
      File('${dir.path}/slots.json').writeAsStringSync('{broken');
      expect(store.loadSlots(2).slots, [null, null]);
    });
  });

  group('fx200RunAudioWrite', () {
    final image = namBaseBytes();
    const short = Duration(milliseconds: 5);

    test('erases only the audio and leaves an identical flash', () {
      final pedal = _Pedal();
      final steps = <String>{};
      fx200RunAudioWrite(pedal, image, onProgress: (d, t, s) => steps.add(s));
      expect(pedal.erases, [
        [2, 0, 0, 0],
      ]);
      expect(pedal.flash, image);
      expect(pedal.ops.sublist(0, 3), [0x00, 0xaa, 0x02]);
      expect(pedal.ops.sublist(pedal.ops.length - 2), [0x0c, 0xff]);
      expect(
        pedal.ops.where((o) => o == 0x06).length,
        fx200AudioBlocks(image).length,
      );
      expect(steps.last, 'Done');
    });

    test('repeats a block without answer, then gives up', () {
      final i = fx200AudioBlocks(image).last;
      final pedal = _Pedal(deafBlock: i, deafTimes: 3);
      fx200RunAudioWrite(pedal, image, answerTimeout: short);
      expect(pedal.flash, image);
      final deaf = _Pedal(deafBlock: i, deafTimes: 99);
      expect(
        () => fx200RunAudioWrite(deaf, image, answerTimeout: short),
        throwsA(isA<Fx200UpdateException>()),
      );
      expect(deaf.ops, isNot(contains(0xff)));
    });

    test('never erases another device or for a wrong image', () {
      final other = _Pedal(name: 'GE300');
      expect(
        () => fx200RunAudioWrite(other, image, answerTimeout: short),
        throwsA(isA<Fx200UpdateException>()),
      );
      expect(other.erases, isEmpty);
      final pedal = _Pedal();
      for (final bad in [Uint8List(0x400000), Uint8List(16)]) {
        expect(
          () => fx200RunAudioWrite(pedal, bad),
          throwsA(isA<Fx200UpdateException>()),
        );
      }
      expect(pedal.ops, isEmpty);
    });
  });
}
