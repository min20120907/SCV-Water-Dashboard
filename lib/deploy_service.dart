import 'dart:convert';
import 'package:http/http.dart' as http;

/// Client for the SSH remote deployment service.
/// Deploys sensor drivers to Raspberry Pi via SSH.
///
/// Configuration is supplied at build time via --dart-define (no trailing
/// '/' on the URL):
///   flutter build web \
///     --dart-define=SCV_DEPLOY_BASE_URL=https://deploy.example.com \
///     --dart-define=SCV_DEPLOY_API_KEY=<key>
/// The base URL defaults to the local-dev service http://localhost:8767
/// (on a public website "localhost" is the visitor's own machine, so
/// production builds must set SCV_DEPLOY_BASE_URL).
///
/// The API key has NO default and is no longer embedded in source. Builds
/// without SCV_DEPLOY_API_KEY will fail deploy/scan/diagram/research/
/// inspect calls with a clear StateError instead of silently sending a
/// baked-in credential. NOTE: a dart-define key is still extractable from
/// a shipped web/mobile build; the durable fix is a server-side proxy that
/// holds the key and authenticates users (see issue #2).
class DeployService {
  final String baseUrl;

  static const String _apiKey = String.fromEnvironment('SCV_DEPLOY_API_KEY');

  DeployService({String? baseUrl})
      : baseUrl = baseUrl ??
            const String.fromEnvironment(
              'SCV_DEPLOY_BASE_URL',
              defaultValue: 'http://localhost:8767',
            );

  /// Throws a clear error when no key was compiled in, rather than sending
  /// an unauthenticated request that fails opaquely on the server.
  void _requireApiKey() {
    if (_apiKey.isEmpty) {
      throw StateError(
        'SCV_DEPLOY_API_KEY is not set. Rebuild with '
        '--dart-define=SCV_DEPLOY_API_KEY=<key> to use deploy features.',
      );
    }
  }

  Map<String, String> _headers({bool json = true}) => {
        if (json) 'Content-Type': 'application/json',
        if (_apiKey.isNotEmpty) 'X-API-Key': _apiKey,
      };

  static Map<String, dynamic> _decodeMap(String body, String what) {
    final decoded = jsonDecode(body);
    if (decoded is! Map) {
      throw FormatException('$what response is not a JSON object');
    }
    return decoded.cast<String, dynamic>();
  }

  /// Deploy a sensor driver to a Raspberry Pi via SSH.
  Future<DeployResult> deploy({
    required String deviceId,
    required String sensorDescription,
    required String protocol,
    required Map<String, dynamic> schema,
    required String piHost,
    int piPort = 22,
    String piUser = 'pi',
    required String piSshKey,
    required Map<String, dynamic> firebaseConfig,
  }) async {
    _requireApiKey();
    final response = await http.post(
      Uri.parse('$baseUrl/deploy'),
      headers: _headers(),
      body: jsonEncode({
        'device_id': deviceId,
        'sensor_description': sensorDescription,
        'protocol': protocol,
        'schema': schema,
        'pi_host': piHost,
        'pi_port': piPort,
        'pi_user': piUser,
        'pi_ssh_key': piSshKey,
        'firebase_config': firebaseConfig,
      }),
      // SSH deployment to a Pi can take minutes.
    ).timeout(const Duration(minutes: 5));

    if (response.statusCode != 200) {
      throw Exception('Deploy failed: ${response.statusCode} ${response.body}');
    }

    return DeployResult.fromJson(_decodeMap(response.body, 'Deploy'));
  }

  /// Undeploy / unbind a sensor driver from a Raspberry Pi via SSH.
  Future<bool> undeploy({
    required String deviceId,
    required String piHost,
    int piPort = 22,
    String piUser = 'pi',
    String piSshKey = '',
  }) async {
    _requireApiKey();
    final response = await http.post(
      Uri.parse('$baseUrl/undeploy'),
      headers: _headers(),
      body: jsonEncode({
        'device_id': deviceId,
        'pi_host': piHost,
        'pi_port': piPort,
        'pi_user': piUser,
        'pi_ssh_key': piSshKey,
      }),
    ).timeout(const Duration(seconds: 60));
    if (response.statusCode != 200) return false;
    try {
      return _decodeMap(response.body, 'Undeploy')['success'] == true;
    } catch (_) {
      return false;
    }
  }

  /// Scan local network for Raspberry Pi devices.
  Future<List<DiscoveredDevice>> scan() async {
    _requireApiKey();
    final response = await http
        .get(Uri.parse('$baseUrl/scan'), headers: _headers(json: false))
        .timeout(const Duration(seconds: 30));
    if (response.statusCode != 200) {
      throw Exception('Scan failed: ${response.statusCode}');
    }
    final devices = _decodeMap(response.body, 'Scan')['devices'];
    if (devices is! List) return const [];
    return devices
        .whereType<Map>()
        .map((e) => DiscoveredDevice.fromJson(e.cast<String, dynamic>()))
        .toList();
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

  /// Render a Fritzing hardware installation diagram for a site.
  ///
  /// The diagram is generated server-side because it needs Fritzing, the LLM
  /// credentials and the SSH keys -- none of which belong on the phone. Call
  /// this after deployment, not before.
  Future<HardwareDiagram> generateHardwareDiagram({
    required String siteId,
    required String siteName,
    required List<Map<String, dynamic>> sensors,
    bool useLlm = true,
  }) async {
    _requireApiKey();
    final response = await http.post(
      Uri.parse('$baseUrl/hardware/diagram'),
      headers: _headers(),
      body: jsonEncode({
        'site_id': siteId,
        'site_name': siteName,
        'sensors': sensors,
        'use_llm': useLlm,
      }),
      // Fritzing render + LLM layout can be slow.
    ).timeout(const Duration(minutes: 2));

    if (response.statusCode != 200) {
      String detail = response.body;
      try {
        final parsed = jsonDecode(response.body);
        if (parsed is Map && parsed['detail'] != null) {
          detail = parsed['detail'].toString();
        }
      } catch (_) {}
      throw Exception('硬體安裝圖生成失敗：$detail');
    }

    return HardwareDiagram.fromJson(_decodeMap(response.body, 'Hardware diagram'));
  }

  /// RESEARCH phase: datasheet web research -> LLM driver codegen -> on-Pi
  /// selftest gate. Slow (web + LLM + 3 selftest attempts; ~2-4 min).
  /// success=true only if the on-Pi selftest passes; no_device with scan
  /// evidence is an honest hardware result, not a pipeline failure.
  Future<ResearchResult> research({
    required String model,
    required String siteId,
    bool forceResearch = false,
  }) async {
    _requireApiKey();
    final response = await http
        .post(
          Uri.parse('$baseUrl/pipeline/research'),
          headers: _headers(),
          body: jsonEncode({
            'model': model,
            'site_id': siteId,
            'force_research': forceResearch,
          }),
        )
        .timeout(const Duration(minutes: 10));
    if (response.statusCode != 200) {
      throw Exception('Research failed: ${response.statusCode} ${response.body}');
    }
    return ResearchResult.fromJson(_decodeMap(response.body, 'Research'));
  }

  /// Inspect currently running sensors, USB devices, I2C, and GPIO status on Pi.
  Future<HardwareInspectResult> inspectHardware({
    String? host,
    int? port,
    String? user,
  }) async {
    final body = <String, dynamic>{};
    if (host != null) body['pi_host'] = host;
    if (port != null) body['pi_port'] = port;
    if (user != null) body['pi_user'] = user;

    _requireApiKey();
    final response = await http
        .post(
          Uri.parse('$baseUrl/hardware/inspect'),
          headers: _headers(),
          body: jsonEncode(body),
        )
        .timeout(const Duration(seconds: 20));
    if (response.statusCode != 200) {
      throw Exception('Hardware inspection failed: ${response.statusCode} ${response.body}');
    }
    final raw = jsonDecode(response.body);
    return HardwareInspectResult.fromJson(
      raw is Map ? raw : {},
    );
  }
}

class HardwareInspectResult {
  final bool success;
  final String host;
  final List<String> sensors;
  final List<String> usb;
  final List<String> i2c;
  final List<String> gpio;
  final String? error;

  const HardwareInspectResult({
    required this.success,
    required this.host,
    required this.sensors,
    required this.usb,
    required this.i2c,
    required this.gpio,
    this.error,
  });

  factory HardwareInspectResult.fromJson(Map raw) {
    final json = Map<String, dynamic>.from(raw);
    final rawSensors = json['sensors'];
    final sensorsList = (rawSensors is List ? rawSensors : const [])
        .map((s) => s is Map ? "${s['name']} (PID: ${s['pid']})" : s.toString())
        .toList();
    final rawUsb = json['usb'];
    final usbList =
        (rawUsb is List ? rawUsb : const []).map((e) => e.toString()).toList();
    final i2cMap = json['i2c'] is Map ? (json['i2c'] as Map) : {};
    final List<String> i2cList = [];
    i2cMap.forEach((k, v) {
      if (v is List && v.isNotEmpty) {
        i2cList.add('$k: ${v.join(', ')}');
      }
    });
    final rawGpio = json['gpio'];
    final gpioList =
        (rawGpio is List ? rawGpio : const []).map((e) => e.toString()).toList();

    return HardwareInspectResult(
      success: json['success'] == true,
      host: json['host']?.toString() ?? '',
      sensors: sensorsList,
      usb: usbList,
      i2c: i2cList,
      gpio: gpioList,
      error: json['error']?.toString(),
    );
  }
}

class ResearchResult {
  final bool success;
  final bool verified;
  final String deviceId;
  final String mode; // catalog | research
  final String protocol;
  final List<String> fieldKeys;
  final List<String> sources;
  final String message;
  final String logsTail;

  const ResearchResult({
    required this.success,
    required this.verified,
    required this.deviceId,
    required this.mode,
    required this.protocol,
    required this.fieldKeys,
    required this.sources,
    required this.message,
    required this.logsTail,
  });

  factory ResearchResult.fromJson(Map<String, dynamic> json) {
    return ResearchResult(
      success: json['success'] == true,
      verified: json['verified'] == true,
      deviceId: json['device_id']?.toString() ?? '',
      mode: json['mode']?.toString() ?? '',
      protocol: json['protocol']?.toString() ?? '',
      fieldKeys: _stringList(json['fields'], (e) =>
          e is Map ? (e['key']?.toString() ?? '') : e.toString()),
      sources: _stringList(json['sources'], (e) => e is Map
          ? (e['title']?.toString() ?? e['url']?.toString() ?? '')
          : e.toString()),
      message: json['message']?.toString() ?? '',
      logsTail: json['logs_tail']?.toString() ?? '',
    );
  }
}

/// One rendered wiring row (sensor pin -> Pi pin).
class WiringRow {
  final String sensor;
  final String sensorPin;
  final String piPin;
  final String function;

  const WiringRow({
    required this.sensor,
    required this.sensorPin,
    required this.piPin,
    required this.function,
  });

  factory WiringRow.fromJson(Map<String, dynamic> json) {
    return WiringRow(
      sensor: json['sensor']?.toString() ?? '',
      sensorPin: json['sensor_pin']?.toString() ?? '',
      piPin: json['pi_pin']?.toString() ?? '-',
      function: json['function']?.toString() ?? '',
    );
  }
}

class HardwareDiagram {
  /// PNG bytes of the Fritzing breadboard render.
  final List<int> pngBytes;
  final String svg;
  final String fzzPath;
  final List<WiringRow> wiringTable;
  final List<String> warnings;
  final String runId;

  const HardwareDiagram({
    required this.pngBytes,
    required this.svg,
    required this.fzzPath,
    required this.wiringTable,
    required this.warnings,
    required this.runId,
  });

  factory HardwareDiagram.fromJson(Map<String, dynamic> json) {
    final rawIr = json['ir'];
    final ir = rawIr is Map ? rawIr.cast<String, dynamic>() : const <String, dynamic>{};
    final warns = _stringList(ir['warnings_from_code'], (e) => e.toString());
    final rawPng = json['png_base64'];
    List<int> pngBytes = const [];
    if (rawPng is String && rawPng.isNotEmpty) {
      try {
        pngBytes = base64Decode(rawPng);
      } catch (_) {
        pngBytes = const []; // invalid base64: show empty image, don't crash
      }
    }
    final rawWiring = json['wiring_table'];
    return HardwareDiagram(
      pngBytes: pngBytes,
      svg: json['svg']?.toString() ?? '',
      fzzPath: json['fzz']?.toString() ?? '',
      wiringTable: rawWiring is List
          ? rawWiring
              .whereType<Map>()
              .map((e) => WiringRow.fromJson(e.cast<String, dynamic>()))
              .toList()
          : const [],
      warnings: warns,
      runId: json['run_id']?.toString() ?? '',
    );
  }
}

class DiscoveredDevice {
  final String ip;
  final int port;
  final String name;
  final String method;
  final String? mac;

  DiscoveredDevice({
    required this.ip,
    required this.port,
    required this.name,
    required this.method,
    this.mac,
  });

  factory DiscoveredDevice.fromJson(Map<String, dynamic> json) {
    final rawPort = json['port'];
    return DiscoveredDevice(
      ip: json['ip']?.toString() ?? '',
      port: rawPort is num
          ? rawPort.toInt()
          : (rawPort is String ? int.tryParse(rawPort) ?? 0 : 0),
      name: json['name']?.toString() ?? '',
      method: json['method']?.toString() ?? '',
      mac: json['mac']?.toString(),
    );
  }
}

class DeployResult {
  final bool success;
  final String deviceId;
  final String message;
  final List<String> logs;
  final String deployedAt;

  DeployResult({
    required this.success,
    required this.deviceId,
    required this.message,
    required this.logs,
    required this.deployedAt,
  });

  factory DeployResult.fromJson(Map<String, dynamic> json) {
    return DeployResult(
      success: json['success'] == true,
      deviceId: json['device_id']?.toString() ?? '',
      message: json['message']?.toString() ?? '',
      logs: _stringList(json['logs'], (e) => e.toString()),
      deployedAt: json['deployed_at']?.toString() ?? '',
    );
  }
}

/// Maps a JSON list to strings; non-list values yield an empty list.
List<String> _stringList(Object? value, String Function(Object?) convert) {
  if (value is! List) return const [];
  return value.map(convert).toList();
}
