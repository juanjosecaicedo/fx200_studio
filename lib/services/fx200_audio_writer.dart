import 'dart:typed_data';

import 'fx200_firmware.dart';
import 'fx200_protocol.dart';

const int _imageSize = 0x400000;
const int _block = Fx200FirmwareImage.blockSize;

/// Block numbers of [image] that need writing: after the erase everything is
/// 0xFF already.
List<int> fx200AudioBlocks(Uint8List image) => <int>[
  for (var i = 0; i < image.length ~/ _block; i++)
    if (!_isBlank(image, i * _block)) i,
];

bool _isBlank(Uint8List b, int o) {
  for (var i = o; i < o + _block; i++) {
    if (b[i] != 0xff) return false;
  }
  return true;
}

/// Writes the whole audio flash (U701) of a pedal in update mode. Same
/// commands and order as `fx200/recuperacion/fx200_audio.py`, proven on the
/// real pedal. The erase parameter is always 2 (audio only): the main
/// application, the presets and the update loader itself are never touched, so
/// a failed write can always be repeated from update mode.
void fx200RunAudioWrite(
  Fx200UpdatePort port,
  Uint8List image, {
  void Function(int done, int total, String step)? onProgress,
  void Function(List<String> info)? onDeviceInfo,
  Duration answerTimeout = const Duration(seconds: 3),
  Duration eraseTimeout = const Duration(seconds: 180),
}) {
  final head = ByteData.sublistView(image);
  if (image.length != _imageSize ||
      head.getUint32(0) != 0x46434642 || // "FCFB"
      head.getUint32(0x1000, Endian.little) != 0x412000d1 ||
      head.getUint32(0x2000, Endian.little) != 0x20048000) {
    throw const Fx200UpdateException('This is not an FX200 audio image.');
  }

  void send(int opcode, List<int> body) =>
      port.send(Fx200Protocol.buildRawPacket(opcode, body));

  /// Body of the next [opcode] answer accepted by [ok], or null in time out.
  Uint8List? wait(
    int opcode,
    Duration timeout, {
    bool Function(Uint8List)? ok,
  }) {
    final clock = Stopwatch()..start();
    while (true) {
      final left = (timeout - clock.elapsed).inMilliseconds;
      if (left <= 0) return null;
      final f = port.receive(left < 200 ? left : 200);
      if (f != null && f.opcode == opcode && (ok == null || ok(f.body))) {
        return f.body;
      }
    }
  }

  bool accepted(Uint8List b) => b.isNotEmpty && b[0] == 1;

  final blocks = fx200AudioBlocks(image);
  final total = blocks.length;
  onProgress?.call(0, total, 'Connecting');
  send(0x00, const <int>[0]);
  final body = wait(0x01, answerTimeout);
  if (body == null) {
    throw const Fx200UpdateException('No answer from the FX200 (device info).');
  }
  final info = fx200UpdateInfoStrings(body);
  if (info.isEmpty || info.first != 'FX200') {
    throw Fx200UpdateException(
      'The connected device is not an FX200 in update mode (${info.join(' ')}).',
    );
  }
  onDeviceInfo?.call(info);
  send(0xaa, const <int>[0]);
  if (wait(0xab, answerTimeout) == null) {
    throw const Fx200UpdateException(
      'No answer from the FX200 (update handshake).',
    );
  }

  onProgress?.call(0, total, 'Erasing the audio memory');
  send(0x02, const <int>[2, 0, 0, 0]);
  if (wait(0x03, eraseTimeout, ok: accepted) == null) {
    throw const Fx200UpdateException('The FX200 did not confirm the erase.');
  }

  for (var k = 0; k < total; k++) {
    final i = blocks[k];
    final data = <int>[
      i >> 8,
      i & 0xff,
      ...Uint8List.sublistView(image, i * _block, (i + 1) * _block),
    ];
    var ok = false;
    // Repeating a block is harmless: it writes the same data again.
    for (var attempt = 0; attempt < 4 && !ok; attempt++) {
      send(0x06, data);
      ok = wait(0x07, answerTimeout, ok: accepted) != null;
    }
    if (!ok) {
      throw Fx200UpdateException('The FX200 did not confirm block $i.');
    }
    if ((k + 1) % 16 == 0 || k + 1 == total) {
      onProgress?.call(k + 1, total, 'Writing the audio memory');
    }
  }

  send(0x0c, const <int>[0, 0, 0, 0]);
  if (wait(0x0d, answerTimeout) == null) {
    throw const Fx200UpdateException(
      'No answer from the FX200 (final commit).',
    );
  }
  try {
    send(0xff, const <int>[0]);
  } on Fx200UpdateException {
    // The pedal may restart before the USB write is acknowledged.
  }
  onProgress?.call(total, total, 'Done');
}
