import 'package:field_notes/enrollment.dart';
import 'package:field_notes/token_store.dart';
import 'package:field_notes/pages/settings_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  tearDown(() {
    EnrollmentService.debugEnrollOverride = null;
  });

  test('enroll success returns the issued token', () async {
    Uri? seenUrl;
    String? seenCode;
    EnrollmentService.debugEnrollOverride = (url, code, label) async {
      seenUrl = url;
      seenCode = code;
      return 'issued-token-abc';
    };
    final token = await EnrollmentService(endpoint: 'https://example.workers.dev')
        .enroll(' ABCD-EFGH-JKMN ', deviceLabel: 'father phone');
    expect(token, 'issued-token-abc');
    expect(seenUrl.toString(), 'https://example.workers.dev/v1/enroll');
    expect(seenCode, 'ABCD-EFGH-JKMN'); // trimmed
  });

  test('enroll failure surfaces the service message', () async {
    EnrollmentService.debugEnrollOverride = (url, code, label) =>
        throw EnrollmentException('That code did not work.');
    expect(
      () => EnrollmentService(endpoint: 'https://x').enroll('AAAA-BBBB-CCCC'),
      throwsA(isA<EnrollmentException>()),
    );
  });

  test('MemoryTokenStore roundtrip and clear', () async {
    final store = MemoryTokenStore();
    expect(await store.read(), isNull);
    await store.save('tok-1');
    expect(await store.read(), 'tok-1');
    await store.clear();
    expect(await store.read(), isNull);
  });

  testWidgets('settings shows link button only when a link handler exists',
      (tester) async {
    await tester.pumpWidget(const MaterialApp(
      home: SettingsPage(
        providerId: 'none',
        modelInstalled: {},
        downloadingModelId: null,
        downloadProgress: null,
        onSetProvider: _noopProvider,
        onDownloadModel: _noopModel,
      ),
    ));
    expect(find.text('Link private service with a family code'), findsNothing);

    await tester.pumpWidget(MaterialApp(
      home: SettingsPage(
        providerId: 'none',
        modelInstalled: const {},
        downloadingModelId: null,
        downloadProgress: null,
        onSetProvider: _noopProvider,
        onDownloadModel: _noopModel,
        onLinkCloud: (code) async => null,
      ),
    ));
    expect(find.text('Link private service with a family code'), findsOneWidget);
  });

  testWidgets('link dialog submits the code and shows a failure', (tester) async {
    String? gotCode;
    await tester.pumpWidget(MaterialApp(
      home: SettingsPage(
        providerId: 'none',
        modelInstalled: const {},
        downloadingModelId: null,
        downloadProgress: null,
        onSetProvider: _noopProvider,
        onDownloadModel: _noopModel,
        onLinkCloud: (code) async {
          gotCode = code;
          return 'That code did not work.';
        },
      ),
    ));
    await tester.tap(find.text('Link private service with a family code'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'abcd-efgh-jkmn');
    await tester.tap(find.text('Link'));
    await tester.pumpAndSettle();
    expect(gotCode, 'abcd-efgh-jkmn');
    expect(find.text('That code did not work.'), findsOneWidget);
  });

  testWidgets('successful link closes the dialog', (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: SettingsPage(
        providerId: 'none',
        modelInstalled: const {},
        downloadingModelId: null,
        downloadProgress: null,
        onSetProvider: _noopProvider,
        onDownloadModel: _noopModel,
        onLinkCloud: (code) async => null,
      ),
    ));
    await tester.tap(find.text('Link private service with a family code'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'ABCD-EFGH-JKMN');
    await tester.tap(find.text('Link'));
    await tester.pumpAndSettle();
    expect(find.text('Link private service'), findsNothing);
  });
}

void _noopProvider(String id) {}
void _noopModel(dynamic model) {}
