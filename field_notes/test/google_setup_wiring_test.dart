import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:field_notes/main.dart';
import 'package:field_notes/app_account.dart';
import 'package:field_notes/google_calendar.dart';
import 'package:field_notes/device_connection.dart';

import 'app_account_test.dart' show TestAuth, TestUser;

void main() {
  for (final agree in [true, false]) {
    testWidgets(
      'real setup wiring uses one identity and honors cloud consent: $agree',
      (t) async {
        SharedPreferences.setMockInitialValues({});
        final dir = Directory.systemTemp.createTempSync('fn_setup_wiring');
        addTearDown(() => dir.deleteSync(recursive: true));
        final secure = <String, String>{};
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
              const MethodChannel('com.llfbandit.record/messages'),
              (_) async => null,
            );
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
              const MethodChannel(
                'plugins.it_nomads.com/flutter_secure_storage',
              ),
              (call) async {
                final a = call.arguments as Map;
                if (call.method == 'read') return secure[a['key']];
                if (call.method == 'write')
                  secure[a['key'] as String] = a['value'] as String;
                if (call.method == 'delete') secure.remove(a['key']);
                return null;
              },
            );
        var choosers = 0, cloudRequests = 0, calendarRequests = 0;
        GoogleSignInSession.debugSetup = () async {
          choosers++;
          return (
            token: 'synthetic-selected-proof',
            id: 'selected-id',
            email: 'sample@example.invalid',
          );
        };
        DeviceConnection.debugIdentityRequest =
            (action, secret, label, token) async {
              expect(action, 'request');
              expect(token, 'synthetic-selected-proof');
              cloudRequests++;
              return 'approved';
            };
        addTearDown(() {
          GoogleSignInSession.debugSetup = null;
          DeviceConnection.debugIdentityRequest = null;
        });
        final account = AppAccount(auth: TestAuth()..current = TestUser());
        final calendar = GoogleCalendarConnector(
          prepare: () async {},
          selectAccount: () async {
            fail('Setup must not open another chooser');
          },
          authorize: (identity, prompt) async {
            expect(identity.id, 'selected-id');
            expect(identity.email, 'sample@example.invalid');
            calendarRequests++;
            return 'synthetic-access';
          },
        );
        await t.pumpWidget(
          MaterialApp(
            home: NotesHomePage(
              debugNotes: [],
              debugDirectory: dir,
              debugInitialTab: 2,
              debugAppAccount: account,
              debugCalendar: calendar,
            ),
          ),
        );
        await t.pumpAndSettle();
        await t.scrollUntilVisible(
          find.text('Google, cloud and Calendar'),
          150,
          scrollable: find.byType(Scrollable).last,
        );
        await t.tap(find.text('Google, cloud and Calendar'));
        await t.pumpAndSettle();
        await t.scrollUntilVisible(
          find.text('Continue with Google'),
          150,
          scrollable: find.byType(Scrollable).last,
        );
        expect(choosers, 0);
        expect(cloudRequests, 0);
        expect(calendarRequests, 0);
        await t.tap(find.text('Continue with Google'));
        await t.pump(const Duration(milliseconds: 500));
        expect(choosers, 1);
        expect(cloudRequests, 0);
        expect(calendarRequests, 0);
        expect(find.text('Connect cloud transcription?'), findsOneWidget);
        final consentAction = agree
            ? 'Agree and request access'
            : 'Keep audio on phone';
        await t.ensureVisible(find.text(consentAction));
        await t.tap(find.text(consentAction));
        for (var i = 0; i < 30 && calendarRequests == 0; i++) {
          await t.pump(const Duration(milliseconds: 100));
          await t.runAsync(
            () => Future.delayed(const Duration(milliseconds: 20)),
          );
        }
        await t.pumpAndSettle();
        expect(choosers, 1);
        expect(cloudRequests, agree ? 1 : 0);
        expect(calendarRequests, 1);
        expect(
          find.textContaining(
            agree ? 'Cloud: Connected' : 'Cloud: Not connected',
          ),
          findsOneWidget,
        );
        expect(
          find.textContaining('Calendar: sample@example.invalid'),
          findsOneWidget,
        );
        expect(
          find.textContaining(
            'No recording was uploaded and no Calendar event was created.',
          ),
          findsOneWidget,
        );
        expect(t.takeException(), isNull);
        await t.pumpWidget(const SizedBox.shrink());
        await t.pumpAndSettle();
      },
      skip: !kGoogleCalendarConfigured,
    );
  }
}
