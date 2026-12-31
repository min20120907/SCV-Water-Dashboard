// Smoke + model-parsing tests.
//
// These intentionally do NOT import main.dart: the app initializes Firebase
// on startup, which is unavailable in unit tests. Instead they cover the
// pure model parsers in the service layer (which must tolerate missing or
// mistyped fields from the backends instead of crashing on hard casts)
// plus a minimal widget smoke test.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:scv_water_dashboard/deploy_service.dart';
import 'package:scv_water_dashboard/prophet_service.dart';

void main() {
  group('ProphetForecast.fromJson', () {
    test('parses a complete payload', () {
      final forecast = ProphetForecast.fromJson({
        'device_id': 'kitchen_001',
        'forecast': [
          {
            'timestamp': 1735689600000,
            'yhat': 12.5,
            'yhat_lower': 10,
            'yhat_upper': 15.0,
          },
        ],
        'model_info': {
          'training_points': 240,
          'interval_minutes': 60,
          'horizon_hours': 24,
          'last_training_ts': 1735689600000,
        },
      });

      expect(forecast.deviceId, 'kitchen_001');
      expect(forecast.forecast, hasLength(1));
      expect(forecast.forecast.single.yhat, 12.5);
      expect(forecast.forecast.single.yhatLower, 10.0);
      expect(forecast.modelInfo.trainingPoints, 240);
    });

    test('tolerates missing fields and numeric strings', () {
      final forecast = ProphetForecast.fromJson({
        'forecast': [
          {'timestamp': '1735689600000', 'yhat': '3.5'},
          'not-a-map',
        ],
      });

      expect(forecast.deviceId, '');
      expect(forecast.forecast, hasLength(1));
      expect(forecast.forecast.single.timestamp, 1735689600000);
      expect(forecast.forecast.single.yhat, 3.5);
      expect(forecast.forecast.single.yhatUpper, 0);
      expect(forecast.modelInfo.horizonHours, 0);
    });

    test('empty payload yields defaults, not a crash', () {
      final forecast = ProphetForecast.fromJson({});
      expect(forecast.forecast, isEmpty);
      expect(forecast.modelInfo.trainingPoints, 0);
    });
  });

  group('Deploy models fromJson', () {
    test('DeployResult tolerates missing fields', () {
      final result = DeployResult.fromJson({'success': true});
      expect(result.success, isTrue);
      expect(result.deviceId, '');
      expect(result.logs, isEmpty);
      expect(result.deployedAt, '');
    });

    test('DiscoveredDevice tolerates missing/mistyped fields', () {
      final device =
          DiscoveredDevice.fromJson({'ip': '192.168.1.10', 'port': '22'});
      expect(device.ip, '192.168.1.10');
      expect(device.port, 22);
      expect(device.name, '');
      expect(device.mac, isNull);
    });

    test('HardwareDiagram tolerates missing png_base64', () {
      final diagram = HardwareDiagram.fromJson({});
      expect(diagram.pngBytes, isEmpty);
      expect(diagram.wiringTable, isEmpty);
      expect(diagram.warnings, isEmpty);
    });

    test('ResearchResult accepts string or map sources/fields', () {
      final result = ResearchResult.fromJson({
        'success': true,
        'fields': [
          {'key': 'kitchen_flow'},
          'shower_flow',
        ],
        'sources': [
          {'title': 'Datasheet'},
          'https://example.com/spec',
        ],
      });
      expect(result.fieldKeys, ['kitchen_flow', 'shower_flow']);
      expect(result.sources, ['Datasheet', 'https://example.com/spec']);
    });
  });

  testWidgets('widget smoke test', (WidgetTester tester) async {
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: Text('SCV Water'))),
    );
    expect(find.text('SCV Water'), findsOneWidget);
  });
}
