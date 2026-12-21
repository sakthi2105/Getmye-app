import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import '../config/api_config.dart';
import '../services/admin_auth_service.dart';
import '../theme/admin_theme.dart';
import 'admin_login_page.dart';

class AdminSettingsPage extends StatefulWidget {
  const AdminSettingsPage({super.key});

  @override
  State<AdminSettingsPage> createState() => _AdminSettingsPageState();
}

class _AdminSettingsPageState extends State<AdminSettingsPage> {
  final TextEditingController _urlController = TextEditingController();
  final TextEditingController _minVersionController = TextEditingController(text: '1.0.5');
  final TextEditingController _latestVersionController = TextEditingController(text: '1.0.5');
  final TextEditingController _minBuildController = TextEditingController(text: '7');
  final TextEditingController _latestBuildController = TextEditingController(text: '7');
  final TextEditingController _updateTitleController = TextEditingController(text: 'Update Available');
  final TextEditingController _updateMessageController = TextEditingController(
    text: 'A new version of Getmye is available on Google Play. Please update now to continue using the app.',
  );
  final TextEditingController _playStoreUrlController = TextEditingController(
    text: 'https://play.google.com/store/apps/details?id=com.getmye.app',
  );

  bool _forceUpdateEnabled = true;
  bool _isLoadingVersion = false;
  bool _isSavingVersion = false;
  String? _versionStatusMsg;
  bool? _versionSaveSuccess;

  bool isTesting = false;
  String? testResult;
  bool? isSuccess;

  @override
  void initState() {
    super.initState();
    _urlController.text = AdminApiConfig.baseUrl;
    _loadVersionPolicy();
  }

  @override
  void dispose() {
    _urlController.dispose();
    _minVersionController.dispose();
    _latestVersionController.dispose();
    _minBuildController.dispose();
    _latestBuildController.dispose();
    _updateTitleController.dispose();
    _updateMessageController.dispose();
    _playStoreUrlController.dispose();
    super.dispose();
  }

  Future<void> _loadVersionPolicy() async {
    setState(() {
      _isLoadingVersion = true;
      _versionStatusMsg = null;
    });
    try {
      final res = await http.get(AdminApiConfig.appVersionConfig).timeout(const Duration(seconds: 5));
      if (res.statusCode == 200) {
        final data = jsonDecode(res.body);
        final cfg = data is Map<String, dynamic> ? data['config'] : null;
        if (cfg is Map<String, dynamic> && mounted) {
          setState(() {
            _forceUpdateEnabled = cfg['force_update'] == true;
            _minVersionController.text = (cfg['min_version'] ?? '1.0.5').toString();
            _latestVersionController.text = (cfg['latest_version'] ?? '1.0.5').toString();
            _minBuildController.text = (cfg['min_build_number'] ?? 7).toString();
            _latestBuildController.text = (cfg['latest_build_number'] ?? 7).toString();
            _updateTitleController.text = (cfg['title'] ?? 'Update Available').toString();
            _updateMessageController.text = (cfg['message'] ?? '').toString();
            _playStoreUrlController.text = (cfg['play_store_url'] ?? 'https://play.google.com/store/apps/details?id=com.getmye.app').toString();
          });
        }
      }
    } catch (_) {
      // Leave current field values if server is unreachable on initial load
    } finally {
      if (mounted) setState(() => _isLoadingVersion = false);
    }
  }

  Future<void> _saveVersionPolicy() async {
    final minBuild = int.tryParse(_minBuildController.text.trim());
    final latestBuild = int.tryParse(_latestBuildController.text.trim());
    if (minBuild == null || minBuild <= 0 || latestBuild == null || latestBuild <= 0) {
      setState(() {
        _versionSaveSuccess = false;
        _versionStatusMsg = 'Build numbers must be positive integers (e.g. 7).';
      });
      return;
    }

    setState(() {
      _isSavingVersion = true;
      _versionStatusMsg = null;
      _versionSaveSuccess = null;
    });

    try {
      final res = await http
          .post(
            AdminApiConfig.appVersionUpdate,
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({
              'force_update': _forceUpdateEnabled,
              'min_version': _minVersionController.text.trim(),
              'latest_version': _latestVersionController.text.trim(),
              'min_build_number': minBuild,
              'latest_build_number': latestBuild,
              'title': _updateTitleController.text.trim(),
              'message': _updateMessageController.text.trim(),
              'play_store_url': _playStoreUrlController.text.trim(),
            }),
          )
          .timeout(const Duration(seconds: 6));

      if (res.statusCode == 200) {
        setState(() {
          _versionSaveSuccess = true;
          _versionStatusMsg = 'Force update policy saved to server!';
        });
      } else {
        setState(() {
          _versionSaveSuccess = false;
          _versionStatusMsg = 'Failed to save (${res.statusCode}): ${res.body}';
        });
      }
    } catch (e) {
      setState(() {
        _versionSaveSuccess = false;
        _versionStatusMsg = 'Connection error: $e';
      });
    } finally {
      if (mounted) setState(() => _isSavingVersion = false);
    }
  }

  Future<void> _testConnection() async {
    setState(() {
      isTesting = true;
      testResult = null;
      isSuccess = null;
    });

    final targetUrl = _urlController.text.trim();
    AdminApiConfig.setBaseUrl(targetUrl);

    try {
      final res = await http.get(AdminApiConfig.health).timeout(const Duration(seconds: 4));
      if (res.statusCode == 200) {
        setState(() {
          isSuccess = true;
          testResult = 'Connection successful! Backend server is online.';
        });
        _loadVersionPolicy();
      } else {
        setState(() {
          isSuccess = false;
          testResult = 'Server responded with status code: ${res.statusCode}';
        });
      }
    } catch (e) {
      setState(() {
        isSuccess = false;
        testResult = 'Connection failed: Unable to connect to $targetUrl';
      });
    } finally {
      if (mounted) setState(() => isTesting = false);
    }
  }

  void _confirmLogout() {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: Row(
          children: const [
            Icon(Icons.logout_rounded, color: AdminColors.danger, size: 22),
            SizedBox(width: 8),
            Text('Confirm Sign Out', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 17)),
          ],
        ),
        content: const Text(
          'Are you sure you want to end your administrator session?',
          style: TextStyle(color: AdminColors.textSecondary),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: AdminColors.danger,
              foregroundColor: Colors.white,
            ),
            onPressed: () {
              Navigator.pop(ctx);
              AdminAuthService.logout();
              Navigator.pushAndRemoveUntil(
                context,
                MaterialPageRoute(builder: (_) => const AdminLoginPage()),
                (route) => false,
              );
            },
            child: const Text('Sign Out'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AdminColors.background,
      appBar: AppBar(
        title: const Text('Admin Settings & Server Configuration'),
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(1),
          child: Container(color: AdminColors.border, height: 1),
        ),
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 20),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 720),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // Administrator Account Details
                Container(
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(18),
                    border: Border.all(color: AdminColors.border),
                  ),
                  padding: const EdgeInsets.all(20),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Container(
                            width: 52,
                            height: 52,
                            decoration: BoxDecoration(
                              color: AdminColors.primaryLight,
                              borderRadius: BorderRadius.circular(14),
                              border: Border.all(color: AdminColors.primarySubtle),
                            ),
                            child: const Center(
                              child: Icon(Icons.shield_rounded, color: AdminColors.primaryDark, size: 26),
                            ),
                          ),
                          const SizedBox(width: 14),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Text(
                                  'GetMye Super Administrator',
                                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  AdminAuthService.currentAdminEmail ?? 'sakthigopi210505@gmail.com',
                                  style: const TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w600,
                                    color: AdminColors.textSecondary,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                            decoration: BoxDecoration(
                              color: AdminColors.primaryLight,
                              borderRadius: BorderRadius.circular(20),
                            ),
                            child: const Text(
                              'AUTHENTICATED',
                              style: TextStyle(
                                fontSize: 10,
                                fontWeight: FontWeight.w800,
                                color: AdminColors.primaryDark,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 16),
                      const Divider(height: 1, color: AdminColors.borderLight),
                      const SizedBox(height: 14),

                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: const [
                              Text(
                                'Role: Executive Management',
                                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                              ),
                              Text(
                                'Full access to KYC, Offer Banners, Complaints & Live Orders',
                                style: TextStyle(fontSize: 11, color: AdminColors.textMuted),
                              ),
                            ],
                          ),
                          OutlinedButton.icon(
                            onPressed: _confirmLogout,
                            icon: const Icon(Icons.logout_rounded, size: 16, color: AdminColors.danger),
                            label: const Text('Sign Out', style: TextStyle(color: AdminColors.danger)),
                            style: OutlinedButton.styleFrom(
                              side: const BorderSide(color: AdminColors.dangerLight),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 20),

                // Server Configuration Box
                Container(
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(18),
                    border: Border.all(color: AdminColors.border),
                  ),
                  padding: const EdgeInsets.all(20),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        'Backend Server Base URL',
                        style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800),
                      ),
                      const SizedBox(height: 4),
                      const Text(
                        'Configure which server IP or cloud domain the admin portal communicates with.',
                        style: TextStyle(fontSize: 12, color: AdminColors.textSecondary),
                      ),
                      const SizedBox(height: 14),

                      TextField(
                        controller: _urlController,
                        style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
                        decoration: const InputDecoration(
                          hintText: 'http://192.168.29.196:5000',
                          prefixIcon: Icon(Icons.dns_rounded, size: 18),
                          labelText: 'API Base URL',
                        ),
                      ),
                      const SizedBox(height: 12),

                      // Quick Environment Mode Presets
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          ChoiceChip(
                            label: const Text('💻 Localhost (127.0.0.1:5000)'),
                            selected: AdminApiConfig.currentMode == AdminMode.local,
                            onSelected: (val) {
                              if (val) {
                                setState(() {
                                  AdminApiConfig.setMode(AdminMode.local);
                                  _urlController.text = AdminApiConfig.baseUrl;
                                });
                                _testConnection();
                              }
                            },
                          ),
                          ChoiceChip(
                            label: const Text('📱 Local Wi-Fi (192.168.29.196:5000)'),
                            selected: AdminApiConfig.currentMode == AdminMode.lan,
                            onSelected: (val) {
                              if (val) {
                                setState(() {
                                  AdminApiConfig.setMode(AdminMode.lan);
                                  _urlController.text = AdminApiConfig.baseUrl;
                                });
                                _testConnection();
                              }
                            },
                          ),
                          ChoiceChip(
                            label: const Text('🌐 Cloud Production (AWS)'),
                            selected: AdminApiConfig.currentMode == AdminMode.live,
                            onSelected: (val) {
                              if (val) {
                                setState(() {
                                  AdminApiConfig.setMode(AdminMode.live);
                                  _urlController.text = AdminApiConfig.baseUrl;
                                });
                                _testConnection();
                              }
                            },
                          ),
                        ],
                      ),
                      const SizedBox(height: 16),

                      if (testResult != null) ...[
                        Container(
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: isSuccess == true ? AdminColors.primaryLight : AdminColors.dangerLight,
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                              color: isSuccess == true ? AdminColors.primarySubtle : AdminColors.danger.withValues(alpha: 0.3),
                            ),
                          ),
                          child: Row(
                            children: [
                              Icon(
                                isSuccess == true ? Icons.check_circle_rounded : Icons.error_outline_rounded,
                                color: isSuccess == true ? AdminColors.primaryDark : AdminColors.danger,
                                size: 20,
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Text(
                                  testResult!,
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                    color: isSuccess == true ? AdminColors.primaryDark : AdminColors.danger,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 14),
                      ],

                      ElevatedButton.icon(
                        onPressed: isTesting ? null : _testConnection,
                        icon: isTesting
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                              )
                            : const Icon(Icons.network_check_rounded, size: 18),
                        label: const Text('Save & Test Connection'),
                        style: ElevatedButton.styleFrom(
                          backgroundColor: AdminColors.primary,
                          foregroundColor: Colors.white,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 20),

                // Forced App Update Policy Box
                Container(
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(18),
                    border: Border.all(color: AdminColors.border),
                  ),
                  padding: const EdgeInsets.all(20),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          const Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'Forced App Update Control',
                                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800),
                                ),
                                SizedBox(height: 3),
                                Text(
                                  'Block older app builds on launch until users update from Google Play.',
                                  style: TextStyle(fontSize: 12, color: AdminColors.textSecondary),
                                ),
                              ],
                            ),
                          ),
                          IconButton(
                            onPressed: _isLoadingVersion ? null : _loadVersionPolicy,
                            tooltip: 'Reload from server',
                            icon: _isLoadingVersion
                                ? const SizedBox(
                                    width: 18,
                                    height: 18,
                                    child: CircularProgressIndicator(strokeWidth: 2),
                                  )
                                : const Icon(Icons.refresh_rounded),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      SwitchListTile.adaptive(
                        contentPadding: EdgeInsets.zero,
                        title: const Text(
                          'Require Mandatory Update',
                          style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700),
                        ),
                        subtitle: Text(
                          _forceUpdateEnabled
                              ? 'Enabled: Builds below minimum cannot access the app.'
                              : 'Disabled: Users can open the app without updating.',
                          style: const TextStyle(fontSize: 11.5, color: AdminColors.textSecondary),
                        ),
                        value: _forceUpdateEnabled,
                        activeColor: AdminColors.primary,
                        onChanged: (v) => setState(() => _forceUpdateEnabled = v),
                      ),
                      const SizedBox(height: 10),
                      Row(
                        children: [
                          Expanded(
                            child: TextField(
                              controller: _minVersionController,
                              decoration: const InputDecoration(
                                labelText: 'Min Version (e.g. 1.0.5)',
                              ),
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: TextField(
                              controller: _minBuildController,
                              keyboardType: TextInputType.number,
                              decoration: const InputDecoration(
                                labelText: 'Min Build # (e.g. 7)',
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      Row(
                        children: [
                          Expanded(
                            child: TextField(
                              controller: _latestVersionController,
                              decoration: const InputDecoration(
                                labelText: 'Latest Version',
                              ),
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: TextField(
                              controller: _latestBuildController,
                              keyboardType: TextInputType.number,
                              decoration: const InputDecoration(
                                labelText: 'Latest Build #',
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        controller: _updateTitleController,
                        decoration: const InputDecoration(labelText: 'Popup Title'),
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        controller: _updateMessageController,
                        maxLines: 2,
                        decoration: const InputDecoration(labelText: 'Popup Message'),
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        controller: _playStoreUrlController,
                        decoration: const InputDecoration(labelText: 'Google Play Store URL'),
                      ),
                      const SizedBox(height: 14),
                      if (_versionStatusMsg != null) ...[
                        Container(
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: _versionSaveSuccess == true
                                ? AdminColors.primaryLight
                                : AdminColors.dangerLight,
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Text(
                            _versionStatusMsg!,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: _versionSaveSuccess == true
                                  ? AdminColors.primaryDark
                                  : AdminColors.danger,
                            ),
                          ),
                        ),
                        const SizedBox(height: 12),
                      ],
                      ElevatedButton.icon(
                        onPressed: _isSavingVersion ? null : _saveVersionPolicy,
                        icon: _isSavingVersion
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                              )
                            : const Icon(Icons.system_update_rounded, size: 18),
                        label: const Text('Save Force Update Policy'),
                        style: ElevatedButton.styleFrom(
                          backgroundColor: AdminColors.primary,
                          foregroundColor: Colors.white,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

