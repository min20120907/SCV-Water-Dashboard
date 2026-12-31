import 'dart:convert';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:http/http.dart' as http;

/// Client for the Prophet prediction service.
/// Replaces Gemini-based curve prediction with proper time-series forecasting.
///
/// Backend URL can be overridden at build time (no trailing '/'):
///   flutter build web --dart-define=SCV_PROPHET_BASE_URL=https://prophet.example.com
/// Without the override the web build calls the page's own origin, so a
/// same-origin proxy for /predict works everywhere: locally serve_web.py
/// proxies it to the service, and in production the cloudflared ingress
/// rule does the same job. Non-web builds keep the local-dev default.
class ProphetService {
  final String baseUrl;

  ProphetService({String? baseUrl}) : baseUrl = baseUrl ?? _defaultBaseUrl();

  static const String _baseOverride =
      String.fromEnvironment('SCV_PROPHET_BASE_URL');

  static String _defaultBaseUrl() {
    if (_baseOverride.isNotEmpty) return _baseOverride;
    if (kIsWeb) return Uri.base.origin;
    return 'http://localhost:8766';
  }

  /// Fetch historical readings from Firestore and get Prophet forecast.
  /// 
  /// [readings] — list of {"timestamp": epoch_ms, "value": double}
  /// [horizonHours] — how many hours ahead to predict (default 24)
  /// [intervalMinutes] — aggregation bucket size (default 60)
  Future<ProphetForecast> predict({
    required String deviceId,
    required List<Map<String, dynamic>> readings,
    int horizonHours = 24,
    int intervalMinutes = 60,
  }) async {
    final response = await http.post(
      Uri.parse('$baseUrl/predict'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({
        'device_id': deviceId,
        'readings': readings,
        'horizon_hours': horizonHours,
        'interval_minutes': intervalMinutes,
      }),
    ).timeout(const Duration(seconds: 30));

    if (response.statusCode != 200) {
      throw Exception('Prophet predict failed: ${response.statusCode} ${response.body}');
    }

    final decoded = jsonDecode(response.body);
    if (decoded is! Map) {
      throw const FormatException('Prophet predict response is not a JSON object');
    }
    return ProphetForecast.fromJson(decoded.cast<String, dynamic>());
  }

  /// Health check
  Future<bool> isHealthy() async {
    try {
      final response = await http
          .get(Uri.parse('$baseUrl/health'))
          .timeout(const Duration(seconds: 5));
      return response.statusCode == 200;
    } catch (_) {
      return false;
    }
  }
}

/// Response from the Prophet service.
class ProphetForecast {
  final String deviceId;
  final List<ForecastPoint> forecast;
  final ModelInfo modelInfo;

  ProphetForecast({
    required this.deviceId,
    required this.forecast,
    required this.modelInfo,
  });

  factory ProphetForecast.fromJson(Map<String, dynamic> json) {
    final rawForecast = json['forecast'];
    final rawModelInfo = json['model_info'];
    return ProphetForecast(
      deviceId: json['device_id']?.toString() ?? '',
      forecast: rawForecast is List
          ? rawForecast
              .whereType<Map>()
              .map((e) => ForecastPoint.fromJson(e.cast<String, dynamic>()))
              .toList()
          : const [],
      modelInfo: ModelInfo.fromJson(
        rawModelInfo is Map ? rawModelInfo.cast<String, dynamic>() : const {},
      ),
    );
  }
}

class ForecastPoint {
  final int timestamp; // epoch ms
  final double yhat;
  final double yhatLower;
  final double yhatUpper;

  ForecastPoint({
    required this.timestamp,
    required this.yhat,
    required this.yhatLower,
    required this.yhatUpper,
  });

  factory ForecastPoint.fromJson(Map<String, dynamic> json) {
    return ForecastPoint(
      timestamp: _asInt(json['timestamp']),
      yhat: _asDouble(json['yhat']),
      yhatLower: _asDouble(json['yhat_lower']),
      yhatUpper: _asDouble(json['yhat_upper']),
    );
  }
}

class ModelInfo {
  final int trainingPoints;
  final int intervalMinutes;
  final int horizonHours;
  final int lastTrainingTs;

  ModelInfo({
    required this.trainingPoints,
    required this.intervalMinutes,
    required this.horizonHours,
    required this.lastTrainingTs,
  });

  factory ModelInfo.fromJson(Map<String, dynamic> json) {
    return ModelInfo(
      trainingPoints: _asInt(json['training_points']),
      intervalMinutes: _asInt(json['interval_minutes']),
      horizonHours: _asInt(json['horizon_hours']),
      lastTrainingTs: _asInt(json['last_training_ts']),
    );
  }
}

/// Defensive numeric parsing: accepts num or numeric strings, defaults to 0
/// for missing/garbage values instead of crashing on a hard cast.
int _asInt(Object? value) {
  if (value is num) return value.toInt();
  if (value is String) return int.tryParse(value) ?? double.tryParse(value)?.toInt() ?? 0;
  return 0;
}

double _asDouble(Object? value) {
  if (value is num) return value.toDouble();
  if (value is String) return double.tryParse(value) ?? 0;
  return 0;
}
