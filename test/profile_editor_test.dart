import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_llm_app/data/chat_store.dart';
import 'package:mobile_llm_app/ui/settings.dart';
import 'package:mobile_llm_app/l10n/app_localizations.dart';

void main() {
  testWidgets(
    'chat reset uses saved model defaults and preserves a blank prompt',
    (tester) async {
      Profile? result;
      const defaults = Profile(prompt: '', temperature: 0.4, window: 4096);
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () async {
                  result = await editProfile(
                    context,
                    const Profile(prompt: 'Override'),
                    'Chat settings',
                    defaults: defaults,
                  );
                },
                child: const Text('Edit'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Edit'));
      await tester.pumpAndSettle();
      expect(find.byType(SwitchListTile), findsNothing);
      await tester.tap(find.text('Use defaults'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(result?.encode(), defaults.encode());
    },
  );
  testWidgets(
    'Vietnamese editor accepts a decimal comma and accented prompts',
    (tester) async {
      Profile? result;
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('vi'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () async {
                  result = await editProfile(
                    context,
                    const Profile(),
                    'Cài đặt',
                    supportsMtp: true,
                  );
                },
                child: const Text('Mở'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Mở'));
      await tester.pumpAndSettle();
      final fields = find.byType(TextFormField);
      expect(find.text('Nhiệt độ'), findsOneWidget);
      await tester.enterText(fields.at(0), 'Hãy trả lời bằng tiếng Việt.');
      await tester.enterText(fields.at(1), '0,65');
      final mtp = find.widgetWithText(SwitchListTile, 'Giải mã suy đoán (MTP)');
      await tester.ensureVisible(mtp);
      expect(tester.widget<SwitchListTile>(mtp).value, false);
      await tester.tap(mtp);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Lưu'));
      await tester.pumpAndSettle();
      expect(result?.prompt, 'Hãy trả lời bằng tiếng Việt.');
      expect(result?.temperature, 0.65);
      expect(result?.speculativeDecoding, true);
    },
  );
  testWidgets('selects a LoRA adapter and can clear a missing selection', (
    tester,
  ) async {
    Profile result = const Profile(loraId: 'removed');
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () async {
                result = (await editProfile(
                  context,
                  result,
                  'Chat settings',
                  adapters: [(id: 'installed', label: 'Vietnamese QA')],
                ))!;
              },
              child: const Text('Edit'),
            ),
          ),
        ),
      ),
    );
    Future<void> choose(String current, String next) async {
      await tester.tap(find.text('Edit'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text(current));
      await tester.tap(find.text(current));
      await tester.pumpAndSettle();
      await tester.tap(find.text(next).last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
    }

    await choose('Missing adapter', 'Vietnamese QA');
    expect(result.loraId, 'installed');
    await choose('Vietnamese QA', 'No adapter');
    expect(result.loraId, isNull);
  });
}
