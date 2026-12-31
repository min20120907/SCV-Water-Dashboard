// Prophet forecast page.
//
// Wiring (parent / navigation): drop `const ProphetForecastPage()` into a
// tab body (it renders without its own AppBar by default), or push it as a
// route with `const ProphetForecastPage(showAppBar: true)`.
// `initialDeviceId` preselects a device; `service` / `firestore` exist for
// tests and previews and normally stay null.
//
// Data flow: devices come from the `sensors` collection (fields: id, place,
// schema.fields[{key,label,unit}]); history comes from
// `readings/{deviceId}/stream` (orderBy timestamp desc + limit, unordered
// fallback if the index is missing), is aggregated client-side into
// interval buckets, then sent to ProphetService.predict. The backend URL is
// the service's SCV_PROPHET_BASE_URL dart-define (localhost:8766 default).

import 'dart:async';
import 'dart:math' as math;

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';

import 'package:scv_water_dashboard/prophet_service.dart';

// Palette mirrors lib/main.dart's _scv* constants (private there).
const _primary = Color(0xFF2F7BFF);
const _primarySoft = Color(0xFFEAF2FF);
const _surface = Colors.white;
const _text = Color(0xFF1F2937);
const _mutedText = Color(0xFF6B7280);
const _border = Color(0xFFDCE4F2);
const _danger = Color(0xFFE05858);
const _forecastColor = Color(0xFFF08A24);

/// History docs fetched per prediction. Matches DeviceHistoryPage's largest
/// window limit; aggregation keeps the payload sent to Prophet small.
const prophetHistoryFetchLimit = 7200;

/// Pseudo field key for "sum of all flow-like fields".
const prophetTotalFlowKey = '__total_flow__';

const prophetHorizonOptionsHours = <int>[24, 72, 168];

// ---------------------------------------------------------------------------
// Pure models / transformation logic (unit-tested, no network or Firestore).
// ---------------------------------------------------------------------------

class ProphetFieldOption {
  final String key;
  final String label;
  final String unit;

  /// Reading keys summed for this option. For a normal field this is just
  /// [key]; for the total-flow pseudo field it is every flow-like key.
  final List<String> sourceKeys;

  const ProphetFieldOption({
    required this.key,
    required this.label,
    required this.unit,
    required this.sourceKeys,
  });

  bool get isTotalFlow => key == prophetTotalFlowKey;
}

class ProphetDeviceOption {
  final String id;
  final String place;
  final List<ProphetFieldOption> fields;

  const ProphetDeviceOption({
    required this.id,
    required this.place,
    required this.fields,
  });

  String get displayLabel => place == id ? id : '$place（$id）';
}

class ProphetReadingPoint {
  final int timestampMs;
  final double value;

  const ProphetReadingPoint(this.timestampMs, this.value);
}

const _knownFieldLabels = <String, String>{
  'kitchen_flow': '廚房流量',
  'shower_flow': '淋浴流量',
  'bathtub_flow': '浴缸流量',
  'toilet_flow': '馬桶流量',
  'laundry_flow': '洗衣流量',
  'flow_rate': '流量',
  'temperature': '溫度',
  'humidity': '濕度',
  'water_level': '水位',
  'pressure': '壓力',
};

bool _isFlowField(String key, String unit) {
  final k = key.toLowerCase();
  final u = unit.trim().toLowerCase();
  return k.contains('flow') || u == 'ml/s' || u == 'l/min' || u == 'l/s';
}

bool _hasNonAscii(String s) => s.runes.any((r) => r > 127);

/// Field options for one sensor schema. When a device has two or more
/// flow-like fields, a 總流量 (sum) option is offered first as the default.
List<ProphetFieldOption> prophetFieldOptions(Map<String, dynamic> schema) {
  final rawFields = (schema['fields'] as List? ?? const []).whereType<Map>();
  final fields = <ProphetFieldOption>[];
  final seen = <String>{};
  final flowKeys = <String>[];
  var flowUnit = '';
  for (final f in rawFields) {
    final key = f['key']?.toString().trim() ?? '';
    if (key.isEmpty || !seen.add(key)) continue;
    final unit = f['unit']?.toString().trim() ?? '';
    final rawLabel = f['label']?.toString().trim() ?? '';
    // Prefer a zh-TW label: known keys get one, an already-Chinese schema
    // label is kept, anything else falls back to the schema label / key.
    final label =
        _knownFieldLabels[key] ??
        (_hasNonAscii(rawLabel)
            ? rawLabel
            : (rawLabel.isNotEmpty ? rawLabel : key));
    fields.add(
      ProphetFieldOption(key: key, label: label, unit: unit, sourceKeys: [key]),
    );
    if (_isFlowField(key, unit)) {
      flowKeys.add(key);
      if (flowUnit.isEmpty) flowUnit = unit;
    }
  }
  if (flowKeys.length >= 2) {
    return [
      ProphetFieldOption(
        key: prophetTotalFlowKey,
        label: '總流量',
        unit: flowUnit.isEmpty ? 'mL/s' : flowUnit,
        sourceKeys: flowKeys,
      ),
      ...fields,
    ];
  }
  return fields;
}

/// Parse `sensors` docs into device options, de-duplicated by device id and
/// sorted by place. [docs] pairs each Firestore doc id with its data.
List<ProphetDeviceOption> parseProphetDevices(
  List<({String docId, Map<String, dynamic> data})> docs,
) {
  final byId = <String, ProphetDeviceOption>{};
  for (final doc in docs) {
    final data = doc.data;
    final id = data['id']?.toString().trim().isNotEmpty == true
        ? data['id'].toString().trim()
        : doc.docId;
    if (id.isEmpty || byId.containsKey(id)) continue;
    final placeRaw = data['place']?.toString().trim() ?? '';
    final nameRaw = data['name']?.toString().trim() ?? '';
    final schema =
        (data['schema'] as Map?)?.cast<String, dynamic>() ?? const {};
    byId[id] = ProphetDeviceOption(
      id: id,
      place: placeRaw.isNotEmpty
          ? placeRaw
          : (nameRaw.isNotEmpty ? nameRaw : id),
      fields: prophetFieldOptions(schema),
    );
  }
  final devices = byId.values.toList()
    ..sort((a, b) => a.place.compareTo(b.place));
  return devices;
}

/// Epoch millis from the timestamp shapes readings use in the wild:
/// Firestore Timestamp, DateTime, epoch seconds/millis, numeric or ISO
/// strings. Returns 0 when unparseable. Mirrors main.dart's _toEpochMillis.
int prophetEpochMillis(Object? value) {
  if (value is Timestamp) return value.millisecondsSinceEpoch;
  if (value is DateTime) return value.millisecondsSinceEpoch;
  if (value is num) {
    final v = value.toDouble();
    return v.abs() < 1e11 ? (v * 1000).toInt() : v.toInt();
  }
  if (value is String) {
    final numeric = double.tryParse(value);
    if (numeric != null) return prophetEpochMillis(numeric);
    return DateTime.tryParse(value)?.millisecondsSinceEpoch ?? 0;
  }
  return 0;
}

double? _asFiniteDouble(Object? value) {
  final v = value is num
      ? value.toDouble()
      : (value is String ? double.tryParse(value) : null);
  return (v != null && v.isFinite) ? v : null;
}

/// Extract (timestamp, value) points for [field] from raw reading docs.
/// Docs without a usable timestamp or without any of the field's source
/// keys are skipped; points come back sorted oldest-first.
List<ProphetReadingPoint> extractProphetPoints(
  List<Map<String, dynamic>> docs,
  ProphetFieldOption field,
) {
  final points = <ProphetReadingPoint>[];
  for (final doc in docs) {
    final ts = prophetEpochMillis(doc['timestamp']);
    if (ts <= 0) continue;
    var sum = 0.0;
    var found = false;
    for (final key in field.sourceKeys) {
      final v = _asFiniteDouble(doc[key]);
      if (v != null) {
        sum += v;
        found = true;
      }
    }
    if (found) points.add(ProphetReadingPoint(ts, sum));
  }
  points.sort((a, b) => a.timestampMs.compareTo(b.timestampMs));
  return points;
}

/// Average points into fixed [intervalMinutes] buckets (bucket start as the
/// timestamp), oldest-first. This is both the Prophet training series and
/// the history line on the chart.
List<ProphetReadingPoint> aggregateProphetPoints(
  List<ProphetReadingPoint> points,
  int intervalMinutes,
) {
  if (points.isEmpty || intervalMinutes <= 0) return const [];
  final bucketMs = intervalMinutes * 60 * 1000;
  final sums = <int, double>{};
  final counts = <int, int>{};
  for (final p in points) {
    final bucket = (p.timestampMs ~/ bucketMs) * bucketMs;
    sums[bucket] = (sums[bucket] ?? 0) + p.value;
    counts[bucket] = (counts[bucket] ?? 0) + 1;
  }
  final buckets = sums.keys.toList()..sort();
  return [
    for (final b in buckets) ProphetReadingPoint(b, sums[b]! / counts[b]!),
  ];
}

/// Pick the aggregation interval for a history span and forecast horizon.
/// Base resolution is hourly (6-hourly for a 7-day horizon); it coarsens
/// when history would exceed ~720 buckets and refines when history would
/// have fewer than 48 buckets, without asking the backend for more than
/// ~336 forecast points.
int chooseProphetIntervalMinutes({
  required int historySpanMinutes,
  required int horizonHours,
}) {
  const candidates = [1, 5, 10, 15, 30, 60, 120, 180, 360, 720, 1440];
  var interval = horizonHours > 72 ? 360 : 60;
  double buckets(int i) => historySpanMinutes <= 0 ? 0 : historySpanMinutes / i;
  while (buckets(interval) > 720) {
    final next = candidates.where((c) => c > interval).firstOrNull;
    if (next == null) break;
    interval = next;
  }
  while (buckets(interval) < 48) {
    final finer = candidates
        .where((c) => c < interval && horizonHours * 60 / c <= 336)
        .lastOrNull;
    if (finer == null) break;
    interval = finer;
  }
  return interval;
}

class ProphetForecastSummary {
  final int count;
  final double average;
  final double peak;
  final int peakTimestampMs;
  final double minimum;
  final int minimumTimestampMs;
  final int firstTimestampMs;
  final int lastTimestampMs;

  const ProphetForecastSummary({
    required this.count,
    required this.average,
    required this.peak,
    required this.peakTimestampMs,
    required this.minimum,
    required this.minimumTimestampMs,
    required this.firstTimestampMs,
    required this.lastTimestampMs,
  });
}

/// Summary over usable forecast points (finite yhat, positive timestamp),
/// or null when there are none.
ProphetForecastSummary? summarizeProphetForecast(List<ForecastPoint> forecast) {
  final points = _usableForecastPoints(forecast);
  if (points.isEmpty) return null;
  var sum = 0.0;
  var peak = points.first;
  var minimum = points.first;
  for (final p in points) {
    sum += p.yhat;
    if (p.yhat > peak.yhat) peak = p;
    if (p.yhat < minimum.yhat) minimum = p;
  }
  return ProphetForecastSummary(
    count: points.length,
    average: sum / points.length,
    peak: peak.yhat,
    peakTimestampMs: peak.timestamp,
    minimum: minimum.yhat,
    minimumTimestampMs: minimum.timestamp,
    firstTimestampMs: points.first.timestamp,
    lastTimestampMs: points.last.timestamp,
  );
}

List<ForecastPoint> _usableForecastPoints(List<ForecastPoint> forecast) {
  final points =
      forecast.where((p) => p.timestamp > 0 && p.yhat.isFinite).toList()
        ..sort((a, b) => a.timestamp.compareTo(b.timestamp));
  return points;
}

class ProphetChartData {
  final List<FlSpot> historySpots;
  final List<FlSpot> forecastSpots;
  final List<FlSpot> lowerSpots;
  final List<FlSpot> upperSpots;

  /// Epoch ms that x = 0 corresponds to; x is hours since this instant.
  final int originMs;
  final double minX;
  final double maxX;
  final double minY;
  final double maxY;

  const ProphetChartData({
    required this.historySpots,
    required this.forecastSpots,
    required this.lowerSpots,
    required this.upperSpots,
    required this.originMs,
    required this.minX,
    required this.maxX,
    required this.minY,
    required this.maxY,
  });

  bool get isEmpty => historySpots.isEmpty && forecastSpots.isEmpty;
}

/// Build chart spots (x = hours since the first point) for history,
/// forecast, and the confidence band. The forecast/band lines start at the
/// last history point so the chart reads as one continuous series, and
/// band bounds are clamped to contain yhat even if the backend swaps them.
ProphetChartData buildProphetChartData({
  required List<ProphetReadingPoint> history,
  required List<ForecastPoint> forecast,
}) {
  final hist = [...history]
    ..sort((a, b) => a.timestampMs.compareTo(b.timestampMs));
  final fc = _usableForecastPoints(forecast);
  final originMs = hist.isNotEmpty
      ? hist.first.timestampMs
      : (fc.isNotEmpty ? fc.first.timestamp : 0);
  double xOf(int ts) => (ts - originMs) / 3600000.0;

  final historySpots = [
    for (final p in hist) FlSpot(xOf(p.timestampMs), p.value),
  ];
  final forecastSpots = <FlSpot>[];
  final lowerSpots = <FlSpot>[];
  final upperSpots = <FlSpot>[];
  if (fc.isNotEmpty &&
      hist.isNotEmpty &&
      fc.first.timestamp > hist.last.timestampMs) {
    final junction = FlSpot(xOf(hist.last.timestampMs), hist.last.value);
    forecastSpots.add(junction);
    lowerSpots.add(junction);
    upperSpots.add(junction);
  }
  for (final p in fc) {
    final x = xOf(p.timestamp);
    forecastSpots.add(FlSpot(x, p.yhat));
    lowerSpots.add(
      FlSpot(x, math.min(p.yhat, math.min(p.yhatLower, p.yhatUpper))),
    );
    upperSpots.add(
      FlSpot(x, math.max(p.yhat, math.max(p.yhatLower, p.yhatUpper))),
    );
  }

  final allSpots = [
    ...historySpots,
    ...forecastSpots,
    ...lowerSpots,
    ...upperSpots,
  ];
  if (allSpots.isEmpty) {
    return const ProphetChartData(
      historySpots: [],
      forecastSpots: [],
      lowerSpots: [],
      upperSpots: [],
      originMs: 0,
      minX: 0,
      maxX: 1,
      minY: 0,
      maxY: 1,
    );
  }
  var minX = allSpots.first.x;
  var maxX = allSpots.first.x;
  var minY = allSpots.first.y;
  var maxY = allSpots.first.y;
  for (final s in allSpots) {
    minX = math.min(minX, s.x);
    maxX = math.max(maxX, s.x);
    minY = math.min(minY, s.y);
    maxY = math.max(maxY, s.y);
  }
  if (maxX <= minX) maxX = minX + 1;
  final spanY = maxY - minY;
  final padY = spanY > 0 ? spanY * 0.12 : math.max(1.0, maxY.abs() * 0.1);
  // Anchor at zero for near-zero-based series (typical flow), but don't
  // flatten a high, narrow series (e.g. temperature around 25) to zero.
  final chartMinY = (minY >= 0 && minY < maxY * 0.5) ? 0.0 : minY - padY;
  return ProphetChartData(
    historySpots: historySpots,
    forecastSpots: forecastSpots,
    lowerSpots: lowerSpots,
    upperSpots: upperSpots,
    originMs: originMs,
    minX: minX,
    maxX: maxX,
    minY: chartMinY,
    maxY: maxY + padY,
  );
}

String prophetHorizonLabel(int horizonHours) => switch (horizonHours) {
  24 => '24 小時',
  72 => '72 小時',
  168 => '7 天',
  _ => '$horizonHours 小時',
};

String formatProphetDateTime(int timestampMs) {
  if (timestampMs <= 0) return '—';
  final dt = DateTime.fromMillisecondsSinceEpoch(timestampMs);
  String two(int v) => v.toString().padLeft(2, '0');
  return '${dt.year}/${two(dt.month)}/${two(dt.day)} '
      '${two(dt.hour)}:${two(dt.minute)}';
}

String formatProphetAxisTime(int timestampMs) {
  final dt = DateTime.fromMillisecondsSinceEpoch(timestampMs);
  String two(int v) => v.toString().padLeft(2, '0');
  return '${dt.month}/${dt.day} ${two(dt.hour)}:${two(dt.minute)}';
}

/// Compact value with thousands separators; [unit] appended when non-empty.
String formatProphetValue(double value, [String unit = '']) {
  if (!value.isFinite) return '—';
  final abs = value.abs();
  final fixed = abs >= 1000
      ? value.toStringAsFixed(0)
      : abs >= 100
      ? value.toStringAsFixed(1)
      : value.toStringAsFixed(2);
  final parts = fixed.split('.');
  final intPart = parts.first;
  final negative = intPart.startsWith('-');
  final digits = negative ? intPart.substring(1) : intPart;
  final grouped = StringBuffer(negative ? '-' : '');
  for (var i = 0; i < digits.length; i++) {
    if (i > 0 && (digits.length - i) % 3 == 0) grouped.write(',');
    grouped.write(digits[i]);
  }
  final number = parts.length > 1 ? '$grouped.${parts[1]}' : '$grouped';
  return unit.isEmpty ? number : '$number $unit';
}

/// User-facing zh-TW message for a failed history fetch or prediction.
/// Never leaks raw backend bodies; an HTTP status is named when known.
String prophetErrorMessage(Object error, {String? baseUrl}) {
  if (error is TimeoutException) {
    return '連線逾時：Prophet 後端或資料庫回應太慢，請稍後再試。';
  }
  if (error is FirebaseException) {
    return switch (error.code) {
      'permission-denied' => '沒有讀取歷史資料的權限，請聯絡管理員。',
      'failed-precondition' => '歷史資料查詢尚未就緒（索引建立中），請稍後再試。',
      'unavailable' => '資料庫暫時無法連線，請稍後再試。',
      _ => '讀取歷史資料失敗，請稍後再試。',
    };
  }
  if (error is FormatException) {
    return 'Prophet 後端回傳的資料格式無法解析，請聯絡管理員確認後端版本。';
  }
  final text = error.toString();
  final statusMatch = RegExp(
    r'Prophet predict failed: (\d{3})',
  ).firstMatch(text);
  if (statusMatch != null) {
    final status = statusMatch.group(1);
    if (status == '404') {
      return '找不到 Prophet 預測服務（HTTP 404），請確認後端位址設定是否正確。';
    }
    if (status!.startsWith('5')) {
      return 'Prophet 後端發生錯誤（HTTP $status），可能是歷史資料不足或服務異常，請稍後再試。';
    }
    return 'Prophet 預測請求失敗（HTTP $status），請稍後再試。';
  }
  final looksLikeConnectionFailure =
      text.contains('SocketException') ||
      text.contains('ClientException') ||
      text.contains('Failed host lookup') ||
      text.contains('Connection refused') ||
      text.contains('XMLHttpRequest') ||
      text.contains('Failed to fetch');
  if (looksLikeConnectionFailure) {
    final url = baseUrl ?? '';
    final isLocalDefault =
        url.contains('localhost') || url.contains('127.0.0.1');
    if (isLocalDefault) {
      return '無法連線到 Prophet 後端。目前使用本機預設位址（$url），'
          '請確認本機服務已啟動；正式環境需以 '
          '--dart-define=SCV_PROPHET_BASE_URL 設定後端位址。';
    }
    return '無法連線到 Prophet 後端${url.isEmpty ? '' : '（$url）'}，'
        '請確認服務是否啟動、位址是否正確。';
  }
  return '預測失敗，請稍後再試。';
}

// ---------------------------------------------------------------------------
// Page
// ---------------------------------------------------------------------------

class ProphetForecastPage extends StatefulWidget {
  final ProphetService? service;
  final FirebaseFirestore? firestore;
  final String? initialDeviceId;

  /// False (default) renders as a tab body; true adds a Scaffold + AppBar
  /// for use as a pushed route.
  final bool showAppBar;

  const ProphetForecastPage({
    super.key,
    this.service,
    this.firestore,
    this.initialDeviceId,
    this.showAppBar = false,
  });

  @override
  State<ProphetForecastPage> createState() => _ProphetForecastPageState();
}

class _ProphetResult {
  final ProphetDeviceOption device;
  final ProphetFieldOption field;
  final int horizonHours;
  final int intervalMinutes;
  final List<ProphetReadingPoint> history;
  final ProphetForecast forecast;
  final DateTime generatedAt;

  const _ProphetResult({
    required this.device,
    required this.field,
    required this.horizonHours,
    required this.intervalMinutes,
    required this.history,
    required this.forecast,
    required this.generatedAt,
  });
}

class _ProphetForecastPageState extends State<ProphetForecastPage> {
  late final ProphetService _service = widget.service ?? ProphetService();
  Stream<QuerySnapshot>? _sensorsStream;
  Object? _sensorsStreamError;

  String? _selectedDeviceId;
  String? _selectedFieldKey;
  int _horizonHours = 24;
  bool _loading = false;
  String? _error;
  _ProphetResult? _result;
  bool? _backendHealthy;

  // Effective selection resolved during build (auto-selects the first
  // device/field); the run button reads these.
  ProphetDeviceOption? _effectiveDevice;
  ProphetFieldOption? _effectiveField;

  @override
  void initState() {
    super.initState();
    _selectedDeviceId = widget.initialDeviceId;
    try {
      // No orderBy: legacy sensor docs may lack created_at and would
      // silently vanish (same reasoning as main.dart's dropdowns).
      _sensorsStream = (widget.firestore ?? FirebaseFirestore.instance)
          .collection('sensors')
          .snapshots();
    } catch (e) {
      _sensorsStreamError = e;
    }
    _checkBackendHealth();
  }

  Future<void> _checkBackendHealth() async {
    final healthy = await _service.isHealthy();
    if (mounted) setState(() => _backendHealthy = healthy);
  }

  FirebaseFirestore get _firestore =>
      widget.firestore ?? FirebaseFirestore.instance;

  Future<QuerySnapshot> _fetchHistory(String deviceId) async {
    final stream = _firestore
        .collection('readings')
        .doc(deviceId)
        .collection('stream');
    try {
      return await stream
          .orderBy('timestamp', descending: true)
          .limit(prophetHistoryFetchLimit)
          .get()
          .timeout(const Duration(seconds: 20));
    } on FirebaseException catch (e) {
      if (e.code != 'failed-precondition') rethrow;
      // Missing index: fetch unordered and sort client-side (extraction
      // already sorts), same fallback as main.dart's collection-group query.
      return stream
          .limit(prophetHistoryFetchLimit)
          .get()
          .timeout(const Duration(seconds: 20));
    }
  }

  Future<void> _runForecast() async {
    if (_loading) return;
    final device = _effectiveDevice;
    final field = _effectiveField;
    if (device == null || field == null) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('請先選擇裝置與預測指標')));
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final snapshot = await _fetchHistory(device.id);
      final docs = [
        for (final doc in snapshot.docs)
          (doc.data() as Map).cast<String, dynamic>(),
      ];
      final rawPoints = extractProphetPoints(docs, field);
      if (rawPoints.length < 2) {
        throw const _InsufficientHistoryException();
      }
      final spanMinutes =
          (rawPoints.last.timestampMs - rawPoints.first.timestampMs) ~/ 60000;
      final intervalMinutes = chooseProphetIntervalMinutes(
        historySpanMinutes: spanMinutes,
        horizonHours: _horizonHours,
      );
      final history = aggregateProphetPoints(rawPoints, intervalMinutes);
      if (history.length < 2) {
        throw const _InsufficientHistoryException();
      }
      final forecast = await _service.predict(
        deviceId: device.id,
        readings: [
          for (final p in history)
            {'timestamp': p.timestampMs, 'value': p.value},
        ],
        horizonHours: _horizonHours,
        intervalMinutes: intervalMinutes,
      );
      if (summarizeProphetForecast(forecast.forecast) == null) {
        throw const _EmptyForecastException();
      }
      if (!mounted) return;
      setState(() {
        _result = _ProphetResult(
          device: device,
          field: field,
          horizonHours: _horizonHours,
          intervalMinutes: intervalMinutes,
          history: history,
          forecast: forecast,
          generatedAt: DateTime.now(),
        );
        _backendHealthy = true;
      });
    } on _InsufficientHistoryException {
      if (mounted) {
        setState(() {
          _result = null;
          _error =
              '此裝置的「${field.label}」歷史資料不足，無法生成預測。'
              '請確認裝置有持續上傳資料，或改選其他裝置／指標。';
        });
      }
    } on _EmptyForecastException {
      if (mounted) {
        setState(() {
          _result = null;
          _error = 'Prophet 後端未回傳任何預測資料，請稍後再試。';
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _result = null;
          _error = prophetErrorMessage(e, baseUrl: _service.baseUrl);
        });
      }
      _checkBackendHealth();
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  void _onDeviceChanged(String? deviceId) {
    setState(() {
      _selectedDeviceId = deviceId;
      _selectedFieldKey = null;
      _result = null;
      _error = null;
    });
  }

  void _onFieldChanged(String? fieldKey) {
    setState(() {
      _selectedFieldKey = fieldKey;
      _result = null;
      _error = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final body = _buildBody(context);
    if (!widget.showAppBar) return body;
    return Scaffold(
      appBar: AppBar(title: const Text('Prophet 用水預測')),
      body: body,
    );
  }

  Widget _buildBody(BuildContext context) {
    if (_sensorsStreamError != null || _sensorsStream == null) {
      return const _MessageCard(
        icon: Icons.cloud_off_outlined,
        message: '裝置資料暫時無法讀取，請稍後再試。',
      );
    }
    return StreamBuilder<QuerySnapshot>(
      stream: _sensorsStream,
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return const _MessageCard(
            icon: Icons.cloud_off_outlined,
            message: '裝置資料暫時無法讀取，請稍後再試。',
          );
        }
        if (!snapshot.hasData) {
          return const Center(child: CircularProgressIndicator());
        }
        final devices = parseProphetDevices([
          for (final doc in snapshot.data!.docs)
            (docId: doc.id, data: (doc.data() as Map).cast<String, dynamic>()),
        ]);
        if (devices.isEmpty) {
          return const _MessageCard(
            icon: Icons.sensors_off_outlined,
            message: '目前沒有裝置，請先新增裝置後再使用 Prophet 預測。',
          );
        }
        final device = devices.firstWhere(
          (d) => d.id == _selectedDeviceId,
          orElse: () => devices.first,
        );
        final field = device.fields.isEmpty
            ? null
            : device.fields.firstWhere(
                (f) => f.key == _selectedFieldKey,
                orElse: () => device.fields.first,
              );
        _effectiveDevice = device;
        _effectiveField = field;

        return ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 960),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _buildHeader(),
                    const SizedBox(height: 12),
                    _buildControls(devices, device, field),
                    const SizedBox(height: 12),
                    if (_loading) ...[
                      const _MessageCard(
                        icon: Icons.hourglass_top_outlined,
                        message: '正在讀取歷史資料並生成 Prophet 預測…',
                        showSpinner: true,
                      ),
                    ] else if (_error != null) ...[
                      _buildErrorCard(),
                    ] else if (_result != null) ...[
                      _buildResultCard(_result!),
                    ] else ...[
                      const _MessageCard(
                        icon: Icons.insights_outlined,
                        message:
                            '選擇裝置、指標與預測期間後，按下「生成預測」'
                            '即可查看 Prophet 的歷史趨勢與未來預測（含信賴區間）。',
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _buildHeader() {
    final healthy = _backendHealthy;
    final (statusText, statusColor) = switch (healthy) {
      null => ('Prophet 後端：檢查中…', _mutedText),
      true => ('Prophet 後端：已連線', const Color(0xFF2E9E5B)),
      false => ('Prophet 後端：無法連線', _danger),
    };
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Icon(Icons.insights, color: _primary, size: 28),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Prophet 用水預測',
                style: TextStyle(
                  fontSize: 20,
                  fontWeight: FontWeight.w700,
                  color: _text,
                ),
              ),
              const SizedBox(height: 2),
              const Text(
                '依裝置歷史讀值以 Prophet 時間序列模型預測未來趨勢。',
                style: TextStyle(color: _mutedText),
              ),
              const SizedBox(height: 4),
              Text(
                statusText,
                style: TextStyle(
                  color: statusColor,
                  fontWeight: FontWeight.w600,
                  fontSize: 13,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildControls(
    List<ProphetDeviceOption> devices,
    ProphetDeviceOption device,
    ProphetFieldOption? field,
  ) {
    return _Card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          DropdownButtonFormField<String>(
            key: ValueKey('device-${device.id}'),
            initialValue: device.id,
            isExpanded: true,
            items: [
              for (final d in devices)
                DropdownMenuItem(value: d.id, child: Text(d.displayLabel)),
            ],
            onChanged: _loading ? null : _onDeviceChanged,
            decoration: const InputDecoration(
              labelText: '選擇裝置',
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 12),
          if (field == null)
            const Text(
              '此裝置未定義可預測的指標（schema 無 fields），請改選其他裝置。',
              style: TextStyle(color: _danger),
            )
          else
            DropdownButtonFormField<String>(
              key: ValueKey('field-${device.id}-${field.key}'),
              initialValue: field.key,
              isExpanded: true,
              items: [
                for (final f in device.fields)
                  DropdownMenuItem(
                    value: f.key,
                    child: Text(
                      f.unit.isEmpty ? f.label : '${f.label}（${f.unit}）',
                    ),
                  ),
              ],
              onChanged: _loading ? null : _onFieldChanged,
              decoration: const InputDecoration(
                labelText: '預測指標',
                border: OutlineInputBorder(),
              ),
            ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              const Text(
                '預測期間',
                style: TextStyle(fontWeight: FontWeight.w600, color: _text),
              ),
              for (final hours in prophetHorizonOptionsHours)
                ChoiceChip(
                  label: Text(prophetHorizonLabel(hours)),
                  selected: _horizonHours == hours,
                  onSelected: _loading
                      ? null
                      : (_) => setState(() => _horizonHours = hours),
                ),
            ],
          ),
          const SizedBox(height: 16),
          Align(
            alignment: Alignment.centerRight,
            child: FilledButton.icon(
              onPressed: (_loading || field == null) ? null : _runForecast,
              icon: _loading
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white,
                      ),
                    )
                  : const Icon(Icons.insights, size: 18),
              label: Text(_loading ? '生成中…' : '生成預測'),
              style: FilledButton.styleFrom(
                backgroundColor: _primary,
                foregroundColor: Colors.white,
                padding: const EdgeInsets.symmetric(
                  horizontal: 20,
                  vertical: 12,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildErrorCard() {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: const Color(0xFFFFF2F2),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: const Color(0xFFFFD9D9)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.error_outline, color: _danger),
              const SizedBox(width: 8),
              const Text(
                '預測失敗',
                style: TextStyle(
                  fontWeight: FontWeight.w700,
                  color: _text,
                  fontSize: 16,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(_error!, style: const TextStyle(color: _text, height: 1.4)),
          const SizedBox(height: 12),
          OutlinedButton.icon(
            onPressed: _loading ? null : _runForecast,
            icon: const Icon(Icons.refresh, size: 18),
            label: const Text('重試'),
          ),
        ],
      ),
    );
  }

  Widget _buildResultCard(_ProphetResult result) {
    final summary = summarizeProphetForecast(result.forecast.forecast)!;
    final chart = buildProphetChartData(
      history: result.history,
      forecast: result.forecast.forecast,
    );
    final unit = result.field.unit;
    final trainingPoints = result.forecast.modelInfo.trainingPoints > 0
        ? result.forecast.modelInfo.trainingPoints
        : result.history.length;
    final lowData = result.history.length < 48;

    return _Card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '${result.device.displayLabel}・${result.field.label}'
            '（未來 ${prophetHorizonLabel(result.horizonHours)}）',
            style: const TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w700,
              color: _text,
            ),
          ),
          const SizedBox(height: 8),
          const Wrap(
            spacing: 16,
            runSpacing: 4,
            children: [
              _LegendItem(color: _primary, label: '歷史資料'),
              _LegendItem(
                color: _forecastColor,
                label: 'Prophet 預測',
                dashed: true,
              ),
              _LegendItem(
                color: Color(0xFFFFD9B3),
                label: '信賴區間',
                filled: true,
              ),
            ],
          ),
          const SizedBox(height: 12),
          SizedBox(height: 320, child: _buildChart(chart, unit)),
          if (lowData) ...[
            const SizedBox(height: 10),
            const Text(
              '提醒：可用歷史資料較少（少於 48 個彙總點），預測僅供參考。',
              style: TextStyle(color: _mutedText, fontSize: 13),
            ),
          ],
          const SizedBox(height: 16),
          Wrap(
            spacing: 12,
            runSpacing: 12,
            children: [
              _StatBox(
                label: '預測平均',
                value: formatProphetValue(summary.average, unit),
              ),
              _StatBox(
                label: '預測最高',
                value: formatProphetValue(summary.peak, unit),
                detail: formatProphetDateTime(summary.peakTimestampMs),
              ),
              _StatBox(
                label: '預測最低',
                value: formatProphetValue(summary.minimum, unit),
                detail: formatProphetDateTime(summary.minimumTimestampMs),
              ),
              _StatBox(
                label: '預測期間',
                value: prophetHorizonLabel(result.horizonHours),
                detail: '${formatProphetDateTime(summary.firstTimestampMs)} 起',
              ),
              _StatBox(
                label: '訓練資料',
                value: '$trainingPoints 點',
                detail:
                    '每 ${result.intervalMinutes} 分鐘彙總・歷史 '
                    '${formatProphetDateTime(result.history.first.timestampMs)}'
                    ' ～ ${formatProphetDateTime(result.history.last.timestampMs)}',
              ),
              _StatBox(
                label: '生成時間',
                value: formatProphetDateTime(
                  result.generatedAt.millisecondsSinceEpoch,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildChart(ProphetChartData chart, String unit) {
    final spanHours = chart.maxX - chart.minX;
    // Aim for roughly six x labels regardless of span.
    final xInterval = math.max(1.0, (spanHours / 6).ceilToDouble());
    final yInterval = (chart.maxY - chart.minY) / 4;

    LineChartBarData bandLine(List<FlSpot> spots) => LineChartBarData(
      spots: spots,
      isCurved: false,
      barWidth: 1,
      color: _forecastColor.withValues(alpha: 0.45),
      dotData: const FlDotData(show: false),
    );

    return LineChart(
      LineChartData(
        minX: chart.minX,
        maxX: chart.maxX,
        minY: chart.minY,
        maxY: chart.maxY,
        clipData: const FlClipData.all(),
        gridData: FlGridData(
          show: true,
          drawVerticalLine: false,
          horizontalInterval: yInterval > 0 ? yInterval : null,
          getDrawingHorizontalLine: (_) =>
              const FlLine(color: Color(0x80E6E6E6), strokeWidth: 1),
        ),
        borderData: FlBorderData(
          show: true,
          border: Border.all(color: const Color(0xFFE0E0E0)),
        ),
        titlesData: FlTitlesData(
          topTitles: const AxisTitles(
            sideTitles: SideTitles(showTitles: false),
          ),
          rightTitles: const AxisTitles(
            sideTitles: SideTitles(showTitles: false),
          ),
          leftTitles: AxisTitles(
            sideTitles: SideTitles(
              showTitles: true,
              reservedSize: 52,
              interval: yInterval > 0 ? yInterval : null,
              getTitlesWidget: (value, meta) => SideTitleWidget(
                meta: meta,
                child: Text(
                  formatProphetValue(value),
                  style: const TextStyle(fontSize: 11, color: _mutedText),
                ),
              ),
            ),
          ),
          bottomTitles: AxisTitles(
            sideTitles: SideTitles(
              showTitles: true,
              reservedSize: 34,
              interval: xInterval,
              getTitlesWidget: (value, meta) => SideTitleWidget(
                meta: meta,
                child: Text(
                  formatProphetAxisTime(
                    chart.originMs + (value * 3600000).round(),
                  ),
                  style: const TextStyle(fontSize: 11, color: _mutedText),
                ),
              ),
            ),
          ),
        ),
        lineTouchData: LineTouchData(
          touchTooltipData: LineTouchTooltipData(
            getTooltipItems: (spots) {
              const labels = ['歷史', '信賴下限', '信賴上限', '預測'];
              return [
                for (final spot in spots)
                  LineTooltipItem(
                    '${labels[spot.barIndex.clamp(0, labels.length - 1)]} '
                    '${formatProphetValue(spot.y, unit)}\n'
                    '${formatProphetDateTime(chart.originMs + (spot.x * 3600000).round())}',
                    const TextStyle(color: Colors.white, fontSize: 12),
                  ),
              ];
            },
          ),
        ),
        // Bar order: 0 history, 1 lower bound, 2 upper bound, 3 forecast.
        betweenBarsData: [
          BetweenBarsData(
            fromIndex: 1,
            toIndex: 2,
            color: _forecastColor.withValues(alpha: 0.18),
          ),
        ],
        lineBarsData: [
          LineChartBarData(
            spots: chart.historySpots,
            isCurved: false,
            barWidth: 2.5,
            color: _primary,
            belowBarData: BarAreaData(
              show: true,
              gradient: const LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [Color(0x262D6EFF), Color(0x002D6EFF)],
              ),
            ),
            dotData: const FlDotData(show: false),
          ),
          bandLine(chart.lowerSpots),
          bandLine(chart.upperSpots),
          LineChartBarData(
            spots: chart.forecastSpots,
            isCurved: false,
            barWidth: 2.5,
            color: _forecastColor,
            dashArray: [6, 4],
            dotData: const FlDotData(show: false),
          ),
        ],
      ),
    );
  }
}

class _InsufficientHistoryException implements Exception {
  const _InsufficientHistoryException();
}

class _EmptyForecastException implements Exception {
  const _EmptyForecastException();
}

class _Card extends StatelessWidget {
  final Widget child;

  const _Card({required this.child});

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: _surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: _border),
        boxShadow: const [
          BoxShadow(
            color: Color(0x14000000),
            blurRadius: 14,
            offset: Offset(0, 6),
          ),
        ],
      ),
      child: Padding(padding: const EdgeInsets.all(16), child: child),
    );
  }
}

class _MessageCard extends StatelessWidget {
  final IconData icon;
  final String message;
  final bool showSpinner;

  const _MessageCard({
    required this.icon,
    required this.message,
    this.showSpinner = false,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.all(16),
      child: _Card(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (showSpinner)
              const CircularProgressIndicator()
            else
              Icon(icon, size: 36, color: _primary),
            const SizedBox(height: 12),
            Text(
              message,
              textAlign: TextAlign.center,
              style: const TextStyle(color: _text, height: 1.4),
            ),
          ],
        ),
      ),
    );
  }
}

class _LegendItem extends StatelessWidget {
  final Color color;
  final String label;
  final bool dashed;
  final bool filled;

  const _LegendItem({
    required this.color,
    required this.label,
    this.dashed = false,
    this.filled = false,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (dashed)
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (var i = 0; i < 3; i++) ...[
                if (i > 0) const SizedBox(width: 3),
                Container(
                  width: 6,
                  height: 3,
                  decoration: BoxDecoration(
                    color: color,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ],
            ],
          )
        else
          Container(
            width: 22,
            height: filled ? 10 : 3,
            decoration: BoxDecoration(
              color: color,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
        const SizedBox(width: 6),
        Text(label, style: const TextStyle(color: _mutedText, fontSize: 13)),
      ],
    );
  }
}

class _StatBox extends StatelessWidget {
  final String label;
  final String value;
  final String? detail;

  const _StatBox({required this.label, required this.value, this.detail});

  @override
  Widget build(BuildContext context) {
    return Container(
      constraints: const BoxConstraints(minWidth: 150),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: _primarySoft,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(label, style: const TextStyle(color: _mutedText, fontSize: 12)),
          const SizedBox(height: 2),
          Text(
            value,
            style: const TextStyle(
              color: _text,
              fontSize: 17,
              fontWeight: FontWeight.w700,
            ),
          ),
          if (detail != null) ...[
            const SizedBox(height: 2),
            Text(
              detail!,
              style: const TextStyle(color: _mutedText, fontSize: 12),
            ),
          ],
        ],
      ),
    );
  }
}
