import 'dart:async';
import 'dart:convert';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:scv_water_dashboard/gemini_service.dart';
import 'package:scv_water_dashboard/deploy_service.dart';

class AddDevicePage extends StatefulWidget {
  const AddDevicePage({super.key});

  @override
  State<AddDevicePage> createState() => _AddDevicePageState();
}

class _AddDevicePageState extends State<AddDevicePage> {
  final _geminiService = GeminiService();
  final _deployService = DeployService();
  final _manualController = TextEditingController();
  final _idController = TextEditingController();
  final _placeController = TextEditingController();
  final _purposeController = TextEditingController();
  final _endpointController = TextEditingController();
  final _topicController = TextEditingController();
  final _bleServiceController = TextEditingController();
  final _zigbeeIeeeController = TextEditingController();
  String? _selectedSiteId;
  String? _selectedSiteName;
  String _protocol = 'emulator';

  bool _isAnalyzing = false;
  bool _isGeneratingGuide = false;
  bool _isDeploying = false;
  bool _isScanning = false;
  bool _isResearching = false;
  bool _isInspectingHardware = false;
  HardwareInspectResult? _hardwareResult;
  // True once the user types in the ID field; until then the ID is
  // regenerated from the schema type_id whenever a new schema is applied.
  bool _idManuallyEdited = false;
  String? _schemaJson;
  Map<String, dynamic>? _parsedSchema;

  // Discovered Pi devices
  List<DiscoveredDevice> _discoveredDevices = [];
  DiscoveredDevice? _selectedDevice;

  Map<String, dynamic> _buildEmulatorFallbackSchema() {
    return {
      "type_id": "SCV_EMULATOR",
      "fields": [
        {
          "key": "kitchen_flow",
          "label": "廚房流量",
          "unit": "mL/s",
          "data_type": "double",
          "min_threshold": null,
          "max_threshold": 1000,
        },
        {
          "key": "shower_flow",
          "label": "淋浴流量",
          "unit": "mL/s",
          "data_type": "double",
          "min_threshold": null,
          "max_threshold": 1000,
        },
        {
          "key": "bathtub_flow",
          "label": "浴缸流量",
          "unit": "mL/s",
          "data_type": "double",
          "min_threshold": null,
          "max_threshold": 1000,
        },
        {
          "key": "toilet_flow",
          "label": "馬桶流量",
          "unit": "mL/s",
          "data_type": "double",
          "min_threshold": null,
          "max_threshold": 1000,
        },
      ],
    };
  }

  void _showMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message)),
    );
  }

  /// Firestore doc IDs must not contain '/' or whitespace.
  static final RegExp _idPattern = RegExp(r'^[A-Za-z0-9][A-Za-z0-9_-]*$');

  // Sensor models this project actually supports. An AI-parsed type_id that
  // matches none of these may be an invented model with fabricated fields
  // (the LLM happily invents a schema for a nonsense part number), so it
  // requires explicit user confirmation instead of silent acceptance.
  static const List<String> _knownModels = [
    'SCV_EMULATOR', 'EMULATOR', 'BME280', 'BMP280', 'BME680', 'DHT11',
    'DHT22', 'AM2302', 'BH1750', 'HCSR04', 'HC_SR04', 'YF_S201', 'YFS201',
    'MPU6050', 'MPU9250', 'DS18B20', 'SHT31', 'SHT30', 'SHT21', 'HTU21D',
    'TSL2561', 'VEML7700', 'INA219', 'ADS1115', 'MQ2', 'MQ135', 'PMS5003',
    'SDS011', 'SEN0546', 'A02YYUW', 'JSNSR04T',
  ];

  /// Reasons to distrust an AI-parsed schema; empty means it looks sane.
  List<String> _schemaWarnings(Map<String, dynamic> schema) {
    final warnings = <String>[];
    final typeId = schema['type_id']?.toString().trim() ?? '';
    if (typeId.isEmpty) {
      warnings.add('AI 未回傳裝置型號（type_id）');
    } else {
      final normalized = typeId.toUpperCase().replaceAll('-', '_');
      final known = _knownModels.any((m) => normalized.contains(m));
      if (!known) {
        warnings.add('型號「$typeId」不在已知支援清單中，可能是 AI 虛構的型號與欄位');
      }
    }
    final fields = schema['fields'];
    if (fields is! List || fields.isEmpty) {
      warnings.add('AI 未回傳任何感測欄位');
    } else {
      for (final f in fields) {
        if (f is! Map) {
          warnings.add('有欄位格式不正確');
          continue;
        }
        final key = f['key']?.toString().trim() ?? '';
        final unit = f['unit']?.toString().trim() ?? '';
        if (key.isEmpty) warnings.add('有欄位缺少 key');
        if (unit.isEmpty) {
          warnings.add('欄位「${key.isEmpty ? '?' : key}」缺少單位，數值可能不可信');
        }
      }
    }
    return warnings;
  }

  void _applySchema(Map<String, dynamic> schemaMap) {
    _schemaJson = const JsonEncoder.withIndent('  ').convert(schemaMap);
    _parsedSchema = schemaMap;
    // Regenerate the auto ID when the schema/type changes, unless the user
    // typed an ID themselves (previously a stale ID from an earlier parse
    // silently survived a schema change).
    final typeId = schemaMap['type_id']?.toString().trim() ?? '';
    if (typeId.isNotEmpty &&
        (!_idManuallyEdited || _idController.text.trim().isEmpty)) {
      _idController.text = '${typeId}_001';
    }
  }

  Future<void> _analyze() async {
    if (_manualController.text.trim().isEmpty) {
      _showMessage('請先貼上裝置說明書或型號，再按 AI 解析');
      return;
    }
    setState(() => _isAnalyzing = true);

    try {
      final jsonStr = await _geminiService
          .identifySensorSchema(_manualController.text)
          .timeout(const Duration(seconds: 90));
      final decoded = jsonDecode(jsonStr);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('AI 回傳的不是 JSON 物件');
      }
      final schemaMap = decoded;
      final hasError =
          schemaMap.containsKey('error') && schemaMap['error'] != null;
      final looksLikeEmulator = _manualController.text.toLowerCase().contains(
        'emulator',
      );
      if (hasError && !looksLikeEmulator) {
        // Previously the {"error": ...} map was applied as if it were a
        // schema. Surface it instead.
        _showMessage('解析失敗：${schemaMap['error']}');
        return;
      }
      final useFallback = hasError && looksLikeEmulator;
      final nextSchema = useFallback
          ? _buildEmulatorFallbackSchema()
          : schemaMap;

      if (!mounted) return;
      if (useFallback) {
        setState(() {
          _applySchema(nextSchema);
        });
        _showMessage('AI 配額受限，已自動套用模擬器本地範本。');
        return;
      }
      // Require explicit confirmation for schemas that look invented or
      // incomplete; cancelling discards the parse instead of saving it.
      // Nothing touches the form (including the auto device ID) until the
      // user confirms — previously _applySchema ran BEFORE this dialog, so
      // "取消套用" still left the invented ID in the field.
      final warnings = _schemaWarnings(nextSchema);
      if (warnings.isNotEmpty) {
        final confirmed = await showDialog<bool>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: const Text('請確認感測器型號'),
            content: Text(
              '${warnings.map((w) => '• $w').join('\n')}\n\n'
              'AI 可能為不存在的型號編造欄位。請核對實體裝置與說明書後再繼續。',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext, false),
                child: const Text('取消套用'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(dialogContext, true),
                child: const Text('我已確認型號正確'),
              ),
            ],
          ),
        );
        if (!mounted) return;
        if (confirmed != true) {
          _showMessage('已取消套用解析結果，請修正型號或說明後重新解析');
          return;
        }
      }
      setState(() {
        _applySchema(nextSchema);
      });
    } on TimeoutException {
      _showMessage('解析逾時（90 秒），請確認 AI 服務後重試');
    } catch (e) {
      _showMessage('解析失敗: $e');
    } finally {
      if (mounted) {
        setState(() => _isAnalyzing = false);
      }
    }
  }

  Map<String, dynamic> _sensorDocData(String id) {
    return {
      'id': id,
      'site_id': _selectedSiteId,
      'site_name': _selectedSiteName,
      'place': _placeController.text.trim(),
      'purpose': _purposeController.text.trim(),
      'connection_profile': {
        'protocol': _protocol,
        'endpoint': _endpointController.text.trim(),
        'topic': _topicController.text.trim(),
        'ble_service_uuid': _bleServiceController.text.trim(),
        'zigbee_ieee': _zigbeeIeeeController.text.trim(),
        'status': 'pending',
        'updated_at': FieldValue.serverTimestamp(),
      },
      'schema': _parsedSchema,
      'created_at': FieldValue.serverTimestamp(),
    };
  }

  /// Next free ID after [id]: bumps a trailing _NNN suffix (_001 -> _002),
  /// or appends _002. Returns null if 100 candidates are all taken.
  Future<String?> _nextFreeId(String id) async {
    final match = RegExp(r'^(.*_)(\d+)$').firstMatch(id);
    final prefix = match?.group(1) ?? '${id}_';
    var n = match != null ? int.parse(match.group(2)!) + 1 : 2;
    final sensors = FirebaseFirestore.instance.collection('sensors');
    for (var i = 0; i < 100; i++, n++) {
      final candidate = '$prefix${n.toString().padLeft(3, '0')}';
      final snap = await sensors.doc(candidate).get();
      if (!snap.exists) return candidate;
    }
    return null;
  }

  Future<void> _save() async {
    var id = _idController.text.trim();
    if (_parsedSchema == null) {
      _showMessage('請先完成 AI 解析，取得裝置欄位結構');
      return;
    }
    if (id.isEmpty) {
      _showMessage('請填寫裝置 ID');
      return;
    }
    if (!_idPattern.hasMatch(id)) {
      _showMessage('裝置 ID 格式不正確：僅可用英數字、底線與連字號，不可含空白或 /');
      return;
    }

    try {
      final sensors = FirebaseFirestore.instance.collection('sensors');
      // Never silently overwrite an existing device: the auto ID
      // {type_id}_001 collides for a second device of the same model.
      final existing = await sensors.doc(id).get();
      if (!mounted) return;
      if (existing.exists) {
        final suggested = await _nextFreeId(id);
        if (!mounted) return;
        if (suggested == null) {
          _showMessage('裝置 ID「$id」已存在，且找不到可用編號，請手動換一個 ID');
          return;
        }
        final useSuggested = await showDialog<bool>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: const Text('裝置 ID 已存在'),
            content: Text(
              '「$id」已有裝置紀錄，繼續儲存會覆寫它。\n'
              '改用「$suggested」儲存這台新裝置？',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext, false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(dialogContext, true),
                child: Text('改用 $suggested'),
              ),
            ],
          ),
        );
        if (!mounted) return;
        if (useSuggested != true) {
          _showMessage('已取消儲存，未覆寫既有裝置「$id」');
          return;
        }
        id = suggested;
        _idController.text = suggested;
      }

      await sensors.doc(id).set(_sensorDocData(id));

      if (!mounted) return;
      _showMessage('裝置已新增！');
      Navigator.pop(context);
    } catch (e) {
      _showMessage('儲存錯誤: $e');
    }
  }

  IconData _guideIcon(String icon) {
    switch (icon) {
      case 'hardware': return Icons.developer_board;
      case 'wiring': return Icons.cable;
      case 'software': return Icons.terminal;
      case 'test': return Icons.science;
      case 'cloud': return Icons.cloud;
      default: return Icons.build;
    }
  }

  /// 根據感測器數量和 protocol 自動產生接線圖
  Widget _buildWiringDiagram(String protocol, int sensorCount) {
    return Container(
      height: 200,
      width: double.infinity,
      decoration: BoxDecoration(
        color: Colors.grey.shade50,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: Colors.grey.shade300),
      ),
      child: CustomPaint(
        painter: _WiringDiagramPainter(protocol: protocol, sensorCount: sensorCount),
      ),
    );
  }

  Color _difficultyColor(String difficulty) {
    switch (difficulty) {
      case '簡單': return Colors.green;
      case '困難': return Colors.red;
      default: return Colors.orange;
    }
  }

  Future<void> _showHardwareGuide() async {
    if (_parsedSchema == null) return;
    setState(() => _isGeneratingGuide = true);

    try {
      final guide = await _geminiService.generateHardwareGuide(
        sensorDescription: _manualController.text,
        protocol: _protocol,
        schema: _parsedSchema,
      );

      if (!mounted) return;
      setState(() => _isGeneratingGuide = false);

      final title = guide['title'] as String? ?? '硬體安裝指南';
      final difficulty = guide['difficulty'] as String? ?? '中等';
      final estimatedTime = guide['estimated_time'] as String? ?? '';
      final sections = guide['sections'] as List<dynamic>? ?? [];
      final tips = guide['tips'] as List<dynamic>? ?? [];

      showDialog(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(title),
          content: SizedBox(
            width: double.maxFinite,
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      Chip(
                        label: Text(difficulty),
                        backgroundColor: _difficultyColor(difficulty).withValues(alpha: 0.15),
                        labelStyle: TextStyle(color: _difficultyColor(difficulty), fontWeight: FontWeight.bold),
                      ),
                      const SizedBox(width: 8),
                      if (estimatedTime.isNotEmpty)
                        Chip(
                          label: Text(estimatedTime),
                          backgroundColor: Colors.grey.withValues(alpha: 0.1),
                        ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  ...sections.map((section) {
                    final icon = section['icon'] as String? ?? 'build';
                    final sectionTitle = section['title'] as String? ?? '';
                    final items = section['items'] as List<dynamic>? ?? [];
                    return Card(
                      margin: const EdgeInsets.only(bottom: 8),
                      child: Padding(
                        padding: const EdgeInsets.all(12),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Icon(_guideIcon(icon), size: 20, color: Theme.of(context).colorScheme.primary),
                                const SizedBox(width: 8),
                                Text(sectionTitle, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 15)),
                              ],
                            ),
                            const SizedBox(height: 8),
                            if (sectionTitle == '接線方式') ...[
                              _buildWiringDiagram(_protocol, 1),
                              const SizedBox(height: 4),
                              const Text(
                                '示意圖（非實際腳位）：實際 GPIO 與供電電壓請以下方文字步驟'
                                '及感測器規格為準。例如 I2C 感測器（如 BME280）通常為 '
                                '3.3V、SDA=GPIO2、SCL=GPIO3，勿依圖假設 5V。',
                                style: TextStyle(
                                  fontSize: 11,
                                  color: Colors.redAccent,
                                ),
                              ),
                              const SizedBox(height: 8),
                            ],
                            ...items.map((item) => Padding(
                              padding: const EdgeInsets.only(left: 4, bottom: 4),
                              child: Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  const Text('• ', style: TextStyle(fontSize: 14)),
                                  Expanded(child: Text(item.toString(), style: const TextStyle(fontSize: 14))),
                                ],
                              ),
                            )),
                          ],
                        ),
                      ),
                    );
                  }),
                  if (tips.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: Colors.amber.withValues(alpha: 0.1),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: Colors.amber.withValues(alpha: 0.3)),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Row(
                            children: [
                              Icon(Icons.lightbulb_outline, size: 18, color: Colors.amber),
                              SizedBox(width: 6),
                              Text('注意事項', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14)),
                            ],
                          ),
                          const SizedBox(height: 6),
                          ...tips.map((tip) => Padding(
                            padding: const EdgeInsets.only(bottom: 2),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Text('• ', style: TextStyle(fontSize: 13)),
                                Expanded(child: Text(tip.toString(), style: const TextStyle(fontSize: 13))),
                              ],
                            ),
                          )),
                        ],
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('關閉'),
            ),
          ],
        ),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _isGeneratingGuide = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('產生失敗：$e')),
      );
    }
  }

  Future<void> _scanNetwork() async {
    setState(() => _isScanning = true);
    try {
      final devices = await _deployService.scan();
      if (!mounted) return;
      setState(() {
        _discoveredDevices = devices;
        _isScanning = false;
      });
      if (devices.isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('未找到樹莓派，請確認已開機並連網')),
        );
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('找到 ${devices.length} 個裝置')),
        );
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _isScanning = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('掃描失敗：$e')),
      );
    }
  }

  Future<void> _inspectHardware() async {
    setState(() => _isInspectingHardware = true);
    try {
      final res = await _deployService.inspectHardware(
        host: _selectedDevice?.ip,
      );
      if (!mounted) return;
      setState(() {
        _hardwareResult = res;
        _isInspectingHardware = false;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('硬體檢測完成：${res.sensors.length} 個感測器運行中')),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _isInspectingHardware = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('硬體檢測失敗：$e')),
      );
    }
  }

  Future<void> _deployToPi() async {
    if (_parsedSchema == null) {
      _showMessage('請先完成 AI 解析，取得裝置欄位結構');
      return;
    }
    final deviceId = _idController.text.trim();
    if (deviceId.isEmpty || !_idPattern.hasMatch(deviceId)) {
      _showMessage('裝置 ID 格式不正確：僅可用英數字、底線與連字號，不可含空白或 /');
      return;
    }
    if (_selectedDevice == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('請先掃描並選擇樹莓派')),
      );
      return;
    }
    setState(() => _isDeploying = true);

    try {
      final result = await _deployService.deploy(
        deviceId: deviceId,
        sensorDescription: _manualController.text,
        protocol: _protocol,
        schema: _parsedSchema!,
        piHost: _selectedDevice!.ip,
        piPort: _selectedDevice!.port,
        piUser: 'pi',
        piSshKey: '',  // auto-discovered
        firebaseConfig: const {},  // auto-loaded by deploy service
      );

      if (!mounted) return;
      setState(() => _isDeploying = false);

      // A successful deploy used to leave no Firestore sensor record unless
      // the user also pressed 確認新增. Create it now if absent; never
      // overwrite an existing record.
      var saveNote = '';
      if (result.success) {
        try {
          final docRef =
              FirebaseFirestore.instance.collection('sensors').doc(deviceId);
          final existing = await docRef.get();
          if (existing.exists) {
            saveNote = '裝置紀錄「$deviceId」已存在，未覆寫。';
          } else {
            await docRef.set(_sensorDocData(deviceId));
            saveNote = '裝置紀錄已儲存（ID：$deviceId）。';
          }
        } catch (e) {
          saveNote = '部署成功，但裝置紀錄儲存失敗：$e，請按「確認新增」手動儲存。';
        }
        if (!mounted) return;
      }

      showDialog(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(result.success ? '部署成功' : '部署失敗'),
          content: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(result.message),
                if (saveNote.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Text(saveNote),
                ],
                if (result.logs.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  const Text('部署日誌：', style: TextStyle(fontWeight: FontWeight.bold)),
                  const SizedBox(height: 4),
                  ...result.logs.map((log) => Text(
                        log,
                        style: const TextStyle(fontFamily: 'monospace', fontSize: 11),
                      )),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('關閉'),
            ),
          ],
        ),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _isDeploying = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('部署失敗：$e')),
      );
    }
  }

  Future<void> _researchSensor() async {
    final model = _manualController.text.trim();
    if (model.isEmpty) {
      _showMessage('請先填寫感測器型號，再進行研究');
      return;
    }
    // No silent default site: researching against site '1' deployed the
    // driver to whichever site that happened to be.
    final siteId = _selectedSiteId;
    if (siteId == null || siteId.isEmpty) {
      _showMessage('請先選擇所屬場域，再進行研究（不會預設場域）');
      return;
    }
    setState(() => _isResearching = true);

    try {
      final result = await _deployService.research(
        model: model,
        siteId: siteId,
      );

      if (!mounted) return;
      setState(() => _isResearching = false);

      showDialog(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(
            result.verified
                ? '研究完成：驅動已通過 Pi 自測'
                : '研究完成：${result.mode} 模式',
          ),
          content: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(result.message),
                if (result.fieldKeys.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Text(
                    '欄位：${result.fieldKeys.join(', ')}',
                    style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
                  ),
                ],
                if (result.sources.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  const Text('資料來源：', style: TextStyle(fontWeight: FontWeight.bold)),
                  ...result.sources.map(
                    (s) => Text('• $s', style: const TextStyle(fontSize: 12)),
                  ),
                ],
                if (result.logsTail.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  const Text('日誌：', style: TextStyle(fontWeight: FontWeight.bold)),
                  const SizedBox(height: 4),
                  Text(
                    result.logsTail,
                    style: const TextStyle(fontFamily: 'monospace', fontSize: 10),
                  ),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('關閉'),
            ),
          ],
        ),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _isResearching = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('研究失敗：$e')),
      );
    }
  }

  void _loadEmulatorTemplate() {
    _manualController.text =
        "SCV Emulator V1：包含廚房水槽、淋浴、浴缸與馬桶感測器，單位為 mL/s。";
    _placeController.text = "示範房間";
    _purposeController.text = "模擬測試";
    _protocol = 'emulator';
    _topicController.text = 'readings/stream';
  }

  @override
  void dispose() {
    _manualController.dispose();
    _idController.dispose();
    _placeController.dispose();
    _purposeController.dispose();
    _endpointController.dispose();
    _topicController.dispose();
    _bleServiceController.dispose();
    _zigbeeIeeeController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text("新增裝置（AI 引導）")),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Column(
          children: [
            Card(
              color: Theme.of(
                context,
              ).colorScheme.surfaceContainerHighest.withValues(alpha: 0.45),
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      "步驟 1: 裝置規格 (貼上說明書)",
                      style: TextStyle(fontWeight: FontWeight.bold),
                    ),
                    TextField(controller: _manualController, maxLines: 3),
                    const SizedBox(height: 10),
                    Row(
                      children: [
                        ElevatedButton.icon(
                          onPressed: _isAnalyzing ? null : _analyze,
                          icon: _isAnalyzing
                              ? const SizedBox(
                                  width: 16,
                                  height: 16,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                              : const Icon(Icons.auto_awesome),
                          label: const Text("AI 解析"),
                        ),
                        const Spacer(),
                        TextButton(
                          onPressed: _loadEmulatorTemplate,
                          child: const Text("載入模擬器範本"),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
            if (_schemaJson != null) ...[
              const SizedBox(height: 10),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: Theme.of(context).dividerColor),
                ),
                child: Text(
                  _schemaJson!,
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 10),
                ),
              ),
            ],
            const SizedBox(height: 20),
            StreamBuilder<QuerySnapshot>(
              // No orderBy('created_at'): Firestore silently excludes docs
              // missing that field, which emptied this dropdown for sites
              // created without it. Sort client-side instead.
              stream: FirebaseFirestore.instance
                  .collection('sites')
                  .snapshots(),
              builder: (context, snapshot) {
                final docs = [...(snapshot.data?.docs ?? [])];
                docs.sort((a, b) {
                  int createdMillis(QueryDocumentSnapshot doc) {
                    final v =
                        (doc.data() as Map<String, dynamic>)['created_at'];
                    return v is Timestamp ? v.millisecondsSinceEpoch : -1;
                  }

                  final byCreated = createdMillis(b).compareTo(
                    createdMillis(a),
                  );
                  if (byCreated != 0) return byCreated;
                  final aName =
                      (a.data() as Map<String, dynamic>)['name']
                          ?.toString() ??
                      '';
                  final bName =
                      (b.data() as Map<String, dynamic>)['name']
                          ?.toString() ??
                      '';
                  return aName.compareTo(bName);
                });
                final items = docs.map((doc) {
                  final data = doc.data() as Map<String, dynamic>;
                  return DropdownMenuItem<String>(
                    value: data['id']?.toString(),
                    child: Text(
                      '${data['name'] ?? data['id']} (${data['id'] ?? '-'})',
                    ),
                  );
                }).toList();

                final validValue =
                    items.any((item) => item.value == _selectedSiteId)
                    ? _selectedSiteId
                    : null;

                return DropdownButtonFormField<String>(
                  key: ValueKey(validValue),
                  initialValue: validValue,
                  items: items,
                  onChanged: (value) {
                    Map<String, dynamic>? selectedData;
                    for (final d in docs) {
                      final data = d.data() as Map<String, dynamic>;
                      if (data['id']?.toString() == value) {
                        selectedData = data;
                        break;
                      }
                    }
                    setState(() {
                      _selectedSiteId = value;
                      if (value == null || selectedData == null) {
                        _selectedSiteName = null;
                      } else {
                        _selectedSiteName = selectedData['name']?.toString();
                      }
                    });
                  },
                  decoration: const InputDecoration(
                    labelText: '所屬場域（研究前必選）',
                    border: OutlineInputBorder(),
                  ),
                );
              },
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _idController,
              onChanged: (_) => _idManuallyEdited = true,
              decoration: const InputDecoration(
                labelText: "裝置 ID (配對碼)",
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _placeController,
              decoration: const InputDecoration(
                labelText: "安裝位置",
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _purposeController,
              decoration: const InputDecoration(
                labelText: "用途",
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 16),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      '感測器通訊協定',
                      style: TextStyle(fontWeight: FontWeight.bold),
                    ),
                    const SizedBox(height: 10),
                    DropdownButtonFormField<String>(
                      initialValue: _protocol,
                      items: const [
                        DropdownMenuItem(
                          value: 'emulator',
                          child: Text('模擬器'),
                        ),
                        DropdownMenuItem(value: 'ip', child: Text('IP/HTTP')),
                        DropdownMenuItem(value: 'mqtt', child: Text('MQTT')),
                        DropdownMenuItem(
                          value: 'ble',
                          child: Text('Bluetooth LE'),
                        ),
                        DropdownMenuItem(
                          value: 'zigbee',
                          child: Text('Zigbee'),
                        ),
                      ],
                      onChanged: (v) {
                        if (v == null) return;
                        setState(() => _protocol = v);
                      },
                      decoration: const InputDecoration(
                        labelText: '通訊協定',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 10),
                    if (_protocol == 'ip' || _protocol == 'mqtt')
                      TextField(
                        controller: _endpointController,
                        decoration: const InputDecoration(
                          labelText: '端點 / Broker',
                          border: OutlineInputBorder(),
                        ),
                      ),
                    if (_protocol == 'ip' || _protocol == 'mqtt')
                      const SizedBox(height: 10),
                    if (_protocol == 'mqtt')
                      TextField(
                        controller: _topicController,
                        decoration: const InputDecoration(
                          labelText: '主題（Topic）',
                          border: OutlineInputBorder(),
                        ),
                      ),
                    if (_protocol == 'ble') ...[
                      TextField(
                        controller: _bleServiceController,
                        decoration: const InputDecoration(
                          labelText: 'BLE 服務 UUID',
                          border: OutlineInputBorder(),
                        ),
                      ),
                    ],
                    if (_protocol == 'zigbee') ...[
                      TextField(
                        controller: _zigbeeIeeeController,
                        decoration: const InputDecoration(
                          labelText: 'Zigbee IEEE 位址',
                          border: OutlineInputBorder(),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            const SizedBox(height: 16),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      '樹莓派 SSH 自動部署',
                      style: TextStyle(fontWeight: FontWeight.bold),
                    ),
                    const SizedBox(height: 10),
                    SizedBox(
                      width: double.infinity,
                      child: ElevatedButton.icon(
                        onPressed: _isScanning ? null : _scanNetwork,
                        icon: _isScanning
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(strokeWidth: 2),
                              )
                            : const Icon(Icons.wifi_find),
                        label: Text(_isScanning ? '掃描中...' : '掃描區域網路'),
                      ),
                    ),
                    if (_discoveredDevices.isNotEmpty) ...[
                      const SizedBox(height: 10),
                      ..._discoveredDevices.map((device) {
                        final isSelected = _selectedDevice?.ip == device.ip;
                        return ListTile(
                          dense: true,
                          leading: Icon(
                            Icons.developer_board,
                            color: isSelected ? Colors.green : Colors.grey,
                          ),
                          title: Text(device.name),
                          subtitle: Text(
                            device.mac != null
                                ? '${device.mac}  ·  ${device.ip}:${device.port}'
                                : '${device.ip}:${device.port}',
                          ),
                          trailing: isSelected
                              ? const Icon(Icons.check_circle, color: Colors.green)
                              : null,
                          selected: isSelected,
                          onTap: () {
                            setState(() {
                              _selectedDevice = device;
                              _endpointController.text = device.ip;
                            });
                          },
                        );
                      }),
                    ],
                    const SizedBox(height: 8),
                    SizedBox(
                      width: double.infinity,
                      child: OutlinedButton.icon(
                        onPressed: _isInspectingHardware ? null : _inspectHardware,
                        icon: _isInspectingHardware
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(strokeWidth: 2),
                              )
                            : const Icon(Icons.memory),
                        label: Text(_isInspectingHardware ? '檢查中...' : '檢查硬體安裝情形（GPIO / USB / 感測器）'),
                      ),
                    ),
                    if (_hardwareResult != null) ...[
                      const SizedBox(height: 10),
                      Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: Theme.of(context).colorScheme.surfaceContainerHighest.withValues(alpha: 0.4),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(color: Colors.blueGrey.shade200),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                const Icon(Icons.check_circle, color: Colors.green, size: 16),
                                const SizedBox(width: 6),
                                Text(
                                  'Pi 主機: ${_hardwareResult!.host}',
                                  style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
                                ),
                              ],
                            ),
                            const Divider(height: 16),
                            const Text('📟 運行中感測器：', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12)),
                            const SizedBox(height: 4),
                            if (_hardwareResult!.sensors.isEmpty)
                              const Text('  無運行中感測器行程', style: TextStyle(fontSize: 11, color: Colors.grey))
                            else
                              ..._hardwareResult!.sensors.map((s) => Text('  • $s', style: const TextStyle(fontSize: 11, fontFamily: 'monospace'))),
                            const SizedBox(height: 8),
                            const Text('⚡ I2C 匯流排裝置:', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12)),
                            const SizedBox(height: 4),
                            if (_hardwareResult!.i2c.isEmpty)
                              const Text('  未偵測到 I2C 設備', style: TextStyle(fontSize: 11, color: Colors.grey))
                            else
                              ..._hardwareResult!.i2c.map((i) => Text('  • $i', style: const TextStyle(fontSize: 11, fontFamily: 'monospace'))),
                            const SizedBox(height: 8),
                            const Text('🔌 USB 介面裝置:', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12)),
                            const SizedBox(height: 4),
                            if (_hardwareResult!.usb.isEmpty)
                              const Text('  無 USB 設備', style: TextStyle(fontSize: 11, color: Colors.grey))
                            else
                              ..._hardwareResult!.usb.map((u) => Text('  • $u', style: const TextStyle(fontSize: 11, fontFamily: 'monospace'))),
                            const SizedBox(height: 8),
                            const Text('📌 GPIO 腳位佔用現況:', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12)),
                            const SizedBox(height: 4),
                            Wrap(
                              spacing: 6,
                              runSpacing: 4,
                              children: _hardwareResult!.gpio.map((g) => Container(
                                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                decoration: BoxDecoration(
                                  color: Colors.blueGrey.shade100,
                                  borderRadius: BorderRadius.circular(4),
                                ),
                                child: Text(g, style: const TextStyle(fontSize: 10, fontFamily: 'monospace')),
                              )).toList(),
                            ),
                          ],
                        ),
                      ),
                    ],
                    const SizedBox(height: 10),
                    // No SSH user / password fields. The deploy service holds a
                    // per-site key and connects as the fixed `pi` user; asking
                    // the operator for credentials here produced a value that
                    // was written to Firestore but never read by the deploy
                    // path (which auto-discovers the key on the server).
                    Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: Colors.blue.shade50,
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: Colors.blue.shade100),
                      ),
                      child: Row(
                        children: [
                          Icon(
                            Icons.vpn_key_outlined,
                            size: 18,
                            color: Colors.blue.shade700,
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  '不需要帳密',
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w600,
                                    color: Colors.blue.shade900,
                                  ),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  '金鑰由伺服器持有，自動以 pi 帳號連線',
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: Colors.blue.shade800,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 20),
            SizedBox(
              width: double.infinity,
              child: ElevatedButton.icon(
                onPressed: (_parsedSchema == null || _isGeneratingGuide) ? null : _showHardwareGuide,
                style: ElevatedButton.styleFrom(
                  padding: const EdgeInsets.all(16),
                  backgroundColor: Colors.green,
                  foregroundColor: Colors.white,
                ),
                icon: _isGeneratingGuide
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.white,
                        ),
                      )
                    : const Icon(Icons.build),
                label: Text(_isGeneratingGuide ? '產生中...' : '產生硬體指南'),
              ),
            ),
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              child: ElevatedButton.icon(
                onPressed: (_parsedSchema == null || _isDeploying) ? null : _deployToPi,
                style: ElevatedButton.styleFrom(
                  padding: const EdgeInsets.all(16),
                  backgroundColor: Colors.deepPurple,
                  foregroundColor: Colors.white,
                ),
                icon: _isDeploying
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.white,
                        ),
                      )
                    : const Icon(Icons.cloud_upload),
                label: Text(_isDeploying ? '部署中...' : 'SSH 自動部署到樹莓派'),
              ),
            ),
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              child: ElevatedButton.icon(
                onPressed: _isResearching ? null : _researchSensor,
                style: ElevatedButton.styleFrom(
                  padding: const EdgeInsets.all(16),
                  backgroundColor: Colors.teal,
                  foregroundColor: Colors.white,
                ),
                icon: _isResearching
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.white,
                        ),
                      )
                    : const Icon(Icons.science),
                label: Text(
                    _isResearching ? '研究中 (約2-4分鐘) ...' : '研究感測器並自動部署驅動到 Pi'),
              ),
            ),
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              child: ElevatedButton(
                onPressed: _parsedSchema == null ? null : _save,
                style: ElevatedButton.styleFrom(
                  padding: const EdgeInsets.all(16),
                ),
                child: const Text("確認新增"),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 自動 render 樹莓派接線圖
class _WiringDiagramPainter extends CustomPainter {
  final String protocol;
  final int sensorCount;

  _WiringDiagramPainter({required this.protocol, required this.sensorCount});

  @override
  void paint(Canvas canvas, Size size) {
    final piPaint = Paint()
      ..color = const Color(0xFF2E7D32)
      ..style = PaintingStyle.fill;
    final pinPaint = Paint()
      ..color = const Color(0xFF424242)
      ..style = PaintingStyle.fill;
    final wireRed = Paint()
      ..color = Colors.red
      ..strokeWidth = 2
      ..style = PaintingStyle.stroke;
    final wireBlack = Paint()
      ..color = Colors.black
      ..strokeWidth = 2
      ..style = PaintingStyle.stroke;
    final wireYellow = Paint()
      ..color = Colors.amber.shade700
      ..strokeWidth = 2
      ..style = PaintingStyle.stroke;
    final sensorPaint = Paint()
      ..color = const Color(0xFF1565C0)
      ..style = PaintingStyle.fill;
    final textStyle = const TextStyle(color: Colors.black87, fontSize: 10);

    // 樹莓派方塊（左側）
    final piRect = Rect.fromLTWH(20, 40, 80, 120);
    canvas.drawRRect(
      RRect.fromRectAndRadius(piRect, const Radius.circular(8)),
      piPaint,
    );
    _drawText(canvas, '樹莓派', Offset(piRect.center.dx - 18, piRect.center.dy - 6), textStyle);
    _drawText(canvas, 'GPIO', Offset(piRect.center.dx - 14, piRect.center.dy + 8), textStyle);

    // 示意接點（右側邊緣）：刻意不標 GPIO 編號，避免與文字步驟矛盾
    // （舊版固定畫 GPIO17/27… 與 5V，與 BME280 的 GPIO2/3、3.3V 不符）。
    final pinStartY = 55.0;
    final pinSpacing = 14.0;
    const pinLabels = ['VCC', 'GND', '訊號/匯流排'];
    for (int i = 0; i < pinLabels.length; i++) {
      final y = pinStartY + i * pinSpacing;
      canvas.drawCircle(Offset(piRect.right - 4, y), 3, pinPaint);
      _drawText(canvas, pinLabels[i], Offset(piRect.right + 4, y - 5), textStyle);
    }

    // 感測器方塊（右側）
    final sensorWidth = 70.0;
    final sensorHeight = 28.0;
    final sensorSpacing = 8.0;
    final totalSensorHeight = sensorCount * sensorHeight + (sensorCount - 1) * sensorSpacing;
    final sensorStartY = (size.height - totalSensorHeight) / 2;

    for (int i = 0; i < sensorCount; i++) {
      final sy = sensorStartY + i * (sensorHeight + sensorSpacing);
      final sensorRect = Rect.fromLTWH(size.width - sensorWidth - 20, sy, sensorWidth, sensorHeight);
      canvas.drawRRect(
        RRect.fromRectAndRadius(sensorRect, const Radius.circular(6)),
        sensorPaint,
      );
      _drawText(canvas, '感測器模組', Offset(sensorRect.center.dx - 24, sensorRect.center.dy - 5), textStyle);

      // 每條感測器三條線：紅（VCC）、黑（GND）、黃（Signal）
      final pinY = pinStartY + 2 * pinSpacing; // 訊號/匯流排 row
      final sensorLeft = sensorRect.left;
      final sensorY = sensorRect.center.dy;

      // 紅線：VCC（電壓依規格，勿假設 5V）
      canvas.drawLine(Offset(piRect.right - 4, pinStartY), Offset(sensorLeft, sensorY - 6), wireRed);
      // 黑線：GND
      canvas.drawLine(Offset(piRect.right - 4, pinStartY + pinSpacing), Offset(sensorLeft, sensorY), wireBlack);
      // 黃線：Signal
      canvas.drawLine(Offset(piRect.right - 4, pinY), Offset(sensorLeft, sensorY + 6), wireYellow);
    }

    // 圖例
    final legendY = size.height - 24;
    _drawLegend(canvas, 20, legendY, 'VCC（依規格）', Colors.red);
    _drawLegend(canvas, 110, legendY, 'GND', Colors.black);
    _drawLegend(canvas, 160, legendY, '訊號', Colors.amber.shade700);
  }

  void _drawText(Canvas canvas, String text, Offset offset, TextStyle style) {
    final tp = TextPainter(
      text: TextSpan(text: text, style: style),
      textDirection: TextDirection.ltr,
    )..layout();
    tp.paint(canvas, offset);
  }

  void _drawLegend(Canvas canvas, double x, double y, String label, Color color) {
    canvas.drawLine(Offset(x, y + 4), Offset(x + 16, y + 4), Paint()..color = color..strokeWidth = 2);
    _drawText(canvas, label, Offset(x + 20, y), const TextStyle(fontSize: 10, color: Colors.black54));
  }

  @override
  bool shouldRepaint(covariant _WiringDiagramPainter oldDelegate) =>
      protocol != oldDelegate.protocol || sensorCount != oldDelegate.sensorCount;
}
