import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import '../assets/workflow_templates.dart';

class UnpackResult {
  const UnpackResult({
    required this.zipFile,
    required this.promptTxt,
    required this.reportMd,
    required this.entryCount,
  });

  final File zipFile;
  final String promptTxt;
  final String reportMd;
  final int entryCount;
}

class CloudUnpackException implements Exception {
  const CloudUnpackException(this.message);
  final String message;

  @override
  String toString() => message;
}

class GitHubUnpackService {
  GitHubUnpackService({required String token}) : _token = token.trim();

  final String _token;
  static const String _api = 'https://api.github.com';

  Map<String, String> get _headers => {
        'Authorization': 'Bearer $_token',
        'Accept': 'application/vnd.github+json',
        'X-GitHub-Api-Version': '2022-11-28',
      };

  static String? validateToken(String raw) {
    final t = raw.trim();
    if (t.isEmpty) return 'أدخل GitHub Personal Access Token أولاً.';
    if (RegExp(r'\s').hasMatch(t) || t.length < 20) {
      return 'صيغة التوكن غير صحيحة (تأكد أنك لم تلصق نص سجل، التوكن يبدأ بـ ghp_ أو github_pat_).';
    }
    return null;
  }

  Future<String> getLogin() async {
    final bad = validateToken(_token);
    if (bad != null) throw CloudUnpackException(bad);

    final res = await http.get(Uri.parse('$_api/user'), headers: _headers);
    if (res.statusCode == 401) {
      throw const CloudUnpackException('التوكن غير صالح أو منتهي الصلاحية.');
    }
    if (res.statusCode != 200) {
      throw CloudUnpackException('تعذّر التحقق من حساب GitHub (${res.statusCode}).');
    }
    final data = jsonDecode(res.body) as Map<String, dynamic>;
    final login = (data['login'] ?? '').toString().trim();
    if (login.isEmpty) {
      throw const CloudUnpackException('لم يُرجع GitHub اسم المستخدم.');
    }
    return login;
  }

  Future<void> ensureRepoAndWorkflow({
    required String owner,
    required String repo,
    required void Function(String msg) onLog,
  }) async {
    final check = await http.get(Uri.parse('$_api/repos/$owner/$repo'), headers: _headers);
    if (check.statusCode == 404) {
      onLog('إنشاء مستودع خاص: $owner/$repo...');
      final created = await http.post(
        Uri.parse('$_api/user/repos'),
        headers: {..._headers, 'Content-Type': 'application/json'},
        body: jsonEncode({
          'name': repo,
          'private': true,
          'auto_init': true,
          'description': 'Temporary workspace for apktool + jadx cloud unpacking',
        }),
      );
      if (created.statusCode != 201 && created.statusCode != 200) {
        throw CloudUnpackException('تعذّر إنشاء المستودع (${created.statusCode}): ${_errMsg(created.body)}');
      }
      await Future<void>.delayed(const Duration(seconds: 2));
    } else if (check.statusCode != 200) {
      throw CloudUnpackException('تعذّر الوصول للمستودع (${check.statusCode}).');
    }

    onLog('تجهيز ملفات التشغيل السحابي...');
    await _putFile(
      owner: owner,
      repo: repo,
      path: WorkflowTemplates.packScriptPath,
      content: WorkflowTemplates.packBlueprintPy,
      message: 'chore: update pack_blueprint.py',
    );
    await _putFile(
      owner: owner,
      repo: repo,
      path: WorkflowTemplates.unpackWorkflowPath,
      content: WorkflowTemplates.unpackWorkflowYml,
      message: 'chore: update unpack.yml workflow',
    );
  }

  Future<void> _putFile({
    required String owner,
    required String repo,
    required String path,
    required String content,
    required String message,
  }) async {
    final url = Uri.parse('$_api/repos/$owner/$repo/contents/$path');
    String? sha;
    final existing = await http.get(url, headers: _headers);
    if (existing.statusCode == 200) {
      final data = jsonDecode(existing.body) as Map<String, dynamic>;
      final oldB64 = (data['content'] ?? '').toString().replaceAll('\n', '');
      final newB64 = base64Encode(utf8.encode(content));
      if (oldB64 == newB64) return;
      sha = data['sha']?.toString();
    }

    final body = <String, dynamic>{
      'message': message,
      'content': base64Encode(utf8.encode(content)),
    };
    if (sha != null) body['sha'] = sha;

    final put = await http.put(
      url,
      headers: {..._headers, 'Content-Type': 'application/json'},
      body: jsonEncode(body),
    );
    if (put.statusCode != 200 && put.statusCode != 201) {
      throw CloudUnpackException('فشل رفع $path (${put.statusCode}): ${_errMsg(put.body)}');
    }
  }

  /// يصغّر حجم الـ APK قبل الرفع بحذف المكتبات الثنائية lib/*.so فقط
  /// مع الحفاظ الكامل على Manifest وresources.arsc وres/ وassets/ وclasses*.dex.
  Future<File> _prepareUploadApk(File source, bool slimBeforeUpload, void Function(String msg) onLog) async {
    final origLen = await source.length();
    if (!slimBeforeUpload || origLen < 20 * 1024 * 1024) return source;

    onLog('ضغط وتجهيز APK للرفع السريع (إزالة lib/*.so غير المطلوبة للتحليل)...');
    try {
      final rawBytes = await source.readAsBytes();
      final decoded = ZipDecoder().decodeBytes(rawBytes, verify: false);
      final out = Archive();
      var skippedSo = 0;

      for (final f in decoded.files) {
        if (!f.isFile) continue;
        final lower = f.name.replaceAll('\\', '/').toLowerCase();
        if (lower.startsWith('lib/') && lower.endsWith('.so')) {
          skippedSo++;
          continue;
        }
        final data = f.content;
        if (data is List<int>) {
          out.addFile(ArchiveFile(f.name, data.length, data));
        }
      }

      if (skippedSo == 0) return source;
      final encoded = ZipEncoder().encode(out);
      if (encoded == null) return source;

      final dir = await getTemporaryDirectory();
      final slimFile = File('${dir.path}/slim_upload_${DateTime.now().millisecondsSinceEpoch}.apk');
      await slimFile.writeAsBytes(encoded, flush: true);
      final newLen = await slimFile.length();
      onLog('تم تقليل حجم الرفع: ${_fmtSize(origLen)} ← ${_fmtSize(newLen)} (حُذف $skippedSo ملف .so)');
      return slimFile;
    } catch (_) {
      onLog('تعذّر التصغير التلقائي — سيتم رفع الملف الأصلي.');
      return source;
    }
  }

  Future<void> _uploadAssetWithRetry({
    required Uri uploadUri,
    required File file,
    required void Function(String msg) onLog,
  }) async {
    final fileLen = await file.length();
    const maxAttempts = 3;

    for (var attempt = 1; attempt <= maxAttempts; attempt++) {
      try {
        if (attempt > 1) {
          onLog('إعادة محاولة الرفع ($attempt/$maxAttempts)... أبقِ التطبيق مفتوحاً على الشاشة.');
          await Future<void>.delayed(Duration(seconds: attempt * 3));
        }
        final req = http.StreamedRequest('POST', uploadUri);
        req.headers.addAll({
          ..._headers,
          'Content-Type': 'application/vnd.android.package-archive',
          'Content-Length': '$fileLen',
        });

        final streamDone = file.openRead().pipe(req.sink);
        final streamedRes = await req.send();
        await streamDone;
        final body = await streamedRes.stream.bytesToString();

        if (streamedRes.statusCode == 201) return;
        if (streamedRes.statusCode == 422) {
          // Asset already partially exists from previous attempt
          throw CloudUnpackException('ملف الرفع مكرر في الجلسة (422) — أعد المحاولة من جديد.');
        }
        throw CloudUnpackException('فشل رفع APK (${streamedRes.statusCode}): ${_errMsg(body)}');
      } on SocketException catch (e) {
        if (attempt == maxAttempts) {
          throw CloudUnpackException(
            'انقطع الاتصال أثناء الرفع (${e.message}). أبقِ التطبيق مفتوحاً أثناء الرفع وجرّب مرة أخرى.',
          );
        }
      } on http.ClientException catch (e) {
        if (attempt == maxAttempts) {
          throw CloudUnpackException(
            'انقطع الاتصال أثناء الرفع (${e.message}). أبقِ التطبيق مفتوحاً أثناء الرفع وجرّب مرة أخرى.',
          );
        }
      }
    }
  }

  Future<UnpackResult> unpackApk({
    required String owner,
    required String repo,
    required File apkFile,
    required String fileName,
    required void Function(String msg) onLog,
    void Function(int runId, String tag, String appName)? onRunStarted,
    bool slimBeforeUpload = true,
  }) async {
    await ensureRepoAndWorkflow(owner: owner, repo: repo, onLog: onLog);

    final uploadFile = await _prepareUploadApk(apkFile, slimBeforeUpload, onLog);
    final isTempSlim = uploadFile.path != apkFile.path;

    final ts = DateTime.now().millisecondsSinceEpoch;
    final tag = 'job-$ts';
    final safeAsset = fileName
        .replaceAll(RegExp(r'[^\w.\-]+'), '_')
        .replaceAll(RegExp(r'_+'), '_');
    final assetName = safeAsset.toLowerCase().endsWith('.apk') ? safeAsset : '$safeAsset.apk';
    final appName = fileName.replaceAll(RegExp(r'\.(apk|zip)$', caseSensitive: false), '');

    try {
      onLog('إنشاء جلسة رفع مؤقتة...');
      final relRes = await http.post(
        Uri.parse('$_api/repos/$owner/$repo/releases'),
        headers: {..._headers, 'Content-Type': 'application/json'},
        body: jsonEncode({
          'tag_name': tag,
          'name': 'Unpack $appName',
          'prerelease': true,
        }),
      );
      if (relRes.statusCode != 201) {
        throw CloudUnpackException('تعذّر إنشاء جلسة الرفع (${relRes.statusCode}): ${_errMsg(relRes.body)}');
      }
      final relData = jsonDecode(relRes.body) as Map<String, dynamic>;
      final rawUpload = (relData['upload_url'] ?? '').toString();
      final uploadBase = rawUpload.split('{').first;
      final uploadUri = Uri.parse('$uploadBase?name=${Uri.encodeQueryComponent(assetName)}');

      final fileLen = await uploadFile.length();
      onLog('رفع ملف APK إلى السحابة (${_fmtSize(fileLen)})... أبقِ التطبيق مفتوحاً.');
      await _uploadAssetWithRetry(uploadUri: uploadUri, file: uploadFile, onLog: onLog);

      onLog('تشغيل التحليل السحابي (apktool + jadx)...');
      final dispatchTime = DateTime.now().toUtc().subtract(const Duration(seconds: 5));
      final dispatchRes = await http.post(
        Uri.parse('$_api/repos/$owner/$repo/actions/workflows/unpack.yml/dispatches'),
        headers: {..._headers, 'Content-Type': 'application/json'},
        body: jsonEncode({
          'ref': await _defaultBranch(owner, repo),
          'inputs': {
            'tag': tag,
            'asset_name': assetName,
            'app_name': appName,
          },
        }),
      );
      if (dispatchRes.statusCode != 204) {
        throw CloudUnpackException('تعذّر تشغيل GitHub Actions (${dispatchRes.statusCode}): ${_errMsg(dispatchRes.body)}');
      }

      final runId = await _waitForRunId(owner, repo, dispatchTime, onLog);
      onRunStarted?.call(runId, tag, appName);
      onLog('تم بدء التشغيل #$runId — جاري الفك والتحليل...');
      await _pollRun(owner, repo, runId, onLog);

      onLog('تحميل ملف blueprint.zip...');
      final bpBytes = await _downloadReleaseBlueprint(owner, repo, tag);
      await _deleteReleaseQuietly(owner, repo, tag);

      final dir = await getTemporaryDirectory();
      final safeBase = appName
          .replaceAll(RegExp(r'[^\w\u0600-\u06FF\-]+'), '_')
          .replaceAll(RegExp(r'_+'), '_')
          .trim();
      final innerZip = File('${dir.path}/${safeBase.isEmpty ? 'app' : safeBase}_blueprint.zip');
      await innerZip.writeAsBytes(bpBytes, flush: true);
      final innerArchive = ZipDecoder().decodeBytes(bpBytes, verify: false);

      String promptTxt = '';
      String reportMd = '';
      for (final f in innerArchive.files) {
        if (!f.isFile) continue;
        if (f.name == 'PROMPT.txt' && f.content is List<int>) {
          promptTxt = utf8.decode(f.content as List<int>, allowMalformed: true);
        } else if (f.name == 'REPORT.md' && f.content is List<int>) {
          reportMd = utf8.decode(f.content as List<int>, allowMalformed: true);
        }
      }

      return UnpackResult(
        zipFile: innerZip,
        promptTxt: promptTxt,
        reportMd: reportMd,
        entryCount: innerArchive.files.where((f) => f.isFile).length,
      );
    } finally {
      if (isTempSlim) {
        try {
          if (await uploadFile.exists()) await uploadFile.delete();
        } catch (_) {}
      }
    }
  }

  /// يستكمل متابعة وتحميل تشغيل سبق بدؤه على GitHub Actions (بعد إغلاق التطبيق أو إعادة فتحه).
  Future<UnpackResult> resumeRun({
    required String owner,
    required String repo,
    required int runId,
    required String tag,
    required String appName,
    required void Function(String msg) onLog,
  }) async {
    onLog('استئناف متابعة التشغيل #$runId...');
    await _pollRun(owner, repo, runId, onLog);

    onLog('تحميل ملف blueprint.zip...');
    final bpBytes = await _downloadReleaseBlueprint(owner, repo, tag);
    await _deleteReleaseQuietly(owner, repo, tag);

    final dir = await getTemporaryDirectory();
    final safeBase = appName
        .replaceAll(RegExp(r'[^\w\u0600-\u06FF\-]+'), '_')
        .replaceAll(RegExp(r'_+'), '_')
        .trim();
    final innerZip = File('${dir.path}/${safeBase.isEmpty ? 'app' : safeBase}_blueprint.zip');
    await innerZip.writeAsBytes(bpBytes, flush: true);
    final innerArchive = ZipDecoder().decodeBytes(bpBytes, verify: false);

    String promptTxt = '';
    String reportMd = '';
    for (final f in innerArchive.files) {
      if (!f.isFile) continue;
      if (f.name == 'PROMPT.txt' && f.content is List<int>) {
        promptTxt = utf8.decode(f.content as List<int>, allowMalformed: true);
      } else if (f.name == 'REPORT.md' && f.content is List<int>) {
        reportMd = utf8.decode(f.content as List<int>, allowMalformed: true);
      }
    }

    return UnpackResult(
      zipFile: innerZip,
      promptTxt: promptTxt,
      reportMd: reportMd,
      entryCount: innerArchive.files.where((f) => f.isFile).length,
    );
  }

  Future<String> _defaultBranch(String owner, String repo) async {
    final res = await http.get(Uri.parse('$_api/repos/$owner/$repo'), headers: _headers);
    if (res.statusCode == 200) {
      final data = jsonDecode(res.body) as Map<String, dynamic>;
      final b = (data['default_branch'] ?? 'main').toString();
      if (b.isNotEmpty) return b;
    }
    return 'main';
  }

  Future<int> _waitForRunId(
    String owner,
    String repo,
    DateTime since,
    void Function(String msg) onLog,
  ) async {
    for (var i = 0; i < 18; i++) {
      await Future<void>.delayed(const Duration(seconds: 4));
      http.Response res;
      try {
        res = await http.get(
          Uri.parse('$_api/repos/$owner/$repo/actions/runs?event=workflow_dispatch&per_page=5'),
          headers: _headers,
        );
      } catch (_) {
        continue;
      }
      if (res.statusCode != 200) continue;
      final data = jsonDecode(res.body) as Map<String, dynamic>;
      final runs = (data['workflow_runs'] as List<dynamic>? ?? []);
      for (final raw in runs) {
        final r = raw as Map<String, dynamic>;
        final createdStr = (r['created_at'] ?? '').toString();
        final created = DateTime.tryParse(createdStr)?.toUtc();
        if (created != null && created.isAfter(since)) {
          return (r['id'] as num).toInt();
        }
      }
      if (i == 4) onLog('في انتظار بدء GitHub Actions...');
    }
    throw const CloudUnpackException('لم يظهر تشغيل GitHub Actions في الوقت المتوقع.');
  }

  Future<void> _pollRun(
    String owner,
    String repo,
    int runId,
    void Function(String msg) onLog,
  ) async {
    for (var i = 0; i < 120; i++) {
      await Future<void>.delayed(const Duration(seconds: 6));
      http.Response res;
      try {
        res = await http.get(
          Uri.parse('$_api/repos/$owner/$repo/actions/runs/$runId'),
          headers: _headers,
        );
      } catch (_) {
        if (i % 3 == 0) {
          onLog('انقطاع مؤقت في الشبكة — إعادة المحاولة تلقائياً...');
        }
        continue;
      }
      if (res.statusCode != 200) continue;
      final r = jsonDecode(res.body) as Map<String, dynamic>;
      final status = (r['status'] ?? '').toString();
      final conclusion = (r['conclusion'] ?? '').toString();

      if (status == 'completed') {
        if (conclusion == 'success') return;
        final failedStep = await _findFailedStep(owner, repo, runId);
        final detail = failedStep != null ? ' في خطوة "$failedStep"' : '';
        throw CloudUnpackException('فشل التحليل السحابي$detail (الحالة: $conclusion، تشغيل #$runId).');
      }
      if (i % 3 == 0) {
        final label = status == 'in_progress' ? 'جاري فك APK بـ apktool وjadx...' : 'في انتظار السيرفر...';
        onLog('$label (${(i + 1) * 6}ث)');
      }
    }
    throw const CloudUnpackException('انتهت مهلة الانتظار لتحليل الملف.');
  }

  Future<String?> _findFailedStep(String owner, String repo, int runId) async {
    try {
      final res = await http.get(
        Uri.parse('$_api/repos/$owner/$repo/actions/runs/$runId/jobs'),
        headers: _headers,
      );
      if (res.statusCode != 200) return null;
      final data = jsonDecode(res.body) as Map<String, dynamic>;
      final jobs = (data['jobs'] as List<dynamic>? ?? []);
      for (final j in jobs) {
        final steps = ((j as Map<String, dynamic>)['steps'] as List<dynamic>? ?? []);
        for (final s in steps) {
          final sm = s as Map<String, dynamic>;
          if (sm['conclusion'] == 'failure') {
            return sm['name']?.toString();
          }
        }
      }
    } catch (_) {}
    return null;
  }

  Future<Uint8List> _downloadReleaseBlueprint(String owner, String repo, String tag) async {
    final res = await http.get(
      Uri.parse('$_api/repos/$owner/$repo/releases/tags/$tag'),
      headers: _headers,
    );
    if (res.statusCode != 200) {
      throw CloudUnpackException('تعذّر قراءة مخرجات الجلسة (${res.statusCode}).');
    }
    final data = jsonDecode(res.body) as Map<String, dynamic>;
    final assets = (data['assets'] as List<dynamic>? ?? []);
    Map<String, dynamic>? target;
    for (final raw in assets) {
      final a = raw as Map<String, dynamic>;
      if ((a['name'] ?? '').toString() == 'blueprint.zip') {
        target = a;
        break;
      }
    }
    if (target == null) {
      throw const CloudUnpackException('لم يُرفق السيرفر ملف blueprint.zip في الجلسة.');
    }
    final assetUrl = (target['url'] ?? '').toString();
    final dl = await http.get(
      Uri.parse(assetUrl),
      headers: {
        'Authorization': 'Bearer $_token',
        'Accept': 'application/octet-stream',
        'X-GitHub-Api-Version': '2022-11-28',
      },
    );
    if (dl.statusCode != 200) {
      throw CloudUnpackException('فشل تحميل blueprint.zip (${dl.statusCode}).');
    }
    return dl.bodyBytes;
  }

  Future<void> _deleteReleaseQuietly(String owner, String repo, String tag) async {
    try {
      final res = await http.get(
        Uri.parse('$_api/repos/$owner/$repo/releases/tags/$tag'),
        headers: _headers,
      );
      if (res.statusCode != 200) return;
      final data = jsonDecode(res.body) as Map<String, dynamic>;
      final id = data['id'];
      if (id != null) {
        await http.delete(Uri.parse('$_api/repos/$owner/$repo/releases/$id'), headers: _headers);
      }
      await http.delete(Uri.parse('$_api/repos/$owner/$repo/git/refs/tags/$tag'), headers: _headers);
    } catch (_) {}
  }

  String _errMsg(String body) {
    try {
      final m = jsonDecode(body) as Map<String, dynamic>;
      return (m['message'] ?? '').toString();
    } catch (_) {
      return body.length > 120 ? body.substring(0, 120) : body;
    }
  }

  String _fmtSize(int bytes) {
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(0)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
}
