import 'dart:async';

import 'package:asone_contracts/asone_contracts.dart'
    show ModelDiscoveryApi, OpenCoreBinding;
import 'package:flutter/material.dart';

import '../services/model_endpoint.dart';
import '../services/provider_definition.dart';
import '../widgets/asone_app_bar.dart';
import '../widgets/asone_button.dart';
import '../widgets/asone_feedback.dart';
import '../widgets/asone_icons.dart';
import '../widgets/asone_surface.dart';
import '../widgets/model_protocol_preference_field.dart';
import 'capability_detection_page.dart';

/// 新建模型配置页：官方预填地址可改，自定义为空。
/// 只有"检测能力""扫描可用模型"两个按钮。
/// 检测成功会自动保存配置，关闭结果页时通知列表刷新。
class ModelServiceNewPage extends StatefulWidget {
  final ProviderDefinition provider;
  final ModelDiscoveryApi? discovery;

  const ModelServiceNewPage({
    super.key,
    required this.provider,
    this.discovery,
  });

  @override
  State<ModelServiceNewPage> createState() => _ModelServiceNewPageState();
}

extension on _ModelServiceNewPageState {
  bool get _canScan =>
      _apiKeyController.text.trim().isNotEmpty &&
      _baseUrlController.text.trim().isNotEmpty;

  Map<String, dynamic>? get _selectedModel {
    final value = _modelNameController.text.trim();
    return _discoveredModels.where((model) => model['id'] == value).firstOrNull;
  }

  Map<String, String>? get _selectedModelCapabilities {
    final capabilities = _selectedModel?['capabilities'];
    if (capabilities is! Map) return null;
    return {
      for (final entry in capabilities.entries)
        if (entry.key is String && entry.value is String)
          entry.key as String: entry.value as String,
    };
  }
}

class _ModelServiceNewPageState extends State<ModelServiceNewPage> {
  late final ModelDiscoveryApi _api =
      widget.discovery ?? OpenCoreBinding.instance.modelDiscovery;
  final _formKey = GlobalKey<FormState>();
  final _baseUrlController = TextEditingController();
  final _apiKeyController = TextEditingController();
  final _modelNameController = TextEditingController();

  bool _discovering = false;
  int _discoveryRevision = 0;
  bool _obscureKey = true;
  String _protocolPreference = 'auto';
  List<Map<String, dynamic>> _discoveredModels = [];

  bool get _isOfficial => widget.provider.official;

  @override
  void initState() {
    super.initState();
    _protocolPreference = widget.provider.protocol;
    if (_isOfficial) {
      _baseUrlController.text = widget.provider.baseUrl;
    }
  }

  @override
  void dispose() {
    _baseUrlController.dispose();
    _apiKeyController.dispose();
    _modelNameController.dispose();
    super.dispose();
  }

  void _invalidateDiscovery() {
    _discoveryRevision++;
    _discovering = false;
    _discoveredModels = [];
  }

  /// 扫描可用模型
  Future<void> _scanModels() async {
    final revision = ++_discoveryRevision;
    final apiKey = _apiKeyController.text.trim();
    if (apiKey.isEmpty) {
      _toast('请先填写 API Key');
      return;
    }

    if (!_isOfficial) {
      final baseUrl = _baseUrlController.text.trim();
      if (baseUrl.isEmpty) {
        _toast('请先填写 API 地址');
        return;
      }
    }

    setState(() {
      _discovering = true;
      _discoveredModels = [];
    });

    try {
      final List<Map<String, dynamic>> models;
      final baseUrl = normalizeModelBaseUrl(_baseUrlController.text);
      final useOfficialDiscovery =
          _isOfficial &&
          widget.provider.hasModelDiscovery &&
          baseUrl == normalizeModelBaseUrl(widget.provider.baseUrl);
      if (useOfficialDiscovery) {
        models = await _api.discoverProviderModels(widget.provider.id, apiKey);
      } else if (_isOfficial &&
          baseUrl == normalizeModelBaseUrl(widget.provider.baseUrl)) {
        // 部分官方服务商没有公开 /models，保留手动填写模型的路径。
        models = const [];
      } else {
        models = await _api.discoverModelsWithCredentials(
          baseUrl: baseUrl,
          apiKey: apiKey,
          protocolType: _protocolPreference,
        );
      }

      if (!mounted || revision != _discoveryRevision) return;
      _baseUrlController.text = baseUrl;
      setState(() {
        _discoveredModels = models;
        _discovering = false;
      });

      if (models.isEmpty) {
        _toast('未发现可用模型');
      }
    } on ModelEndpointException catch (error) {
      if (!mounted || revision != _discoveryRevision) return;
      setState(() => _discovering = false);
      _toast(error.message);
    } catch (_) {
      if (!mounted || revision != _discoveryRevision) return;
      setState(() => _discovering = false);
      _toast('扫描模型失败，请稍后重试');
    }
  }

  /// 检测能力：内存传递配置，检测成功后才保存
  Future<void> _detectCapabilities() async {
    if (!_formKey.currentState!.validate()) return;

    final apiKey = _apiKeyController.text.trim();
    final modelName = _modelNameController.text.trim();

    if (apiKey.isEmpty) {
      _toast('请先填写 API Key');
      return;
    }

    if (modelName.isEmpty) {
      _toast('请先填写或选择模型名称');
      return;
    }

    if (!_isOfficial && _baseUrlController.text.trim().isEmpty) {
      _toast('请先填写 API 地址');
      return;
    }

    // 准备配置数据（内存中，不写数据库）
    try {
      final baseUrl = normalizeModelBaseUrl(_baseUrlController.text);

      final configData = {
        'name': _isOfficial ? widget.provider.displayName : '自定义',
        'base_url': baseUrl,
        'api_key': apiKey,
        'model': modelName,
        'protocol_type': _protocolPreference,
        'provider_id': widget.provider.id,
        'status': 'available',
      };

      if (!mounted) return;

      // 跳转检测页，传递配置数据和官方元数据
      final capabilities = _selectedModelCapabilities;
      final detected = await Navigator.push<bool>(
        context,
        MaterialPageRoute(
          builder: (_) => CapabilityDetectionPage(
            configData: configData,
            discoveryCapabilities: capabilities,
          ),
        ),
      );

      if (!mounted) return;

      if (detected == true) {
        // 配置和能力已在检测页保存，返回上一页刷新列表。
        Navigator.pop(context, true);
      }
      // 检测失败或取消，数据库无新记录，停留在当前页可重试
    } on ModelEndpointException catch (error) {
      if (!mounted) return;
      _toast(error.message);
    } catch (e) {
      if (!mounted) return;
      if (e.toString().contains('未发现该模型') ||
          e.toString().contains('MODEL_NOT_FOUND')) {
        _toast('未发现该模型，请检查名称后重试');
      } else {
        _toast('配置失败，请稍后重试');
      }
    }
  }

  void _toast(String msg) {
    AsOneToast.show(context, msg);
  }

  @override
  Widget build(BuildContext context) {
    final modelName = _modelNameController.text.trim();
    final canDetect = _canScan && modelName.isNotEmpty;

    return Scaffold(
      appBar: AsOneAppBar(
        title: '配置 ${widget.provider.displayName}',
        leading: AsOneIconButton(
          icon: AsOneIconName.close,
          tooltip: '关闭',
          onPressed: () => Navigator.maybePop(context),
        ),
      ),
      body: Form(
        key: _formKey,
        child: ListView(
          padding: EdgeInsets.only(
            left: 18,
            right: 18,
            top: 16,
            bottom: 24 + MediaQuery.viewInsetsOf(context).bottom,
          ),
          children: [
            const AsOneSectionTitle('连接信息', subtitle: '密钥仅保存在当前设备，用于连接所选模型服务。'),
            AsOneSurface(
              child: Column(
                children: [
                  TextFormField(
                    controller: _baseUrlController,
                    onChanged: (_) => setState(_invalidateDiscovery),
                    decoration: InputDecoration(
                      labelText: 'API 地址',
                      hintText: _isOfficial
                          ? widget.provider.baseUrl
                          : 'https://api.example.com/v1',
                    ),
                    keyboardType: TextInputType.url,
                    validator: (value) => value == null || value.trim().isEmpty
                        ? '请输入 API 地址'
                        : null,
                  ),
                  const SizedBox(height: 12),
                  TextFormField(
                    controller: _apiKeyController,
                    onChanged: (_) => setState(_invalidateDiscovery),
                    decoration: InputDecoration(
                      labelText: 'API Key',
                      hintText: 'sk-...',
                      suffixIcon: AsOneIconButton(
                        icon: _obscureKey
                            ? AsOneIconName.eyeOff
                            : AsOneIconName.eye,
                        tooltip: _obscureKey ? '显示密钥' : '隐藏密钥',
                        onPressed: () =>
                            setState(() => _obscureKey = !_obscureKey),
                      ),
                    ),
                    obscureText: _obscureKey,
                    validator: (value) => value == null || value.trim().isEmpty
                        ? '请输入 API Key'
                        : null,
                  ),
                  const SizedBox(height: 12),
                  TextFormField(
                    controller: _modelNameController,
                    onChanged: (_) => setState(() {}),
                    decoration: const InputDecoration(
                      labelText: '模型名称',
                      hintText: '可选择或手动填写',
                    ),
                  ),
                  ModelProtocolPreferenceField(
                    value: _protocolPreference,
                    onChanged: (value) => setState(() {
                      _protocolPreference = value;
                      _invalidateDiscovery();
                    }),
                  ),
                  if (_discoveredModels.isNotEmpty) ...[
                    const SizedBox(height: 12),
                    DropdownButtonFormField<String>(
                      initialValue: _selectedModel?['id'] as String?,
                      isExpanded: true,
                      decoration: const InputDecoration(
                        labelText: '从接口返回的模型中选择',
                      ),
                      hint: const Text('请选择已发现的模型'),
                      items: [
                        for (final model in _discoveredModels)
                          DropdownMenuItem<String>(
                            value: model['id'] as String,
                            child: Text(
                              model['id'] as String,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                      ],
                      onChanged: (value) {
                        if (value == null) return;
                        setState(() => _modelNameController.text = value);
                      },
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 22),
            AsOneButton(
              label: _discovering ? '检测中…' : '检测模型',
              icon: AsOneIconName.search,
              loading: _discovering,
              onPressed: _discovering || !_canScan ? null : _scanModels,
              tone: AsOneButtonTone.secondary,
              expand: true,
            ),
            const SizedBox(height: 12),
            AsOneButton(
              label: '检测能力',
              icon: AsOneIconName.test,
              onPressed: canDetect ? _detectCapabilities : null,
              expand: true,
            ),
          ],
        ),
      ),
    );
  }
}
