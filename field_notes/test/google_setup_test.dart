import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:field_notes/pages/google_setup_page.dart';
import 'package:field_notes/google_calendar.dart';
import 'package:field_notes/app_account.dart';

import 'app_account_test.dart' show TestAuth, TestUser;

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));
  testWidgets(
    'setup requires explicit action and passes selected services; result is not fabricated',
    (t) async {
      var calls = 0;
      await t.pumpWidget(
        MaterialApp(
          home: GoogleSetupPage(
            initialStatus: 'App: Not signed in\nCloud: Not connected\nCalendar: Not connected',
            connect: (cloud, calendar) async {
              calls++;
              expect(cloud, true);
              expect(calendar, false);
              return 'App: Signed in\nCloud: Pending\nCalendar: Not selected';
            },
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(calls, 0);
      await t.tap(find.widgetWithText(CheckboxListTile, 'Google Calendar'));
      await t.pumpAndSettle();
      await t.ensureVisible(find.text('Continue with Google'));
      await t.tap(find.text('Continue with Google'));
      await t.pumpAndSettle();
      expect(calls, 1);
      expect(find.textContaining('Cloud: Pending'), findsOneWidget);
      expect(find.text('Try setup again'), findsOneWidget);
    },
  );
  testWidgets('skip makes no service call and records only setup dismissal', (
    t,
  ) async {
    var calls = 0;
    await t.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute(
                builder: (_) => GoogleSetupPage(
                  initialStatus: 'Not connected',
                  connect: (_, __) async {
                    calls++;
                    return '';
                  },
                ),
              ),
            ),
            child: const Text('Open'),
          ),
        ),
      ),
    );
    await t.tap(find.text('Open'));
    await t.pumpAndSettle();
    await t.ensureVisible(find.text('Use on this phone for now'));
    await t.tap(find.text('Use on this phone for now'));
    await t.pumpAndSettle();
    expect(calls, 0);
    expect(
      (await SharedPreferences.getInstance()).getBool(googleSetupKey),
      true,
    );
  });
  test('selected Calendar identity uses same chooser result and requests exact scope only once', () async {
    const selected = CalendarIdentity(
      'selected-google-id',
      'selected@example.invalid',
    );
    var authorizations = 0;
    final c = GoogleCalendarConnector(
      prepare: () async {},
      selectAccount: () async {
        fail('No second account chooser');
      },
      authorize: (account, prompt) async {
        expect(account.id, selected.id);
        expect(account.email, selected.email);
        expect(prompt, true);
        authorizations++;
        return 'synthetic-token';
      },
    );
    expect((await c.connect(selectedIdentity: selected)).succeeded, true);
    expect(c.connectedEmail, selected.email);
    expect(authorizations, 1);
    expect(
      (await c.connect(
        selectedIdentity: const CalendarIdentity(
          'different',
          'different@example.invalid',
        ),
      )).succeeded,
      false,
    );
    expect(c.connectedEmail, selected.email);
    expect(authorizations, 1);
    c.dispose();
  });
  test(
    'setup token cannot silently replace existing Firebase account',
    () async {
      final auth = TestAuth()..current = TestUser();
      final a = AppAccount(auth: auth);
      await a.initialize();
      final original = a.user;
      expect(
        await a.google(
          selectedToken: 'synthetic-token',
          selectedEmail: 'different@example.invalid',
        ),
        false,
      );
      expect(a.user, same(original));
      expect(a.message, contains('different app account'));
      a.dispose();
    },
  );
}
