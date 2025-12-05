// This is a basic Flutter widget test.
//
// To perform an interaction with a widget in your test, use the WidgetTester
// utility in the flutter_test package. For example, you can send tap and scroll
// gestures. You can also use WidgetTester to find child widgets in the widget
// tree, read text, and verify that the values of widget properties are correct.

// import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
// import 'package:camera/camera.dart';

import 'package:mobilevlm/main.dart';

void main() {
  testWidgets('App shows Live VLM UI', (WidgetTester tester) async {
    // Create a fake CameraDescription for testing (no real device required).
    // final testCamera = CameraDescription(
    //   name: '0',
    //   lensDirection: CameraLensDirection.back,
    //   sensorOrientation: 0,
    // );

    // Build our app and trigger a frame.
    await tester.pumpWidget(ObstacleChatApp());

    // The app's scaffold has an AppBar with the title 'Live VLM Analysis'.
    expect(find.text('Live VLM Analysis'), findsOneWidget);

    // The page shows an 'Analyze Frame' button.
    expect(find.text('Analyze Frame'), findsOneWidget);
  });
}
