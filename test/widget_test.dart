import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orchard_mesh/main.dart';

void main() {
  testWidgets('Worker follows system appearance changes', (tester) async {
    final dispatcher = tester.platformDispatcher;
    dispatcher.platformBrightnessTestValue = Brightness.light;
    addTearDown(dispatcher.clearPlatformBrightnessTestValue);
    await tester.pumpWidget(const OrchardMeshApp());

    await tester.tap(find.text('Worker'));
    await tester.pumpAndSettle();

    for (final brightness in [
      Brightness.light,
      Brightness.dark,
      Brightness.light,
    ]) {
      dispatcher.platformBrightnessTestValue = brightness;
      await tester.pumpAndSettle();

      final appTheme = Theme.of(tester.element(find.byType(Scaffold)));
      final workerTheme = Theme.of(tester.element(find.text('Start worker')));
      expect(appTheme.brightness, brightness);
      expect(workerTheme.colorScheme, appTheme.colorScheme);
    }
  });

  for (final size in [
    const Size(375, 750),
    const Size(820, 380),
    const Size(1280, 900),
  ]) {
    testWidgets('Host and worker controls fit at $size', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(const OrchardMeshApp());
      expect(find.text('Choose model file'), findsOneWidget);
      expect(find.text('Add device'), findsOneWidget);
      expect(find.text('Devices'), findsOneWidget);
      expect(find.text('Ask the model'), findsOneWidget);
      expect(
        tester
            .widget<FilledButton>(
              find.widgetWithText(FilledButton, 'Run model'),
            )
            .onPressed,
        isNull,
      );
      expect(find.text('Choose a model to get started.'), findsOneWidget);
      expect(find.text('Model settings'), findsNothing);
      expect(find.text('Context tokens'), findsNothing);
      final technicalChip = find.widgetWithText(
        FilterChip,
        'Technical details',
      );
      final chipIcons = find.descendant(
        of: technicalChip,
        matching: find.byType(Icon),
      );
      expect(tester.widget<Icon>(chipIcons).icon, Icons.tune);
      await tester.tap(find.text('Technical details'));
      await tester.pumpAndSettle();
      expect(tester.widget<FilterChip>(technicalChip).showCheckmark, isFalse);
      expect(tester.widget<Icon>(chipIcons).icon, Icons.check);
      expect(find.text('Model settings'), findsOneWidget);
      final scrollable = find
          .descendant(
            of: find.byType(ListView),
            matching: find.byType(Scrollable),
          )
          .first;
      final position = tester.state<ScrollableState>(scrollable).position;
      position.jumpTo(position.maxScrollExtent);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Model settings'));
      await tester.pumpAndSettle();
      expect(find.text('Context tokens'), findsOneWidget);
      position.jumpTo(0);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Technical details'));
      await tester.pumpAndSettle();
      expect(find.text('Model settings'), findsNothing);
      expect(find.text('Context tokens'), findsNothing);
      await tester.tap(find.text('Worker'));
      await tester.pumpAndSettle();
      expect(find.text('Start worker'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('Host actions fit with large text and reduced motion', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(375, 750);
    addTearDown(tester.view.reset);
    final dispatcher = tester.platformDispatcher;
    dispatcher.textScaleFactorTestValue = 2;
    dispatcher.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(
      disableAnimations: true,
    );
    addTearDown(dispatcher.clearTextScaleFactorTestValue);
    addTearDown(dispatcher.clearAccessibilityFeaturesTestValue);
    await tester.pumpWidget(const OrchardMeshApp());
    expect(find.text('Run model').hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
