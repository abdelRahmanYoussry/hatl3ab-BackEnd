# رفع الباك إند على Supabase Cloud

الشرح ده لعمل مشروع على supabase.com ورفع كل اللي في الريبو عليه. ونفس الخطوات بالظبط بتتعمل لمشروع **Dev** دلوقتي، ولمشروع **الإنتاج** قبل الإطلاق.

| المشروع | الغرض | الداتا |
|---|---|---|
| `hatl3ab-dev` | التجربة، وربط الموبايل أثناء التطوير | فيه الداتا التجريبية (`seed.sql`) |
| `hatl3ab-prod` (بعدين) | التطبيق الحقيقي | **مفيش Seed**. المحتوى بييجي من الـ Google Sheet بس |

---

## الجزء الأول: من الموقع (انت بتعمله)

### 1) الحساب
- ادخل [supabase.com](https://supabase.com) ← **Start your project**، وسجّل بالإيميل أو GitHub.

### 2) Organization لوحدها
- من فوق على الشمال، دوس على اسم الـ Organization ← **New organization**:
  - **Name:** `Hatl3ab`
  - **Type:** Company
  - **Plan:** Free
- **ليه Organization لوحدها؟** عشان وقت التسليم تضيف العميل **Owner**، وبعدين تخرج انت. والمشروع مايتنقلش من مكانه، ولا الـ URL أو الـ Keys بيتغيروا.

### 3) المشروع
- جوه الـ Organization ← **New project**:
  - **Name:** `hatl3ab-dev`
  - **Database Password:** دوس **Generate a password**، و**احفظه في مكان آمن** زي Password Manager. ده الباسورد بتاع الداتابيز، وهتحتاجه مرة واحدة في الربط. **ماتبعتهوش في شات ولا تحطه في الريبو.**
  - **Region:** `South Asia (Mumbai)`. **مايتغيرش بعد كده.**
- دوس **Create new project**، واستنى دقيقتين.

### 4) الـ Project Ref
- **Project Settings ← General ← Project ID**: ده كود من 20 حرف تقريبًا، زي `abcdefghijklmnopqrst`.
- وكمان موجود في لينك المشروع: `https://supabase.com/dashboard/project/<ref>`.

---

## الجزء التاني: الربط (أوامر في الـ Terminal)

نفّذهم من فولدر `hatl3ab-BackEnd`.

### 5) تسجيل دخول الـ CLI (انت بتعمله)
```powershell
npx supabase login
```
هيفتح المتصفح، فوافق. وده بيحفظ Token على جهازك بس.

### 6) ربط الريبو بالمشروع (انت بتعمله)
```powershell
npx supabase link --project-ref <ref>
```
هيسألك عن **باسورد الداتابيز** بتاع الخطوة 3.

---

## الجزء التالت: الرفع (ممكن أعمله أنا)

### 7) الداتابيز (الـ Migrations)
```powershell
npx supabase db push --remote --include-seed
```
- ⚠️ **لازم `--remote`**: نسخة الـ CLI دي بتشتغل على الـ Local لو مااتكتبش.
- بيعمل كل الجداول والـ Functions والـ RLS والـ Storage.
- `--include-seed` **في مشروع الـ Dev بس**، عشان يحط الداتا التجريبية. **في الإنتاج نشيلها.**

### 8) إعدادات الـ Auth
```powershell
npx supabase config diff
npx supabase config push
```
- بيرفع الإعدادات اللي في `config.toml`، وأهمها:
  - **من غير تأكيد إيميل.**
  - كلمة السر 8 حروف على الأقل وفيها أرقام وحروف.
  - **إيميل «نسيت كلمة السر» بكود 6 أرقام.**
- `config diff` بيوريك هيتغير إيه قبل ما يتغير.
- ⚠️ **قالب إيميل «نسيت كلمة السر»** مش بيترفع غير لما يبقى فيه **SMTP خاص** (أو خطة Pro). ولحد ما ده يحصل، `config push` بيفشل كله. فاحنا رفعنا باقي الإعدادات من نسخة من `config.toml` من غير قسم `[auth.email.template.recovery]`:
  `npx supabase config push --workdir <فولدر فيه supabase/config.toml من غير القالب> --remote=<ref>`
  وبعد ما الـ SMTP يتظبط، `config push` العادي هيشتغل.

### 9) الـ Edge Functions
```powershell
npx supabase functions deploy --remote
```
بيرفع: `delete-account`، و`content-publish`، و`verify-purchase` (لسه مش مكتمل).

### 10) كلمة سر النشر بتاعة الشيت
```powershell
npx supabase secrets set --remote CONTENT_PUBLISH_SECRET=<long-random-string>
```
- **اعمل واحدة جديدة لكل مشروع.**
- احفظها، عشان دي اللي هتتحط في «إعدادات الاتصال» في الشيت.

---

## الجزء الرابع: التأكد
- **Studio:** Table Editor هتلاقي فيه الجداول، وAuthentication ← Sign In / Providers هتلاقي **Confirm email = Off**.
- **Edge Functions:** هتلاقي الـ 3 functions.
- **التجربة:** تسجيل حساب، و`start_game`، والنشر من الشيت.

---

## ⚠️ ملاحظات
- **الإيميلات:** الـ SMTP اللي جاي مع Supabase مجاني، بس **بيبعت لأعضاء الـ Organization بس**، وبحد أقصى قليل في الساعة. فده كفاية للتجربة. **وقبل الإطلاق لازم SMTP حقيقي** (زي Resend)، وده بيتظبط في Authentication ← SMTP.
- **المشروع المجاني** بيقف (Pause) لو مااتستخدمش أسبوع، وبيرجع من الداشبورد بدوسة.
- **أي تعديل في الداتابيز بعد كده:** Migration جديدة، وبعدها `npx supabase db push --remote` (من غير `--include-seed` بعد أول مرة).
- **الـ Local مش راضي يشتغل وبيقول إن صورة (Image) زي `postgrest:v17.1` مش موجودة؟**
  - السبب: الـ CLI بياخد نسخ الخدمات من مشروع الـ Cloud المربوط، وبيحفظها في `supabase/.temp/`. وساعات النسخة دي ما تبقاش متاحة للـ Local.
  - الحل: غيّر اسم الملف `supabase/.temp/rest-version` (من غير ما تمسحه)، وبعدين `npx supabase start`. والـ CLI هيرجع يستخدم النسخة الافتراضية بتاعته. (اتعمل كده يوم 2 ديسمبر، وجنبه الـ CLI اتحدّث لـ 3.5.0.)
- **مفاتيح التطبيق:** هتلاقيها في Project Settings ← API، وهما **Project URL** و**anon public key**. ودول بس اللي بيتحطوا في الموبايل. **أما `service_role` فممنوع يتحط في الموبايل أو الشيت.**

---

## الـ Life Cycle: من جهازك للإنتاج

```
جهازك (Local Docker)  ←  hatl3ab-dev (Cloud)  ←  hatl3ab-prod (Cloud، ملك العميل)
```

| المرحلة | إيه اللي بيحصل | مين بيستخدمها |
|---|---|---|
| **Local** | أي تعديل = Migration جديدة، و`npm run db:reset`، و`npm run db:test` | المطوّرين |
| **Dev** | `db push --remote` بعد ما الـ Tests تعدّي. وفيه داتا تجريبية | نسخة الـ Debug من الموبايل، وشيت التجربة |
| **Prod** | **نفس الـ Migrations بالظبط**، **من غير Seed**. والمحتوى من شيت العميل بس | نسخة المتجر من التطبيق |

- **ممنوع تعديل يدوي في داشبورد الـ Prod.** أي تعديل بيمشي: Migration ← Local ← Dev ← Prod.
- **الموبايل فيه Flavor لـ dev وFlavor لـ prod**، وكل واحد بالـ URL والـ anon key بتوع مشروعه. **و`service_role` ممنوع في الموبايل.**
- **كل مشروع ليه شيت محتوى وكلمة سر نشر مختلفة.**

### قبل إطلاق الـ Prod
1. **خطة Pro**: المشروع المجاني بيقف لو مااتستخدمش أسبوع، ومفيهوش Backups يومية.
2. **SMTP حقيقي** (زي Resend) عشان إيميلات «نسيت كلمة السر» توصل لأي حد، وعشان قالب الكود يترفع.
3. **الـ Organization ملك العميل** من الأول، والمطوّر جواها بدور Developer.

## مشروع الـ Dev الحالي
| الحاجة | القيمة |
|---|---|
| الاسم | `hatl3ab-dev` في Organization `Hatl3ab` (Free) |
| Region | South Asia (Mumbai) `ap-south-1` |
| URL | `https://dtyqroezsxgozmipbbmv.supabase.co` |
| كلمة سر النشر | محفوظة محليًا في `supabase/.env.cloud` (مش بتترفع على GitHub) |
| اللي ناقص | قالب إيميل الكود (محتاج SMTP) |
| محتوى التجربة | 6 فئات بأكواد `CAT-9001` لـ `CAT-9006`، فيها صور وأصوات وفيديوهات، ومنشورة بـ `npm run demo:publish -- cloud`. **للتجربة بس، وعمرها ما تتنشر على الـ Prod** |
