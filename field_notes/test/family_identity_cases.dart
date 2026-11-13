part of 'device_connection_test.dart';

void familyIdentityTests() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final secure = <String, String>{};
  late Directory dir;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('fn_family');
    secure.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.llfbandit.record/messages'),
          (c) async => null,
        );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
          (c) async {
            final a = c.arguments as Map;
            if (c.method == 'read') return secure[a['key']];
            if (c.method == 'write') {
              secure[a['key'] as String] = a['value'] as String;
            }
            if (c.method == 'delete') secure.remove(a['key']);
            return null;
          },
        );
  });
  tearDown(() {
    DeviceConnection.debugRequest = null;
    DeviceConnection.debugIdentityRequest = null;
    DeviceConnection.debugReason = null;
    GoogleSignInSession.debugIdToken = null;
    GoogleSignInSession.debugRequired = null;
    dir.deleteSync(recursive: true);
  });

  test(
    'proof hash is the hash the service stores and is not the secret',
    () async {
      final secret = await DeviceConnection().secret();
      final hash = await DeviceConnection().proofHash();
      expect(hash, sha256.convert(utf8.encode('Bearer $secret')).toString());
      expect(hash, isNot(secret));
      expect(hash, matches(RegExp(r'^[a-f0-9]{64}$')));
    },
  );

  final captureKey = GlobalKey();
  Future<void> openConnect(WidgetTester t) async {
    await t.pumpWidget(
      RepaintBoundary(
        key: captureKey,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: buildFieldNotesTheme(fontFamily: 'Roboto'),
          home: NotesHomePage(debugNotes: [], debugDirectory: dir),
        ),
      ),
    );
    await t.pumpAndSettle();
    await t.tap(find.text('Settings'));
    await t.pumpAndSettle();
    await t.tap(find.byIcon(Icons.graphic_eq));
    await t.pumpAndSettle();
    await t.runAsync(() => t.tap(find.text('Connect cloud transcription')));
    await t.pumpAndSettle();
  }

  testWidgets(
    'agree signs in with Google, then sends the proof with the request; list outcome is explained',
    (t) async {
      GoogleSignInSession.debugRequired = true;
      var signIns = 0;
      GoogleSignInSession.debugIdToken = () async {
        signIns++;
        return 'fixture.id.token';
      };
      final seen = <String>[];
      DeviceConnection.debugIdentityRequest =
          (action, proof, label, token) async {
            seen.add('$action|$token|$label');
            return 'pending';
          };
      DeviceConnection.debugReason = 'not-on-family-list';
      DeviceConnection.debugRequest = (a, p, l) async {
        throw StateError('legacy request must not be used when a token exists');
      };
      await openConnect(t);
      expect(
        find.textContaining('does not give the app Calendar access'),
        findsOneWidget,
      );
      await t.tap(find.text('Agree and request access'));
      await t.pump(const Duration(milliseconds: 500));
      await t.runAsync(() => Future.delayed(const Duration(milliseconds: 100)));
      await t.pumpAndSettle();
      expect(signIns, 1);
      expect(seen, ['request|fixture.id.token|Family phone']);
      expect(find.textContaining('not on the family list'), findsOneWidget);
    },
  );

  testWidgets('cancelled Google sign-in sends nothing and saves no consent', (
    t,
  ) async {
    GoogleSignInSession.debugRequired = true;
    GoogleSignInSession.debugIdToken = () async => null;
    var calls = 0;
    DeviceConnection.debugIdentityRequest = (a, p, l, tok) async {
      calls++;
      return 'pending';
    };
    DeviceConnection.debugRequest = (a, p, l) async {
      calls++;
      return 'pending';
    };
    await openConnect(t);
    await t.tap(find.text('Agree and request access'));
    await t.pump(const Duration(milliseconds: 500));
    await t.runAsync(() => Future.delayed(const Duration(milliseconds: 100)));
    await t.pumpAndSettle();
    expect(calls, 0);
    expect(find.textContaining('Google sign-in was cancelled'), findsOneWidget);
    expect(secure.containsKey('cloud_bearer_token'), isFalse);
    expect(
      find.textContaining('Family access is not connected yet'),
      findsNothing,
    );
  });
  testWidgets('family consent is readable on a phone viewport', (t) async {
    t.view.physicalSize = const Size(390, 844);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    await t.runAsync(() async {
      var sdk = File(Platform.resolvedExecutable).parent;
      while (!Directory('${sdk.path}/bin/cache/artifacts/material_fonts')
              .existsSync() &&
          sdk.parent.path != sdk.path) {
        sdk = sdk.parent;
      }
      final fonts = '${sdk.path}/bin/cache/artifacts/material_fonts';
      for (final spec in [
        ('Roboto', 'Roboto-Regular.ttf'),
        ('MaterialIcons', 'MaterialIcons-Regular.otf'),
      ]) {
        final loader = FontLoader(spec.$1)
          ..addFont(
            File('$fonts/${spec.$2}')
                .readAsBytes()
                .then((b) => b.buffer.asByteData()),
          );
        await loader.load();
      }
    });
    await openConnect(t);
    expect(find.text('Agree and request access'), findsOneWidget);
    await t.runAsync(() async {
      final boundary =
          captureKey.currentContext!.findRenderObject()!
              as RenderRepaintBoundary;
      final image = await boundary.toImage(pixelRatio: 2);
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      await File('${dir.path}/family-consent-phone.png')
          .writeAsBytes(bytes!.buffer.asUint8List());
      image.dispose();
    });
    await t.tap(find.text('What is shared and when'));
    await t.pumpAndSettle();
    expect(find.textContaining('unfinished jobs can retry'), findsOneWidget);
    await t.runAsync(() async {
      final boundary =
          captureKey.currentContext!.findRenderObject()!
              as RenderRepaintBoundary;
      final image = await boundary.toImage(pixelRatio: 2);
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      await File('${dir.path}/family-consent-details-phone.png')
          .writeAsBytes(bytes!.buffer.asUint8List());
      image.dispose();
    });
  });
  testWidgets(
    'unlink requires service revocation and clears the local bearer only on success',
    (t) async {
      GoogleSignInSession.debugRequired = true;
      GoogleSignInSession.debugIdToken = () async => 'fixture.id.token';
      DeviceConnection.debugIdentityRequest = (a, p, l, tok) async =>
          'approved';
      var disconnectCalls = 0;
      var fail = true;
      DeviceConnection.debugRequest = (a, p, l) async {
        if (a == 'disconnect') {
          disconnectCalls++;
          if (fail) throw StateError('offline');
          return 'revoked';
        }
        return 'approved';
      };
      await openConnect(t);
      await t.tap(find.text('Agree and request access'));
      await t.pump(const Duration(milliseconds: 500));
      await t.runAsync(() => Future.delayed(const Duration(milliseconds: 100)));
      await t.pumpAndSettle();
      expect(secure['cloud_bearer_token'], isNotNull);
      t
          .state<ScaffoldMessengerState>(find.byType(ScaffoldMessenger))
          .removeCurrentSnackBar();
      await t.pumpAndSettle();
      await t.scrollUntilVisible(
        find.text('Unlink this phone', skipOffstage: false),
        80,
        scrollable: find.byType(Scrollable).last,
      );
      await t.pumpAndSettle();
      await t.runAsync(() => t.tap(find.text('Unlink this phone')));
      await t.pumpAndSettle();
      expect(disconnectCalls, 1);
      expect(secure['cloud_bearer_token'], isNotNull);
      expect(
        find.textContaining('Could not disconnect from the service'),
        findsOneWidget,
      );
      fail = false;
      await t.runAsync(() => t.tap(find.text('Unlink this phone')));
      await t.pumpAndSettle();
      await t.runAsync(() => Future.delayed(const Duration(milliseconds: 150)));
      await t.pumpAndSettle();
      expect(disconnectCalls, 2);
      expect(secure['cloud_bearer_token'], isNull);
    },
  );
}
