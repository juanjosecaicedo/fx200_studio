import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fx200_studio/core/theme/editor_theme.dart';
import 'package:fx200_studio/presentation/widgets/nam_dialog.dart';
import 'package:fx200_studio/services/fx200_firmware_updater.dart';
import 'package:fx200_studio/services/fx200_nam_image.dart';
import 'package:material_ui/material_ui.dart';

import 'nam_fixture.dart';

void main() {
  late Directory dir;
  late Fx200NamStore store;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('nam_dialog');
    store = Fx200NamStore(dir);
  });
  tearDown(() => dir.deleteSync(recursive: true));

  void installBase() {
    final b = namBaseBytes();
    File('${dir.path}/base.bin').writeAsBytesSync(b);
    File('${dir.path}/base.json').writeAsStringSync(namManifest(b));
  }

  Future<void> open(WidgetTester tester, NamDialog dialog) async {
    tester.view.physicalSize = const Size(1200, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          theme: buildFxEditorTheme(),
          home: Scaffold(body: dialog),
        ),
      ),
    );
    await tester.pump();
  }

  bool canWrite(WidgetTester tester, [String label = 'WRITE']) =>
      tester
          .widget<FilledButton>(
            find.ancestor(
              of: find.text(label),
              matching: find.bySubtype<FilledButton>(),
            ),
          )
          .onPressed !=
      null;

  testWidgets('without a base it explains it and cannot write', (tester) async {
    await open(tester, NamDialog(store: store, pedalConnected: () => true));
    expect(find.textContaining('no NAM base'), findsOneWidget);
    expect(find.text('WRITE'), findsNothing);
  });

  testWidgets('choose, write, fail, retry and finish', (tester) async {
    installBase();
    final files = <Uint8List>[
      namFile(namModel(channels: 8)),
      namFile(namContainer()),
    ];
    var connected = false;
    final images = <Uint8List>[];
    var events = StreamController<Fx200UpdateEvent>();
    await open(
      tester,
      NamDialog(
        store: store,
        pickCapture: () async => (name: 'a.nam', bytes: files.removeAt(0)),
        pedalConnected: () => connected,
        write: (image) {
          images.add(image);
          return (events = StreamController<Fx200UpdateEvent>()).stream;
        },
      ),
    );
    expect(find.text('Empty'), findsNWidgets(2));

    // A capture the pedal cannot run changes nothing.
    await tester.tap(find.byKey(const ValueKey('nam_choose_0')));
    await tester.pump();
    expect(find.textContaining('too heavy'), findsOneWidget);
    expect(find.text('Empty'), findsNWidgets(2));

    await tester.tap(find.byKey(const ValueKey('nam_choose_0')));
    await tester.pump();
    expect(find.text('Test Amp'), findsOneWidget);
    expect(find.textContaining('CAB off'), findsOneWidget);
    expect(find.textContaining('not in the pedal yet'), findsOneWidget);
    expect(find.textContaining('too heavy'), findsNothing);

    // Needs both the confirmation and the pedal in update mode.
    expect(canWrite(tester), isFalse);
    await tester.tap(find.byType(Checkbox));
    await tester.pump();
    expect(canWrite(tester), isFalse);
    connected = true;
    await tester.pump(const Duration(seconds: 1));
    expect(canWrite(tester), isTrue);

    await tester.tap(find.text('WRITE'));
    await tester.pump();
    expect(images.single[fixtureMap + 1], 0);
    expect(canWrite(tester), isFalse);
    events.add(const Fx200UpdateProgress(5, 10, 'Writing the audio memory'));
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('5 / 10'), findsOneWidget);

    events.add(const Fx200UpdateFinished(error: 'USB lost'));
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('USB lost'), findsOneWidget);
    expect(store.loadSlots(2).written, isFalse);

    expect(canWrite(tester, 'RETRY'), isTrue);
    await tester.tap(find.text('RETRY'));
    await tester.pump();
    expect(images, hasLength(2));
    events.add(const Fx200UpdateFinished());
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('Captures written'), findsOneWidget);
    expect(canWrite(tester), isFalse);
    final saved = store.loadSlots(2);
    expect(saved.written, isTrue);
    expect(saved.slots.first!.capture.name, 'Test Amp');

    await tester.pumpWidget(const SizedBox());
  });
}
