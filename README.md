# محوّل APK السحابي (`apk_to_zip_cloud`)

تطبيق Flutter مستقل تماماً عن مصنع التطبيقات (يعمل من الهاتف أولاً):
1. ارفع هذا المشروع في **قسم البناء العادي (APK)** داخل المصنع وثبّته على هاتفك.
2. افتح إعدادات GitHub داخل التطبيق وأدخل **Personal Access Token** (بصلاحيتي `repo` و`workflow`) مرة واحدة.
3. اختر أي ملف `.apk` واضغط **«فك وتحليل سحابي»**:
   - ينشئ التطبيق مستودعاً خاصاً (`apk-unpack-lab`) تلقائياً ويرفع ملف التشغيل `.github/workflows/unpack.yml`.
   - يرفع الـ APK كـ Release Asset مؤقت (يدعم الملفات الكبيرة).
   - يشغّل **`apktool` + `jadx`** على GitHub Actions ويُنشئ `blueprint.zip` منظماً يحتوي:
     - `AndroidManifest.xml` (مقروء نصياً بالكامل)
     - `decoded_values/` (`strings.xml`, `colors.xml`, `styles.xml`)
     - `assets/` (الأصول الحقيقية حتى 25MB)
     - `jadx_classes.txt` (قائمة الكلاسات والشاشات الحقيقية)
     - `REPORT.md`
     - `PROMPT.txt` (جاهز للنسخ واللصق في **قسم الفكرة** بالمصنع)
   - يحذف الملف المؤقت تلقائياً بعد الانتهاء.
