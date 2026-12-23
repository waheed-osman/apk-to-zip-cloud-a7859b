import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../services/background_service.dart';
import '../services/github_unpack_service.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  static const String _kToken = 'gh_token';
  static const String _kRepo = 'gh_repo';
  static const String _kPendingOwner = 'pending_owner';
  static const String _kPendingRepo = 'pending_repo';
  static const String _kPendingTag = 'pending_tag';
  static const String _kPendingRunId = 'pending_run_id';
  static const String _kPendingApp = 'pending_app';

  final _tokenCtrl = TextEditingController();
  final _repoCtrl = TextEditingController(text: 'apk-unpack-lab');

  bool _obscureToken = true;
  bool _slimBeforeUpload = true;
  bool _busy = false;
  String? _error;
  String? _pickedName;
  File? _pickedFile;
  final List<String> _logs = [];
  UnpackResult? _result;

  int? _pendingRunId;
  String? _pendingOwner;
  String? _pendingRepo;
  String? _pendingTag;
  String? _pendingApp;

  @override
  void initState() {
    super.initState();
    BackgroundService.init();
    _loadPrefs();
  }

  Future<void> _loadPrefs() async {
    final prefs = await SharedPreferences.getInstance();
    final t = prefs.getString(_kToken) ?? '';
    final r = prefs.getString(_kRepo) ?? 'apk-unpack-lab';
    final runId = prefs.getInt(_kPendingRunId);
    final pOwner = prefs.getString(_kPendingOwner);
    final pRepo = prefs.getString(_kPendingRepo);
    final pTag = prefs.getString(_kPendingTag);
    final pApp = prefs.getString(_kPendingApp);
    if (!mounted) return;
    setState(() {
      _tokenCtrl.text = t;
      _repoCtrl.text = r;
      if (runId != null && pOwner != null && pRepo != null && pTag != null && pApp != null) {
        _pendingRunId = runId;
        _pendingOwner = pOwner;
        _pendingRepo = pRepo;
        _pendingTag = pTag;
        _pendingApp = pApp;
      }
    });
  }

  Future<void> _savePendingJob(String owner, String repo, int runId, String tag, String appName) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kPendingOwner, owner);
    await prefs.setString(_kPendingRepo, repo);
    await prefs.setInt(_kPendingRunId, runId);
    await prefs.setString(_kPendingTag, tag);
    await prefs.setString(_kPendingApp, appName);
    if (!mounted) return;
    setState(() {
      _pendingOwner = owner;
      _pendingRepo = repo;
      _pendingRunId = runId;
      _pendingTag = tag;
      _pendingApp = appName;
    });
  }

  Future<void> _clearPendingJob() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_kPendingOwner);
    await prefs.remove(_kPendingRepo);
    await prefs.remove(_kPendingRunId);
    await prefs.remove(_kPendingTag);
    await prefs.remove(_kPendingApp);
    if (!mounted) return;
    setState(() {
      _pendingOwner = null;
      _pendingRepo = null;
      _pendingRunId = null;
      _pendingTag = null;
      _pendingApp = null;
    });
  }

  Future<void> _savePrefs({bool showSnack = false}) async {
    final bad = GitHubUnpackService.validateToken(_tokenCtrl.text);
    if (bad != null) {
      setState(() => _error = bad);
      return;
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kToken, _tokenCtrl.text.trim());
    await prefs.setString(_kRepo, _repoCtrl.text.trim().isEmpty ? 'apk-unpack-lab' : _repoCtrl.text.trim());
    if (!mounted) return;
    setState(() => _error = null);
    if (showSnack) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('تم حفظ الإعدادات')),
      );
    }
  }

  void _log(String msg) {
    BackgroundService.update(msg);
    if (!mounted) return;
    setState(() => _logs.add(msg));
  }

  Future<void> _pickApk() async {
    setState(() {
      _error = null;
      _result = null;
    });
    try {
      final res = await FilePicker.platform.pickFiles(type: FileType.any, withData: false);
      if (res == null || res.files.isEmpty) return;
      final f = res.files.single;
      if (!f.name.toLowerCase().endsWith('.apk')) {
        setState(() => _error = 'اختر ملفاً بامتداد .apk فقط.');
        return;
      }
      if (f.path == null || f.path!.isEmpty) {
        setState(() => _error = 'تعذّر الوصول لمسار الملف على الهاتف.');
        return;
      }
      setState(() {
        _pickedName = f.name;
        _pickedFile = File(f.path!);
      });
    } catch (e) {
      setState(() => _error = e.toString());
    }
  }

  Future<void> _startCloudUnpack() async {
    final token = _tokenCtrl.text.trim();
    final bad = GitHubUnpackService.validateToken(token);
    if (bad != null) {
      setState(() => _error = bad);
      return;
    }
    final repo = _repoCtrl.text.trim().isEmpty ? 'apk-unpack-lab' : _repoCtrl.text.trim();
    final file = _pickedFile;
    final name = _pickedName;

    if (file == null || name == null) {
      setState(() => _error = 'اختر ملف APK أولاً.');
      return;
    }

    await _savePrefs();
    await BackgroundService.requestPermissions();
    await BackgroundService.start('جاري تجهيز الرفع...');

    setState(() {
      _busy = true;
      _error = null;
      _result = null;
      _logs.clear();
    });

    try {
      final svc = GitHubUnpackService(token: token);
      _log('التحقق من حساب GitHub...');
      final owner = await svc.getLogin();
      _log('الحساب: $owner');

      final res = await svc.unpackApk(
        owner: owner,
        repo: repo,
        apkFile: file,
        fileName: name,
        onLog: _log,
        onRunStarted: (runId, tag, appName) {
          _savePendingJob(owner, repo, runId, tag, appName);
        },
        slimBeforeUpload: _slimBeforeUpload,
      );
      await _clearPendingJob();
      _log('اكتمل الفك بنجاح (${res.entryCount} ملف داخل blueprint.zip).');
      if (!mounted) return;
      setState(() {
        _busy = false;
        _result = res;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = e.toString();
      });
    } finally {
      await BackgroundService.stop();
    }
  }

  Future<void> _resumePending() async {
    final token = _tokenCtrl.text.trim();
    final bad = GitHubUnpackService.validateToken(token);
    if (bad != null) {
      setState(() => _error = bad);
      return;
    }
    final owner = _pendingOwner;
    final repo = _pendingRepo;
    final runId = _pendingRunId;
    final tag = _pendingTag;
    final appName = _pendingApp;
    if (owner == null || repo == null || runId == null || tag == null || appName == null) return;

    await BackgroundService.requestPermissions();
    await BackgroundService.start('استئناف متابعة التشغيل #$runId...');

    setState(() {
      _busy = true;
      _error = null;
      _result = null;
      _logs.clear();
    });

    try {
      final svc = GitHubUnpackService(token: token);
      final res = await svc.resumeRun(
        owner: owner,
        repo: repo,
        runId: runId,
        tag: tag,
        appName: appName,
        onLog: _log,
      );
      await _clearPendingJob();
      _log('اكتمل الفك بنجاح (${res.entryCount} ملف داخل blueprint.zip).');
      if (!mounted) return;
      setState(() {
        _busy = false;
        _result = res;
      });
    } catch (e) {
      await _clearPendingJob();
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = e.toString();
      });
    } finally {
      await BackgroundService.stop();
    }
  }

  Future<void> _shareZip() async {
    final r = _result;
    if (r == null) return;
    await SharePlus.instance.share(
      ShareParams(
        files: [XFile(r.zipFile.path)],
        text: 'ملف blueprint.zip بعد فك APK عبر apktool وjadx',
      ),
    );
  }

  Future<void> _copyPrompt() async {
    final r = _result;
    if (r == null || r.promptTxt.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: r.promptTxt));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('تم نسخ PROMPT.txt — الصقه في قسم الفكرة بالمصنع')),
    );
  }

  @override
  void dispose() {
    _tokenCtrl.dispose();
    _repoCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final res = _result;

    return Scaffold(
      appBar: AppBar(title: const Text('محوّل APK السحابي')),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            if (_pendingRunId != null && !_busy)
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: Card(
                  color: scheme.primaryContainer,
                  child: Padding(
                    padding: const EdgeInsets.all(14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(
                          'توجد مهمة جارية (#$_pendingRunId - ${_pendingApp ?? ''})',
                          style: TextStyle(fontWeight: FontWeight.bold, color: scheme.onPrimaryContainer),
                        ),
                        const SizedBox(height: 8),
                        Row(
                          children: [
                            Expanded(
                              child: FilledButton.icon(
                                onPressed: _resumePending,
                                icon: const Icon(Icons.play_arrow),
                                label: const Text('متابعة وتحميل ZIP'),
                              ),
                            ),
                            const SizedBox(width: 8),
                            TextButton(
                              onPressed: _clearPendingJob,
                              child: const Text('تجاهل'),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            Card(
              child: ExpansionTile(
                initiallyExpanded: _tokenCtrl.text.isEmpty,
                title: const Text('إعدادات GitHub (مرة واحدة)'),
                subtitle: Text(
                  _tokenCtrl.text.isEmpty ? 'مطلوب التوكن للعمل على GitHub Actions' : 'محفوظ على الجهاز',
                  style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
                ),
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
                    child: Column(
                      children: [
                        TextField(
                          controller: _tokenCtrl,
                          obscureText: _obscureToken,
                          decoration: InputDecoration(
                            labelText: 'GitHub Token (repo + workflow)',
                            border: const OutlineInputBorder(),
                            suffixIcon: IconButton(
                              icon: Icon(_obscureToken ? Icons.visibility : Icons.visibility_off),
                              onPressed: () => setState(() => _obscureToken = !_obscureToken),
                            ),
                          ),
                        ),
                        const SizedBox(height: 12),
                        TextField(
                          controller: _repoCtrl,
                          decoration: const InputDecoration(
                            labelText: 'اسم المستودع الخاص',
                            hintText: 'apk-unpack-lab',
                            border: OutlineInputBorder(),
                          ),
                        ),
                        const SizedBox(height: 10),
                        Align(
                          alignment: Alignment.centerLeft,
                          child: OutlinedButton.icon(
                            onPressed: () => _savePrefs(showSnack: true),
                            icon: const Icon(Icons.save_outlined),
                            label: const Text('حفظ الإعدادات'),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      'يعمل في الخلفية أثناء الرفع والمتابعة بإشعار مستمر، ويُرجعلك blueprint.zip جاهزاً مع PROMPT.txt لقسم الفكرة.',
                      style: Theme.of(context).textTheme.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
                    ),
                    const SizedBox(height: 8),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      dense: true,
                      value: _slimBeforeUpload,
                      onChanged: _busy ? null : (v) => setState(() => _slimBeforeUpload = v),
                      title: const Text('تصغير الـ APK قبل الرفع (موصى به)'),
                      subtitle: const Text('يحذف ملفات lib/*.so الثقيلة فقط ويبقي الموارد والكود والبيانات كاملة.'),
                    ),
                    const SizedBox(height: 10),
                    OutlinedButton.icon(
                      onPressed: _busy ? null : _pickApk,
                      icon: const Icon(Icons.upload_file),
                      label: Text(_pickedName ?? 'اختيار ملف APK من الهاتف'),
                      style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(vertical: 14)),
                    ),
                    const SizedBox(height: 10),
                    FilledButton.icon(
                      onPressed: _busy ? null : _startCloudUnpack,
                      icon: _busy
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                            )
                          : const Icon(Icons.cloud_upload_outlined),
                      label: Text(_busy ? 'جاري التحليل السحابي...' : 'فك وتحليل سحابي (APK → ZIP)'),
                      style: FilledButton.styleFrom(padding: const EdgeInsets.symmetric(vertical: 14)),
                    ),
                  ],
                ),
              ),
            ),
            if (_error != null) ...[
              const SizedBox(height: 12),
              Card(
                color: scheme.errorContainer,
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Text(_error!, style: TextStyle(color: scheme.onErrorContainer)),
                ),
              ),
            ],
            if (_logs.isNotEmpty) ...[
              const SizedBox(height: 12),
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('السجل المباشر', style: Theme.of(context).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.bold)),
                      const SizedBox(height: 8),
                      for (final line in _logs)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 2),
                          child: Text('• $line', style: Theme.of(context).textTheme.bodySmall),
                        ),
                    ],
                  ),
                ),
              ),
            ],
            if (res != null) ...[
              const SizedBox(height: 12),
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Text(
                        'جاهز! (${res.entryCount} ملف)',
                        style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold, color: scheme.primary),
                      ),
                      const SizedBox(height: 10),
                      if (res.promptTxt.isNotEmpty)
                        FilledButton.icon(
                          onPressed: _copyPrompt,
                          icon: const Icon(Icons.copy),
                          label: const Text('نسخ البرومبت التفصيلي لقسم «من فكرة»'),
                        ),
                      const SizedBox(height: 8),
                      OutlinedButton.icon(
                        onPressed: _shareZip,
                        icon: const Icon(Icons.download_outlined),
                        label: const Text('حفظ / مشاركة التقرير (ZIP خفيف)'),
                      ),
                    ],
                  ),
                ),
              ),
              if (res.promptTxt.isNotEmpty) ...[
                const SizedBox(height: 12),
                Card(
                  child: ExpansionTile(
                    initiallyExpanded: true,
                    title: const Text('معاينة PROMPT.txt'),
                    children: [
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                        child: SelectableText(res.promptTxt, style: Theme.of(context).textTheme.bodySmall),
                      ),
                    ],
                  ),
                ),
              ],
              if (res.reportMd.isNotEmpty) ...[
                const SizedBox(height: 12),
                Card(
                  child: ExpansionTile(
                    title: const Text('معاينة التقرير (REPORT.md)'),
                    children: [
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                        child: SelectableText(res.reportMd, style: Theme.of(context).textTheme.bodySmall),
                      ),
                    ],
                  ),
                ),
              ],
            ],
          ],
        ),
      ),
    );
  }
}
