import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import 'deploy_service.dart';

/// Shows the Fritzing hardware installation diagram for one site.
///
/// Generated server-side (Fritzing + LLM live in the middle service), so this
/// page only renders what it gets back: the PNG, the wiring table and any
/// electrical warnings.
class HardwareDiagramPage extends StatefulWidget {
  final String siteId;
  final String siteName;
  final List<Map<String, dynamic>> sensors;
  final DeployService deployService;

  const HardwareDiagramPage({
    super.key,
    required this.siteId,
    required this.siteName,
    required this.sensors,
    required this.deployService,
  });

  @override
  State<HardwareDiagramPage> createState() => _HardwareDiagramPageState();
}

class _HardwareDiagramPageState extends State<HardwareDiagramPage> {
  HardwareDiagram? _diagram;
  bool _loading = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _generate();
  }

  Future<void> _generate() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final d = await widget.deployService
          .generateHardwareDiagram(
            siteId: widget.siteId,
            siteName: widget.siteName,
            sensors: widget.sensors,
          )
          .timeout(const Duration(seconds: 90));
      if (!mounted) return;
      setState(() {
        _diagram = d;
        _loading = false;
      });
    } on TimeoutException {
      if (!mounted) return;
      setState(() {
        _error = '接線圖生成逾時（90 秒），請確認部署服務後重試';
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _loading = false;
      });
    }
  }

  // I2C sensors that must run at 3.3V; a wiring row putting one on 5V is a
  // backend generation error that can damage the part.
  static const List<String> _known33vSensors = [
    'BME280', 'BMP280', 'BME680', 'BH1750', 'SHT31', 'SHT30', 'MPU6050',
    'TSL2561', 'VEML7700',
  ];

  /// Cross-checks the backend diagram against what this page was asked to
  /// draw. The PNG is generated server-side and has been seen to contradict
  /// the wiring table / guide text (generic pins, 5V legend for a 3.3V
  /// BME280), so surface conflicts instead of presenting the image as fact.
  List<String> _mismatchWarnings(HardwareDiagram d) {
    final warnings = <String>[];
    if (d.wiringTable.isEmpty) {
      warnings.add('後端未回傳接線對照表，只有示意圖，請勿僅依圖接線。');
    }
    for (final r in d.wiringTable) {
      final rowText = '${r.sensor} ${r.sensorPin} ${r.piPin} ${r.function}'
          .toUpperCase();
      final is33v = _known33vSensors.any((m) => rowText.contains(m));
      if (is33v && rowText.contains('5V')) {
        warnings.add(
          '接線表將 ${r.sensor} 接到 5V，但此感測器應為 3.3V，通電前請勿照此接線。',
        );
      }
    }
    // Sensors requested vs sensors in the table: no overlap at all means
    // the diagram is probably for different hardware.
    final requested = widget.sensors
        .map((m) => (m['name'] ?? m['type_id'] ?? m['model'] ?? m['id'])
            ?.toString()
            .toUpperCase())
        .whereType<String>()
        .where((v) => v.isNotEmpty)
        .toList();
    if (requested.isNotEmpty && d.wiringTable.isNotEmpty) {
      final tableText = d.wiringTable
          .map((r) => r.sensor.toUpperCase())
          .join(' ');
      final anyMatch = requested.any(
        (name) => tableText.contains(name) || name.contains(tableText),
      );
      if (!anyMatch) {
        warnings.add('接線表中的感測器與本場域裝置不符，圖可能為通用示意，請以裝置規格為準。');
      }
    }
    return warnings;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text('${widget.siteName} 硬體安裝圖'),
        actions: [
          IconButton(
            onPressed: _loading ? null : _generate,
            icon: const Icon(Icons.refresh),
            tooltip: '重新生成',
          ),
        ],
      ),
      body: _buildBody(),
    );
  }

  Widget _buildBody() {
    if (_loading) {
      return const Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            CircularProgressIndicator(),
            SizedBox(height: 16),
            Text('Fritzing 正在繪製接線圖…'),
            SizedBox(height: 4),
            Text(
              '約需 5–15 秒',
              style: TextStyle(fontSize: 12, color: Colors.black54),
            ),
          ],
        ),
      );
    }

    if (_error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const Icon(Icons.error_outline, size: 48, color: Colors.red),
              const SizedBox(height: 12),
              Text(_error!, textAlign: TextAlign.center),
              const SizedBox(height: 16),
              FilledButton.icon(
                onPressed: _generate,
                icon: const Icon(Icons.refresh),
                label: const Text('重試'),
              ),
            ],
          ),
        ),
      );
    }

    final d = _diagram;
    if (d == null) return const SizedBox.shrink();

    final mismatchWarnings = _mismatchWarnings(d);

    return ListView(
      padding: const EdgeInsets.all(12),
      children: [
        // The PNG is server-generated and can contradict the table below;
        // label it as a schematic up front, not as wiring instructions.
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: Colors.amber.shade50,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: Colors.amber.shade300),
          ),
          child: const Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(Icons.warning_amber, size: 16, color: Colors.amber),
              SizedBox(width: 8),
              Expanded(
                child: Text(
                  '下圖為示意圖。若圖與下方接線對照表或感測器規格不一致，'
                  '以接線對照表與規格為準；通電前請確認供電電壓'
                  '（如 BME280 等 I2C 感測器為 3.3V、SDA=GPIO2、SCL=GPIO3，勿接 5V）。',
                  style: TextStyle(fontSize: 12),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        for (final w in mismatchWarnings)
          Card(
            margin: const EdgeInsets.only(bottom: 8),
            color: Colors.red.shade50,
            child: ListTile(
              leading: const Icon(Icons.error_outline, color: Colors.red),
              title: Text(w, style: const TextStyle(fontSize: 13)),
              dense: true,
            ),
          ),
        if (mismatchWarnings.isNotEmpty) const SizedBox(height: 4),

        // Fritzing breadboard render
        Card(
          clipBehavior: Clip.antiAlias,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Container(
                color: Colors.white,
                padding: const EdgeInsets.all(8),
                child: Image.memory(
                  Uint8List.fromList(d.pngBytes),
                  fit: BoxFit.contain,
                  errorBuilder: (context, error, stack) => const Padding(
                    padding: EdgeInsets.all(24),
                    child: Text('接線圖載入失敗'),
                  ),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                color: Theme.of(context).colorScheme.surfaceContainerHighest,
                child: Row(
                  children: [
                    const Icon(Icons.account_tree, size: 14),
                    const SizedBox(width: 6),
                    Text(
                      'Fritzing 麵包板示意圖 · 執行編號 ${d.runId}',
                      style: const TextStyle(fontSize: 11),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),

        // Electrical warnings first -- these are the ones that prevent damage
        if (d.warnings.isNotEmpty) ...[
          for (final w in d.warnings)
            Card(
              margin: const EdgeInsets.only(bottom: 8),
              child: ListTile(
                leading: const Icon(Icons.warning_amber, color: Colors.amber),
                title: Text(w, style: const TextStyle(fontSize: 13)),
                dense: true,
              ),
            ),
          const SizedBox(height: 4),
        ],

        // Wiring table
        Card(
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Icon(Icons.table_rows, size: 18),
                    const SizedBox(width: 8),
                    Text(
                      '接線對照表（${d.wiringTable.length} 條）',
                      style: const TextStyle(fontWeight: FontWeight.bold),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                if (d.wiringTable.isEmpty)
                  const Text(
                    '（無接線資料，請依感測器規格接線，勿僅依上方示意圖）',
                    style: TextStyle(fontSize: 13, color: Colors.redAccent),
                  ),
                for (final r in d.wiringTable)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Row(
                      children: [
                        Expanded(
                          flex: 3,
                          child: Text(
                            r.sensor,
                            style: const TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        Expanded(
                          flex: 2,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                r.sensorPin,
                                style: const TextStyle(fontSize: 13),
                              ),
                              if (r.function.isNotEmpty)
                                Text(
                                  r.function,
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: Colors.grey.shade700,
                                  ),
                                ),
                            ],
                          ),
                        ),
                        Expanded(
                          flex: 1,
                          child: Icon(
                            Icons.arrow_right_alt,
                            size: 14,
                            color: Colors.grey.shade600,
                          ),
                        ),
                        Expanded(
                          flex: 2,
                          child: Text(
                            r.piPin,
                            style: const TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                              color: Color(0xFF1565C0),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 12),

        // Scope note: software install + cloud deploy happen over SSH, not here
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: Colors.blue.shade50,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: Colors.blue.shade100),
          ),
          child: const Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(Icons.info_outline, size: 16, color: Colors.blue),
              SizedBox(width: 8),
              Expanded(
                child: Text(
                  '本頁只說明硬體接線。驅動程式安裝與雲端連線已由「SSH 自動部署」完成，'
                  '不需手動操作。',
                  style: TextStyle(fontSize: 12),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
