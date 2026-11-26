import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_llm_app/data/chat_store.dart';
import 'package:mobile_llm_app/ui/settings.dart';

void main() {
  testWidgets(
    'chat reset uses saved model defaults and preserves a blank prompt',
    (tester) async {
      Profile? result;
      const defaults = Profile(prompt: '', temperature: 0.4, window: 4096);
      await tester.pumpWidget(
        MaterialApp(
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
      await tester.tap(find.text('Use defaults'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(result?.encode(), defaults.encode());
    },
  );
}
