// Unit tests for the Prophet page's pure transformation logic.
// No network or Firestore: devices/readings/forecasts are fake in-memory
// data shaped like the real Firestore docs and Prophet backend response.

import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:scv_water_dashboard/prophet_page.dart';
import 'package:scv_water_dashboard/prophet_service.dart';

const _hourMs = 3600000;
final _t0 = DateTime(2026, 1, 1, 0).millisecondsSinceEpoch;

ForecastPoint _fp(
  int offsetHours,
  double yhat, [
  double? lower,
  double? upper,
]) {
  return ForecastPoint(
    timestamp: _t0 + offsetHours * _hourMs,
    yhat: yhat,
    yhatLower: lower ?? yhat - 1,
    yhatUpper: upper ?? yhat + 1,
  );
}

class _HealthyProphetService extends ProphetService {
  _HealthyProphetService() : super(baseUrl: 'http://localhost:8766');

  @override
  Future<bool> isHealthy() async => true;
}

void main() {
  group('parseProphetDevices / prophetFieldOptions', () {
    test('parses id, place and schema fields with zh-TW labels', () {
      final devices = parseProphetDevices([
        (
          docId: 'doc1',
          data: {
            'id': 'kitchen_001',
            'place': '廚房',
            'schema': {
              'fields': [
                {
                  'key': 'kitchen_flow',
                  'label': 'Kitchen Flow',
                  'unit': 'mL/s',
                },
                {'key': 'temperature', 'label': 'Temperature', 'unit': '°C'},
              ],
            },
          },
        ),
      ]);

      expect(devices, hasLength(1));
      expect(devices.single.id, 'kitchen_001');
      expect(devices.single.displayLabel, '廚房（kitchen_001）');
      // Only one flow field, so no total-flow option.
      expect(devices.single.fields.map((f) => f.label), ['廚房流量', '溫度']);
      expect(devices.single.fields.first.unit, 'mL/s');
    });

    test('offers 總流量 first when there are multiple flow fields', () {
      final fields = prophetFieldOptions({
        'fields': [
          {'key': 'kitchen_flow', 'label': 'Kitchen Flow', 'unit': 'mL/s'},
          {'key': 'shower_flow', 'label': 'Shower Flow', 'unit': 'mL/s'},
          {'key': 'humidity', 'label': '濕度感測', 'unit': '%'},
        ],
      });

      expect(fields.first.key, prophetTotalFlowKey);
      expect(fields.first.label, '總流量');
      expect(fields.first.sourceKeys, ['kitchen_flow', 'shower_flow']);
      expect(fields.last.label, '濕度'); // known key wins over schema label
    });

    test('falls back to doc id / name and de-duplicates devices', () {
      final devices = parseProphetDevices([
        (docId: 'dev_a', data: {'name': '浴室'}),
        (docId: 'dev_b', data: {'id': 'dev_a', 'place': '重複'}),
        (docId: 'dev_c', data: const {}),
      ]);

      expect(devices.map((d) => d.id), containsAll(['dev_a', 'dev_c']));
      expect(devices, hasLength(2));
      expect(devices.firstWhere((d) => d.id == 'dev_a').place, '浴室');
      expect(devices.firstWhere((d) => d.id == 'dev_c').fields, isEmpty);
    });
  });

  group('extractProphetPoints', () {
    const totalFlow = ProphetFieldOption(
      key: prophetTotalFlowKey,
      label: '總流量',
      unit: 'mL/s',
      sourceKeys: ['kitchen_flow', 'shower_flow'],
    );

    test('sums source keys, sorts oldest-first, skips unusable docs', () {
      final points = extractProphetPoints([
        {
          'timestamp': Timestamp.fromMillisecondsSinceEpoch(_t0 + _hourMs),
          'kitchen_flow': 10,
          'shower_flow': '2.5', // numeric strings tolerated
        },
        {
          'timestamp': _t0 ~/ 1000, // epoch seconds
          'kitchen_flow': 4,
          // shower_flow missing: sum of present keys only
        },
        {'timestamp': 'not-a-time', 'kitchen_flow': 99},
        {'timestamp': _t0 + 2 * _hourMs}, // no source keys at all
        {'kitchen_flow': 1}, // no timestamp
      ], totalFlow);

      expect(points, hasLength(2));
      expect(points[0].timestampMs, _t0);
      expect(points[0].value, 4);
      expect(points[1].value, 12.5);
    });

    test('single field ignores other keys and non-finite values', () {
      const field = ProphetFieldOption(
        key: 'temperature',
        label: '溫度',
        unit: '°C',
        sourceKeys: ['temperature'],
      );
      final points = extractProphetPoints([
        {'timestamp': _t0, 'temperature': 25.5, 'kitchen_flow': 100},
        {'timestamp': _t0 + _hourMs, 'temperature': double.nan},
      ], field);

      expect(points, hasLength(1));
      expect(points.single.value, 25.5);
    });
  });

  group('aggregateProphetPoints', () {
    test('averages into interval buckets', () {
      final points = [
        ProphetReadingPoint(_t0, 10),
        ProphetReadingPoint(_t0 + 10 * 60000, 20),
        ProphetReadingPoint(_t0 + _hourMs, 30),
        ProphetReadingPoint(_t0 + _hourMs + 30 * 60000, 50),
      ];

      final hourly = aggregateProphetPoints(points, 60);
      expect(hourly, hasLength(2));
      expect(hourly[0].timestampMs, _t0);
      expect(hourly[0].value, 15);
      expect(hourly[1].value, 40);

      expect(aggregateProphetPoints(const [], 60), isEmpty);
      expect(aggregateProphetPoints(points, 0), isEmpty);
    });
  });

  group('chooseProphetIntervalMinutes', () {
    test('hourly base for 24h/72h, 6-hourly for 7d with ample history', () {
      expect(
        chooseProphetIntervalMinutes(
          historySpanMinutes: 14 * 24 * 60,
          horizonHours: 24,
        ),
        60,
      );
      expect(
        chooseProphetIntervalMinutes(
          historySpanMinutes: 14 * 24 * 60,
          horizonHours: 72,
        ),
        60,
      );
      expect(
        chooseProphetIntervalMinutes(
          historySpanMinutes: 30 * 24 * 60,
          horizonHours: 168,
        ),
        360,
      );
    });

    test('refines for short history but caps forecast points', () {
      // 2 hours of history, 24h horizon: 5-minute buckets give 24 points;
      // 1-minute would ask the backend for 1440 forecast points.
      expect(
        chooseProphetIntervalMinutes(historySpanMinutes: 120, horizonHours: 24),
        5,
      );
      // 2 days of history is exactly 48 hourly buckets: stays hourly.
      expect(
        chooseProphetIntervalMinutes(
          historySpanMinutes: 2 * 24 * 60,
          horizonHours: 24,
        ),
        60,
      );
    });

    test('coarsens very long history to at most ~720 buckets', () {
      final interval = chooseProphetIntervalMinutes(
        historySpanMinutes: 90 * 24 * 60,
        horizonHours: 24,
      );
      expect(interval, 180);
      expect(90 * 24 * 60 / interval, lessThanOrEqualTo(720));
    });
  });

  group('summarizeProphetForecast', () {
    test('average / peak / minimum with timestamps', () {
      final summary = summarizeProphetForecast([
        _fp(2, 30),
        _fp(0, 10),
        _fp(1, 20),
      ])!;

      expect(summary.count, 3);
      expect(summary.average, 20);
      expect(summary.peak, 30);
      expect(summary.peakTimestampMs, _t0 + 2 * _hourMs);
      expect(summary.minimum, 10);
      expect(summary.firstTimestampMs, _t0);
      expect(summary.lastTimestampMs, _t0 + 2 * _hourMs);
    });

    test('null for empty or unusable forecast', () {
      expect(summarizeProphetForecast(const []), isNull);
      expect(
        summarizeProphetForecast([
          ForecastPoint(timestamp: 0, yhat: 1, yhatLower: 0, yhatUpper: 2),
          ForecastPoint(
            timestamp: _t0,
            yhat: double.infinity,
            yhatLower: 0,
            yhatUpper: 2,
          ),
        ]),
        isNull,
      );
    });
  });

  group('buildProphetChartData', () {
    test('x is hours since first point; forecast joins last history point', () {
      final chart = buildProphetChartData(
        history: [
          ProphetReadingPoint(_t0, 5),
          ProphetReadingPoint(_t0 + _hourMs, 7),
        ],
        forecast: [_fp(2, 9, 8, 11), _fp(3, 10, 9, 12)],
      );

      expect(chart.originMs, _t0);
      expect(chart.historySpots.map((s) => s.x), [0, 1]);
      // Junction point at last history value, then the two forecast points.
      expect(chart.forecastSpots, hasLength(3));
      expect(chart.forecastSpots.first.x, 1);
      expect(chart.forecastSpots.first.y, 7);
      expect(chart.lowerSpots.last.y, 9);
      expect(chart.upperSpots.last.y, 12);
      expect(chart.minY, 0); // near-zero-based series anchors at zero
      expect(chart.maxY, greaterThan(12));
    });

    test('band bounds are clamped to contain yhat', () {
      final chart = buildProphetChartData(
        history: const [],
        forecast: [_fp(0, 10, 15, 5)], // swapped bounds from backend
      );
      expect(chart.lowerSpots.single.y, 5);
      expect(chart.upperSpots.single.y, 15);
    });

    test('high narrow series is not flattened to zero', () {
      final chart = buildProphetChartData(
        history: [
          ProphetReadingPoint(_t0, 24),
          ProphetReadingPoint(_t0 + _hourMs, 26),
        ],
        forecast: [_fp(2, 25)],
      );
      expect(chart.minY, greaterThan(20));
    });

    test('empty input yields an empty, renderable range', () {
      final chart = buildProphetChartData(
        history: const [],
        forecast: const [],
      );
      expect(chart.isEmpty, isTrue);
      expect(chart.maxX, greaterThan(chart.minX));
      expect(chart.maxY, greaterThan(chart.minY));
    });
  });

  group('formatting', () {
    test('horizon labels', () {
      expect(prophetHorizonLabel(24), '24 小時');
      expect(prophetHorizonLabel(72), '72 小時');
      expect(prophetHorizonLabel(168), '7 天');
    });

    test('values with separators and units', () {
      expect(formatProphetValue(1234.56, 'mL/s'), '1,235 mL/s');
      expect(formatProphetValue(12.345), '12.35');
      expect(formatProphetValue(-1234567), '-1,234,567');
      expect(formatProphetValue(double.nan), '—');
    });

    test('date time', () {
      expect(formatProphetDateTime(_t0), startsWith('2026/01/01'));
      expect(formatProphetDateTime(0), '—');
    });
  });

  group('prophetErrorMessage', () {
    test('timeout', () {
      expect(prophetErrorMessage(TimeoutException('slow')), contains('連線逾時'));
    });

    test('unreachable local default names the dart-define', () {
      final message = prophetErrorMessage(
        Exception('ClientException: Failed to fetch'),
        baseUrl: 'http://localhost:8766',
      );
      expect(message, contains('無法連線'));
      expect(message, contains('SCV_PROPHET_BASE_URL'));
    });

    test('backend HTTP errors name the status, not the body', () {
      final message = prophetErrorMessage(
        Exception('Prophet predict failed: 500 {"detail":"secret stack"}'),
        baseUrl: 'https://prophet.example.com',
      );
      expect(message, contains('HTTP 500'));
      expect(message, isNot(contains('secret')));
      expect(
        prophetErrorMessage(Exception('Prophet predict failed: 404 not found')),
        contains('HTTP 404'),
      );
    });

    test('firestore permission error', () {
      expect(
        prophetErrorMessage(
          FirebaseException(
            plugin: 'cloud_firestore',
            code: 'permission-denied',
          ),
        ),
        contains('沒有讀取歷史資料的權限'),
      );
    });
  });

  testWidgets('page renders title and a graceful state without Firebase', (
    tester,
  ) async {
    // No Firebase app in tests: the sensors stream cannot be created and
    // the page must show a zh-TW message instead of crashing.
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ProphetForecastPage(service: _HealthyProphetService()),
        ),
      ),
    );
    await tester.pump();

    expect(find.text('裝置資料暫時無法讀取，請稍後再試。'), findsOneWidget);
  });
}
