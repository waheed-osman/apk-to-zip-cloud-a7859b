/// قوالب GitHub Actions وسكربت توليد برومبت تفصيلي حقيقي لقسم «من فكرة» في المصنع.
class WorkflowTemplates {
  static const String workflowPath = '.github/workflows/unpack_apk.yml';
  static const String packScriptPath = 'scripts/pack_blueprint.py';

  static const String workflowYml = r'''name: Unpack APK to Prompt

on:
  workflow_dispatch:
    inputs:
      release_tag:
        description: 'Release tag holding uploaded APK asset'
        required: true
        type: string
      apk_asset_name:
        description: 'Asset filename inside the release'
        required: true
        type: string
      app_name:
        description: 'Display name of the app'
        required: true
        type: string

permissions:
  contents: write

jobs:
  unpack:
    runs-on: ubuntu-latest
    timeout-minutes: 25
    steps:
      - name: Checkout repository
        uses: actions/checkout@v4

      - name: Setup Java 17
        uses: actions/setup-java@v4
        with:
          distribution: 'temurin'
          java-version: '17'

      - name: Install apktool and jadx
        run: |
          sudo apt-get update -y
          sudo apt-get install -y curl jq python3 unzip
          mkdir -p /tmp/tools
          APKTOOL_VER="$(curl -fsSL https://api.github.com/repos/iBotPeaches/Apktool/releases/latest | jq -r '.tag_name' | sed 's/^v//')"
          if [ -z "$APKTOOL_VER" ] || [ "$APKTOOL_VER" = "null" ]; then
            APKTOOL_VER="2.11.1"
          fi
          curl -fsSL -o /tmp/tools/apktool.jar \
            "https://github.com/iBotPeaches/Apktool/releases/download/v${APKTOOL_VER}/apktool_${APKTOOL_VER}.jar"
          printf '#!/bin/sh\nexec java -jar /tmp/tools/apktool.jar "$@"\n' | sudo tee /usr/local/bin/apktool > /dev/null
          sudo chmod +x /usr/local/bin/apktool
          apktool --version

          JADX_URL="$(curl -fsSL https://api.github.com/repos/skylot/jadx/releases/latest | jq -r '.assets[] | select(.name | test("^jadx-[0-9].*\\.zip$")) | .browser_download_url' | head -n 1)"
          if [ -z "$JADX_URL" ] || [ "$JADX_URL" = "null" ]; then
            JADX_URL="https://github.com/skylot/jadx/releases/download/v1.5.1/jadx-1.5.1.zip"
          fi
          curl -fsSL -o /tmp/tools/jadx.zip "$JADX_URL"
          mkdir -p /tmp/jadx
          unzip -q /tmp/tools/jadx.zip -d /tmp/jadx
          sudo ln -sf /tmp/jadx/bin/jadx /usr/local/bin/jadx
          jadx --version

      - name: Download APK from release asset
        env:
          GH_TOKEN: ${{ github.token }}
        run: |
          mkdir -p /tmp/work
          RELEASE_JSON="$(curl -fsSL \
            -H "Authorization: Bearer $GH_TOKEN" \
            -H "Accept: application/vnd.github+json" \
            "https://api.github.com/repos/${{ github.repository }}/releases/tags/${{ inputs.release_tag }}")"
          ASSET_URL="$(echo "$RELEASE_JSON" | jq -r --arg n "${{ inputs.apk_asset_name }}" '.assets[] | select(.name == $n) | .url' | head -n 1)"
          if [ -z "$ASSET_URL" ] || [ "$ASSET_URL" = "null" ]; then
            echo "APK asset not found: ${{ inputs.apk_asset_name }}"
            exit 1
          fi
          echo "ASSET_URL=$ASSET_URL" >> "$GITHUB_ENV"
          ASSET_ID="$(echo "$RELEASE_JSON" | jq -r --arg n "${{ inputs.apk_asset_name }}" '.assets[] | select(.name == $n) | .id' | head -n 1)"
          echo "APK_ASSET_ID=$ASSET_ID" >> "$GITHUB_ENV"
          curl -fsSL \
            -H "Authorization: Bearer $GH_TOKEN" \
            -H "Accept: application/octet-stream" \
            -L "$ASSET_URL" \
            -o /tmp/work/input.apk
          ls -lh /tmp/work/input.apk

      - name: Decode resources and manifest with apktool
        run: |
          mkdir -p /tmp/work/decoded
          apktool d -f -s -o /tmp/work/decoded /tmp/work/input.apk

      - name: Scan class names with jadx (fast list)
        continue-on-error: true
        run: |
          mkdir -p /tmp/work/jadx_out /tmp/work/meta
          jadx --no-res --no-imports -d /tmp/work/jadx_out /tmp/work/input.apk || true
          if [ -d /tmp/work/jadx_out/sources ]; then
            find /tmp/work/jadx_out/sources -type f -name '*.java' | sed 's|^/tmp/work/jadx_out/sources/||' | sort > /tmp/work/meta/jadx_classes.txt
          else
            touch /tmp/work/meta/jadx_classes.txt
          fi
          wc -l /tmp/work/meta/jadx_classes.txt

      - name: Generate detailed PROMPT.txt and REPORT.md
        run: |
          python3 scripts/pack_blueprint.py \
            /tmp/work/decoded \
            /tmp/work/meta \
            /tmp/work/blueprint.zip \
            "${{ inputs.app_name }}"
          ls -lh /tmp/work/blueprint.zip

      - name: Upload blueprint.zip to release asset
        env:
          GH_TOKEN: ${{ github.token }}
        run: |
          RELEASE_ID="$(curl -fsSL \
            -H "Authorization: Bearer $GH_TOKEN" \
            -H "Accept: application/vnd.github+json" \
            "https://api.github.com/repos/${{ github.repository }}/releases/tags/${{ inputs.release_tag }}" | jq -r '.id')"
          curl -fsSL -X POST \
            -H "Authorization: Bearer $GH_TOKEN" \
            -H "Content-Type: application/zip" \
            --data-binary @/tmp/work/blueprint.zip \
            "https://uploads.github.com/repos/${{ github.repository }}/releases/${RELEASE_ID}/assets?name=blueprint.zip" > /tmp/upload_res.json
          jq -r '{id, name, size}' /tmp/upload_res.json

          if [ -n "${APK_ASSET_ID:-}" ] && [ "$APK_ASSET_ID" != "null" ]; then
            curl -fsSL -X DELETE \
              -H "Authorization: Bearer $GH_TOKEN" \
              -H "Accept: application/vnd.github+json" \
              "https://api.github.com/repos/${{ github.repository }}/releases/assets/${APK_ASSET_ID}" || true
          fi
''';

  static const String packBlueprintPy = r'''import os
import re
import sys
import zipfile
import xml.etree.ElementTree as ET
from collections import Counter

# تصفية أنشطة الإعلانات والفوترة والنظام حتى لا تلوّث PROMPT.txt أو REPORT.md
NOISE_ACTIVITY_RE = re.compile(
    r'(?:ProxyBilling|AdActivity|AudienceNetwork|OutOfContextTesting|SignInHub|'
    r'GoogleApiActivity|HiddenActivity|IdentityCredential|Trampoline|HsdpShim|'
    r'ActionTrampoline|InvisibleActionTrampoline|NotificationHandler|WebViewActivity|'
    r'CaptureActivity)',
    re.I,
)

# تصفية ألوان النظام الافتراضية ومكتبات الإعلانات
NOISE_COLOR_SUBSTRS = (
    'abc_',
    'gnt_',
    'material_grey',
    'material_deep_teal',
    'ripple_',
    'dismiss_icon',
    'button_material',
    'primary_text_',
    'secondary_text_',
    'switch_thumb_',
    'switch_track_',
    'tooltip_background_',
    'error_color_material',
    'call_notification_',
    'notification_',
    'common_google_',
    'design_',
    'mtrl_',
    'browser_actions_',
    'zxing_',
    'ucrop_',
    'exo_',
    'applovin_',
    'mbridge_',
    'facebook_',
    'fb_',
    'vungle_',
    'ironsource_',
    'unity_',
)

NOISE_COLOR_EXACT = {
    'background_dark',
    'background_light',
    'white',
    'black',
    'transparent',
}

# خريطة ترجمة الأذونات إلى وظائف حقيقية في البرومبت
PERM_FEATURES = {
    'SCHEDULE_EXACT_ALARM': 'جدولة تنبيهات/مواعيد دقيقة في وقت محدد (مثل الأذان أو التذكيرات).',
    'USE_EXACT_ALARM': 'تنبيهات دقيقة مرتبطة بالوقت الفعلي.',
    'POST_NOTIFICATIONS': 'إشعارات محلية واضحة لتنبيه المستخدم بالمواعيد والتذكيرات.',
    'FOREGROUND_SERVICE_MEDIA_PLAYBACK': 'تشغيل صوتيات أو أذان في الخلفية.',
    'RECORD_AUDIO': 'ميزة اختيارية للتسجيل أو التفاعل الصوتي.',
    'ACCESS_FINE_LOCATION': 'تحديد الموقع لحساب المواقيت أو البيانات المحلية بدقة.',
    'ACCESS_COARSE_LOCATION': 'تحديد المدينة/المنطقة التقريبية تلقائياً.',
    'VIBRATE': 'اهتزاز خفيف مع التنبيهات والتفاعلات.',
    'RECEIVE_BOOT_COMPLETED': 'إعادة جدولة التنبيهات تلقائياً بعد إعادة تشغيل الهاتف.',
}

# رصد أقسام وميزات التطبيق من أسماء مجلدات assets/flutter_assets/assets/
FEATURE_KEYWORDS = [
    (re.compile(r'salat|prayer|adhan|azan|salah', re.I), 'مواقيت الصلاة والأذان مع عداد تنازلي للصلاة القادمة وإعدادات التنبيه'),
    (re.compile(r'quran|mushaf|surah|ayah|tafsir', re.I), 'قسم القرآن الكريم أو القراءة والتلاوة مع فهرس وبحث'),
    (re.compile(r'hadith|hadeeth|sunnah', re.I), 'مكتبة الأحاديث النبوية مع بحث وتصنيفات وإمكانية الحفظ للمفضلة'),
    (re.compile(r'azkar|adhkar|dua|dhikr|tasbih|sebha', re.I), 'الأذكار والأدعية والسبحة الإلكترونية بتتبع يومي للعدّاد'),
    (re.compile(r'qibla|compass', re.I), 'اتجاه القبلة'),
    (re.compile(r'calendar|hijri|roznama|date|event', re.I), 'التقويم الهجري والميلادي والمناسبات والأيام المهمة'),
    (re.compile(r'game|puzzle|quiz|trivia|word_search|plumber|parking|treasure', re.I), 'قسم الألعاب والتحديات التفاعلية البسيطة (اختر لعبة أو لعبتين فعليتين مكتملتين)'),
    (re.compile(r'book_mark|bookmark|fav|saved', re.I), 'المحفوظات والإشارات المرجعية للوصول السريع للعناصر المفضلة'),
    (re.compile(r'audio|sound|mp3|voice|radio', re.I), 'تشغيل مقاطع صوتية مع تحكم بالبدء والإيقاف'),
    (re.compile(r'weather|forecast', re.I), 'حالة الطقس والمناخ'),
    (re.compile(r'note|todo|task|diary|journal', re.I), 'الملاحظات والمهام اليومية مع الحفظ المحلي'),
    (re.compile(r'news|article|blog|story|stories', re.I), 'مقالات أو قصص مصنفة قابلة للبحث والقراءة'),
    (re.compile(r'calc|converter|finance|currency|budget', re.I), 'أدوات حسابية أو تحويلات عملية'),
    (re.compile(r'map|location|place|store|shop|cart|product', re.I), 'عرض قوائم عناصر/أماكن مع بحث وتصفية'),
]

# استبعاد أسماء مجلدات النظام/غير المفيدة
NOISE_FOLDER_PARTS = {
    'assets', 'flutter_assets', 'dexopt', 'images', 'img', 'icons', 'svg',
    'png', 'jpg', 'fonts', 'data', 'raw', 'res', 'drawable', 'lottie',
    'animations', 'common', 'ui', 'bg', 'backgrounds', 'logos', 'logo',
    'webkit', 'mlkit', 'google', 'firebase', 'admob',
}

def read_text(path):
    try:
        with open(path, 'r', encoding='utf-8', errors='replace') as f:
            return f.read()
    except Exception:
        return ''

def safe_pkg_slug(raw):
    slug = re.sub(r'[^a-z0-9_]+', '_', (raw or 'app').lower()).strip('_')
    slug = re.sub(r'_+', '_', slug)
    if not slug or slug[0].isdigit() or slug in ('base', 'app', 'flutter', 'dart'):
        slug = 'extracted_app'
    return slug[:30]

def humanize_folder(path_str):
    parts = [p for p in path_str.replace('\\', '/').split('/') if p]
    cleaned = []
    for p in parts:
        pl = p.lower()
        if pl in ('assets', 'flutter_assets', 'dexopt', 'svg', 'data', 'images', 'fonts'):
            continue
        cleaned.append(re.sub(r'^\d+_', '', p).replace('_', ' ').strip())
    return ' / '.join(c for c in cleaned if c)

def extract_asset_groups(assets_list):
    """استخراج المجلدات الدالّة على ميزات حقيقية وعدد ملفات كل مجلد."""
    group_counts = Counter()
    for rel in assets_list:
        norm = rel.replace('\\', '/')
        if norm.startswith('assets/dexopt/'):
            continue
        if norm.startswith('assets/flutter_assets/fonts/'):
            continue
        if norm.startswith('assets/flutter_assets/assets/'):
            sub = norm[len('assets/flutter_assets/assets/'):]
        elif norm.startswith('assets/flutter_assets/'):
            sub = norm[len('assets/flutter_assets/'):]
        elif norm.startswith('assets/'):
            sub = norm[len('assets/'):]
        else:
            continue

        parts = sub.split('/')
        if len(parts) <= 1:
            continue
        # نلتقط أول مستويين أو ثلاثة (مثال: SVG/games/12_word_search أو Data/Hadith أو Salat)
        depth = 3 if parts[0].lower() in ('svg', 'data', 'images', 'audio') and len(parts) >= 3 else min(2, len(parts) - 1)
        group = '/'.join(parts[:depth])
        group_counts[group] += 1
    return group_counts

def infer_features(group_counts, real_activities, permissions):
    joined_signals = list(group_counts.keys()) + real_activities
    found = []
    seen_labels = set()
    for rx, desc in FEATURE_KEYWORDS:
        if any(rx.search(s) for s in joined_signals):
            if desc not in seen_labels:
                seen_labels.add(desc)
                found.append(desc)
    if not found:
        # fallback من أسماء المجلدات نفسها
        for grp, cnt in group_counts.most_common(6):
            label = humanize_folder(grp)
            if label and label.lower() not in NOISE_FOLDER_PARTS and cnt >= 1:
                found.append(f'قسم {label} ({cnt} ملف أصول مرجعي)')
    return found[:6]

def build_suggested_tabs(features, permissions):
    tabs = ['الرئيسية (ملخص اليوم أو أهم المعلومات السريعة وأزرار التنقل السريع)']
    joined = ' '.join(features)
    if 'مواقيت الصلاة' in joined or 'التقويم' in joined or 'SCHEDULE_EXACT_ALARM' in permissions:
        tabs.append('المواقيت والتقويم (مواعيد أو أحداث اليوم مع تنبيهات محلية واضحة وإعدادات تذكير)')
    if 'الأحاديث' in joined or 'القرآن' in joined or 'الأذكار' in joined or 'مقالات' in joined:
        tabs.append('المحتوى والمكتبة (قائمة مصنفة مع بحث فوري وزر إضافة إلى المفضلة)')
    if 'الألعاب' in joined:
        tabs.append('الألعاب (لعبة أو لعبتان حقيقيتان قابلتان للعب فعلياً بحفظ أفضل نتيجة محلياً)')
    elif 'المحفوظات' in joined:
        tabs.append('المفضلة (عرض وإدارة العناصر المحفوظة محلياً عبر SharedPreferences)')
    if len(tabs) < 3:
        tabs.append('الأقسام (تصفح المحتوى الأساسي مع بحث وتصفية فعلية)')
    if len(tabs) < 4:
        tabs.append('الإعدادات والمفضلة (المفضلة، إعدادات التنبيهات، الوضع الداكن، وتخصيص الخط)')
    return tabs[:4]

def main():
    decoded_dir, meta_dir, out_zip, app_name = sys.argv[1:5]
    manifest_path = os.path.join(decoded_dir, 'AndroidManifest.xml')
    manifest_text = read_text(manifest_path)

    pkg = 'غير محدد'
    m = re.search(r'package="([^"]+)"', manifest_text)
    if m:
        pkg = m.group(1)

    all_activities = []
    real_activities = []
    for am in re.finditer(r'<activity[^>]*android:name="([^"]+)"', manifest_text):
        full = am.group(1)
        short = full.split('.')[-1]
        if short and short not in all_activities:
            all_activities.append(short)
            if not NOISE_ACTIVITY_RE.search(full):
                real_activities.append(short)

    permissions = []
    for pm in re.finditer(r'<uses-permission[^>]*android:name="([^"]+)"', manifest_text):
        perm = pm.group(1).split('.')[-1]
        if perm and perm not in permissions:
            permissions.append(perm)

    strings_ar = []
    brand_colors = []
    for val_dir_name in ('values-ar', 'values'):
        vdir = os.path.join(decoded_dir, 'res', val_dir_name)
        if not os.path.isdir(vdir):
            continue
        sp = os.path.join(vdir, 'strings.xml')
        if os.path.isfile(sp):
            try:
                root = ET.fromstring(read_text(sp))
                for el in root.findall('string'):
                    txt = (el.text or '').strip()
                    if not txt or len(txt) > 55:
                        continue
                    if any(b in txt.lower() for b in ('google', 'firebase', 'admob', 'http://', 'https://', '%s', '%d')):
                        continue
                    if val_dir_name == 'values-ar' or re.search(r'[\u0600-\u06FF]', txt):
                        if txt not in strings_ar:
                            strings_ar.append(txt)
            except Exception:
                pass
        cp = os.path.join(vdir, 'colors.xml')
        if os.path.isfile(cp) and not brand_colors:
            try:
                root = ET.fromstring(read_text(cp))
                for el in root.findall('color'):
                    name = el.attrib.get('name', '').strip()
                    nl = name.lower()
                    if not name or nl in NOISE_COLOR_EXACT or any(k in nl for k in NOISE_COLOR_SUBSTRS):
                        continue
                    val = (el.text or '').strip()
                    if val.startswith('#') and len(brand_colors) < 12:
                        brand_colors.append(f'{name}: {val}')
            except Exception:
                pass

    classes_path = os.path.join(meta_dir, 'jadx_classes.txt')
    all_classes = [l.strip() for l in read_text(classes_path).splitlines() if l.strip()]
    interesting_classes = [
        c for c in all_classes
        if not c.startswith(('android/', 'androidx/', 'kotlin/', 'kotlinx/', 'com/google/', 'java/', 'javax/', 'okhttp3/', 'retrofit2/'))
    ]

    assets_list = []
    fonts_list = []
    assets_dir = os.path.join(decoded_dir, 'assets')
    if os.path.isdir(assets_dir):
        for root, _, files in os.walk(assets_dir):
            for fn in sorted(files):
                rel = os.path.relpath(os.path.join(root, fn), decoded_dir).replace('\\', '/')
                assets_list.append(rel)
                if fn.lower().endswith(('.ttf', '.otf')):
                    fonts_list.append(fn)

    group_counts = extract_asset_groups(assets_list)
    features = infer_features(group_counts, real_activities, permissions)
    suggested_tabs = build_suggested_tabs(features, permissions)

    perm_notes = [PERM_FEATURES[p] for p in permissions if p in PERM_FEATURES]

    pkg_slug = safe_pkg_slug(pkg.split('.')[-1] if pkg != 'غير محدد' else app_name)
    display_name = app_name if app_name and app_name.lower() != 'base' else pkg_slug
    summary_activities = real_activities if real_activities else all_activities[:8]

    # ---------- بناء PROMPT.txt التفصيلي الجاهز للصق المباشر في قسم «من فكرة» ----------
    prompt = [
        f'ابنِ تطبيق Flutter عربي كامل الاتجاه RTL بتصميم Material 3 أنيق مستوحى من "{display_name}" (الحزمة المرجعية: {pkg}).',
        '',
        '### 1) الفكرة والمزايا الفعلية المستخلصة من التطبيق الأصلي:',
    ]
    if features:
        for feat in features:
            prompt.append(f'- {feat}.')
    else:
        prompt.append('- تطبيق عملي منظم متعدد الأقسام ببيانات عربية واضحة وحفظ محلي.')

    prompt.extend([
        '',
        '### 2) هيكل الشاشات المطلوب (شريط تنقل سفلي من 4 تبويبات فقط كحد أقصى):',
    ])
    for i, t in enumerate(suggested_tabs, 1):
        prompt.append(f'{i}. {t}.')

    if perm_notes:
        prompt.extend([
            '',
            '### 3) قدرات وتفاعلات مطلوبة:',
        ])
        for pn in perm_notes[:5]:
            prompt.append(f'- {pn}')

    prompt.extend([
        '',
        '### 4) الهوية البصرية والتصميم:',
    ])
    if brand_colors:
        prompt.append(f'- ألوان الهوية المستخرجة: {" | ".join(brand_colors[:6])}.')
    else:
        prompt.append('- استخدم لوحة ألوان هادئة ومتناسقة Material 3 (أخضر زمردي داكن مع خلفية فاتحة مريحة للعين) ودعم الوضع الداكن.')
    if fonts_list:
        clean_fonts = sorted(set(fn.split('-')[0].replace('.ttf', '').replace('.otf', '') for fn in fonts_list if 'MaterialIcons' not in fn))
        if clean_fonts:
            prompt.append(f'- طابع خطي مناسب للواجهة العربية (مثل: {", ".join(clean_fonts[:4])}).')

    if strings_ar:
        prompt.extend([
            '',
            '### 5) مصطلحات وعناوين عربية مرجعية من التطبيق:',
            ' | '.join(strings_ar[:20]),
        ])

    prompt.extend([
        '',
        '### قواعد إلزامية صارمة:',
        '- لا تضع أكثر من 4 تبويبات في شريط التنقل السفلي.',
        '- كل شاشة وكل زر يجب أن يؤدي وظيفة حقيقية ببيانات مدمجة واضحة وحفظ محلي (SharedPreferences عند الحاجة).',
        '- ممنوع تماماً: نوافذ AlertDialog فارغة أو وصفية، رسائل «قريباً» أو «جاري فتح»، ملف placeholder_screen.dart مشترك، أو عداد + / - وهمي.',
        '- يجب أن يبني المشروع مباشرة بدون أخطاء وبدون حزم غير ضرورية.',
    ])

    prompt_txt = '\n'.join(prompt).strip() + '\n'

    # ---------- بناء REPORT.md مختصر وواضح للمراجعة ----------
    report = [
        f'# تقرير تحليل APK: {display_name}',
        '',
        f'- **الحزمة:** `{pkg}`',
        f'- **الشاشات الحقيقية (بعد التصفية):** {len(real_activities)} من أصل {len(all_activities)} Activity',
        f'- **عدد الأصول داخل `assets/`:** {len(assets_list)}',
        f'- **عدد الخطوط:** {len(set(fonts_list))}',
        f'- **عدد كلاسات التطبيق (jadx):** {len(interesting_classes)}',
        '',
    ]
    if summary_activities:
        report.append('## الشاشات الحقيقية')
        report.extend(f'- `{a}`' for a in summary_activities[:20])
        report.append('')
    if group_counts:
        report.append('## أبرز مجلدات الميزات داخل الأصول (التي استُنتج منها البرومبت)')
        for grp, cnt in group_counts.most_common(25):
            report.append(f'- `{grp}` ({cnt} ملف)')
        report.append('')
    if brand_colors:
        report.append('## ألوان الهوية (بعد تصفية ألوان النظام)')
        report.extend(f'- `{c}`' for c in brand_colors)
        report.append('')
    if fonts_list:
        report.append('## الخطوط المرصودة')
        report.extend(f'- `{fn}`' for fn in sorted(set(fonts_list))[:25])
        report.append('')
    if permissions:
        report.append('## الأذونات (`uses-permission`)')
        report.extend(f'- `{p}`' for p in permissions[:30])
        report.append('')

    report_txt = '\n'.join(report) + '\n'

    index_lines = [
        f'# فهرس الأصول والخطوط ({len(assets_list)} ملف، {len(set(fonts_list))} خط)',
        '',
    ]
    if group_counts:
        index_lines.append('## ملخص المجلدات:')
        for grp, cnt in group_counts.most_common(60):
            index_lines.append(f'- {grp}: {cnt} ملف')
        index_lines.append('')
    if fonts_list:
        index_lines.append('## الخطوط:')
        index_lines.extend(sorted(set(fonts_list))[:50])
        index_lines.append('')
    if assets_list:
        index_lines.append('## عينة من الأصول (أول 200 مسار):')
        index_lines.extend(assets_list[:200])
        index_lines.append('')

    # مخرج خفيف جداً مخصص للبرومبت والتقرير فقط (3 ملفات فقط — بدون مشروع فارغ أو مئات الأصول)
    with zipfile.ZipFile(out_zip, 'w', zipfile.ZIP_DEFLATED) as zf:
        zf.writestr('PROMPT.txt', prompt_txt.encode('utf-8'))
        zf.writestr('REPORT.md', report_txt.encode('utf-8'))
        zf.writestr('ASSETS_INDEX.txt', '\n'.join(index_lines).encode('utf-8'))

if __name__ == '__main__':
    main()
''';
}
