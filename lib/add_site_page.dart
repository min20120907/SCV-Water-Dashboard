import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/material.dart';

import 'gemini_service.dart';

class AddSitePage extends StatefulWidget {
  final String? initialName;
  final String? initialDescription;
  final String? initialPrompt;

  const AddSitePage({
    super.key,
    this.initialName,
    this.initialDescription,
    this.initialPrompt,
  });

  @override
  State<AddSitePage> createState() => _AddSitePageState();
}

class _AddSitePageState extends State<AddSitePage> {
  final _gemini = GeminiService();
  final _idController = TextEditingController();
  final _nameController = TextEditingController();
  final _promptController = TextEditingController();
  final _descController = TextEditingController();
  final _ipController = TextEditingController();

  bool _generating = false;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    if (widget.initialName != null) {
      _nameController.text = widget.initialName!;
      _idController.text = widget.initialName!.toLowerCase().replaceAll(' ', '_');
    }
    if (widget.initialDescription != null) {
      _descController.text = widget.initialDescription!;
    }
    if (widget.initialPrompt != null) {
      _promptController.text = widget.initialPrompt!;
    }
  }

  void _showMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message)),
    );
  }

  /// Firestore doc IDs must not contain '/' or whitespace; keep them to a
  /// conservative charset so an ID typed here is also safe in URLs/paths.
  static final RegExp _idPattern = RegExp(r'^[A-Za-z0-9][A-Za-z0-9_-]*$');

  Future<void> _generateDescription() async {
    final name = _nameController.text.trim();
    if (name.isEmpty) {
      _showMessage('請先填寫場域名稱，再產生敘述');
      return;
    }
    final prompt = _promptController.text.trim();
    if (prompt.isEmpty) {
      // Not an error: the prompt is optional. Say it out loud instead of
      // silently generating from the name alone.
      _showMessage('未填寫 AI 提示，將僅以場域名稱「$name」生成敘述');
    }

    setState(() => _generating = true);
    try {
      final text = await _gemini
          .generateSiteDescription(
            siteName: name,
            prompt: prompt,
          )
          .timeout(const Duration(seconds: 90));
      if (!mounted) return;
      if (text.trim().isEmpty) {
        _showMessage('產生失敗：AI 未回傳敘述，請重試或手動填寫');
        return;
      }
      setState(() => _descController.text = text);
      // GeminiService swallows LLM errors and returns this canned text, so
      // an exact match almost certainly means generation failed silently.
      const fallback =
          '此場域主要用於日常活動，建議優先監控主要用水設備的尖峰時段與異常流量。';
      if (text.trim() == fallback) {
        _showMessage('AI 產生可能失敗，已填入預設範本，請檢查並修改敘述');
      }
    } on TimeoutException {
      _showMessage('產生逾時（90 秒），請確認 AI 服務後重試，或手動填寫敘述');
    } catch (e) {
      _showMessage('產生敘述失敗: $e');
    } finally {
      if (mounted) setState(() => _generating = false);
    }
  }

  Future<void> _save() async {
    final id = _idController.text.trim();
    final name = _nameController.text.trim();
    if (id.isEmpty || name.isEmpty) {
      _showMessage('請填寫場域 ID 與場域名稱');
      return;
    }
    if (!_idPattern.hasMatch(id)) {
      _showMessage('場域 ID 格式不正確：僅可用英數字、底線與連字號，不可含空白或 /');
      return;
    }

    setState(() => _saving = true);
    try {
      final docRef = FirebaseFirestore.instance.collection('sites').doc(id);
      // Never silently overwrite an existing site (set() would replace it).
      final existing = await docRef.get();
      if (!mounted) return;
      if (existing.exists) {
        _showMessage('場域 ID「$id」已存在，請換一個 ID，未覆寫原場域');
        return;
      }
      await docRef.set({
        'id': id,
        'name': name,
        'description': _descController.text.trim(),
        'prompt': _promptController.text.trim(),
        'ip': _ipController.text.trim(),
        'created_at': FieldValue.serverTimestamp(),
      });
      if (!mounted) return;
      // Capture the messenger before popping; using context after pop can
      // target a deactivated route and drop the confirmation.
      final messenger = ScaffoldMessenger.of(context);
      Navigator.pop(context);
      messenger.showSnackBar(const SnackBar(content: Text('場域已新增')));
    } catch (e) {
      _showMessage('新增場域失敗: $e');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  void dispose() {
    _idController.dispose();
    _nameController.dispose();
    _promptController.dispose();
    _descController.dispose();
    _ipController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('新增場域')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          TextField(
            controller: _idController,
            decoration: const InputDecoration(
              labelText: '場域 ID',
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _nameController,
            decoration: const InputDecoration(
              labelText: '場域名稱',
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _promptController,
            minLines: 2,
            maxLines: 4,
            decoration: const InputDecoration(
              labelText: '場域描述提示詞（例如：客廳、有植栽、晚間用水較高）',
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              ElevatedButton.icon(
                onPressed: _generating ? null : _generateDescription,
                icon: _generating
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.auto_awesome),
                label: Text(_generating ? '產生中（約 45 秒）…' : 'GPT 產生場域敘述'),
              ),
            ],
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _descController,
            minLines: 4,
            maxLines: 8,
            decoration: const InputDecoration(
              labelText: '場域敘述',
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 16),
          const Text('樹莓派連線設定', style: TextStyle(fontWeight: FontWeight.bold)),
          const SizedBox(height: 10),
          TextField(
            controller: _ipController,
            decoration: const InputDecoration(
              labelText: '樹莓派 IP',
              helperText: '只需填 IP，連線憑證由部署服務持有',
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 16),
          ElevatedButton(
            onPressed: _saving ? null : _save,
            child: Text(_saving ? '儲存中...' : '儲存場域'),
          ),
        ],
      ),
    );
  }
}
