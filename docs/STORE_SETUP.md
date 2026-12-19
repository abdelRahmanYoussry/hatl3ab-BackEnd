# دليل إعداد المتاجر (الشراء من جوه اللعبة)

الدليل ده **للعميل**: الخطوات اللي يعملها في **Google Play** و**App Store** عشان شراء باقات الجيمات يشتغل.
وفي الآخر فيه جزء **للمطوّر**.

> **مهم:** كل الحسابات دي **باسم العميل وبإيميل اللعبة**.
> الأسعار والقواعد اللي تحت **من آخر معلوماتنا**. المتاجر بتغيّرها، فاتأكد منها وقت التسجيل.

---

## قبل ما تبدأ
| المطلوب | Google Play | App Store |
|---|---|---|
| **الحساب** | Google Play Console: **25 دولار مرة واحدة** | Apple Developer Program: **99 دولار في السنة** |
| **لو الحساب باسم شركة** | غالبًا هيطلب رقم **D-U-N-S** للشركة (مجاني، بس بياخد وقت) | بيطلب رقم **D-U-N-S** |
| **التحقق من الهوية** | بطاقة أو باسبور، وممكن ياخد كام يوم | ممكن ياخد كام يوم |

**اسم التطبيق الداخلي:** اتفق مع المطوّر عليه **قبل أي حاجة**، لأنه **ما بيتغيرش بعد كده**:
- **Android: Package Name**، زي `com.<اسم الشركة>.hatl3ab`
- **iOS: Bundle ID**، وغالبًا نفس الاسم.

### الباقات (لازم تتكتب بالظبط كده، على المتجرين)
| Product ID | المحتوى | النوع |
|---|---|---|
| `hatl3ab_games_1` | جيم واحد | **Consumable** (بيتشري كذا مرة) |
| `hatl3ab_games_2` | جيمين | **Consumable** |
| `hatl3ab_games_3` | 3 جيمات | **Consumable** |

السعر انت اللي بتحدده في كل متجر. **والـ Product ID ما يتغيرش بعد ما يتعمل.**

---

## Google Play

### 1. الحساب والتطبيق
1. اعمل حساب على **play.google.com/console** بإيميل اللعبة.
2. **Create app**، واكتب اسم اللعبة، واختار **Game**، و**Free** (اللعبة نفسها مجانية، والشراء جوّاها).
3. **ضيف المطوّر:** من **Users and permissions**، وبعدين **Invite new users**.

> **الحسابات الشخصية الجديدة:** Google بيطلب **تجربة مغلقة (Closed testing)** مع عدد من المختبرين (حوالي 12) لمدة **14 يوم** قبل النشر للكل. خطط للوقت ده.

### 2. الباقات
1. المطوّر يرفع نسخة من التطبيق على **Internal testing** الأول، لأن Google ما بيسمحش تعمل باقات قبل كده.
2. من **Monetize**، وبعدين **Products**، وبعدين **In-app products**، دوس **Create product**.
3. اعمل الباقات التلاتة: **الـ Product ID** من الجدول اللي فوق، والاسم، والوصف، والسعر. وبعدين **Activate**.

### 3. مفتاح للسيرفر (Service Account)
ده اللي بيخلّي السيرفر يسأل Google: «الشراء ده حقيقي؟»
1. ادخل **console.cloud.google.com** بنفس الإيميل، واعمل **Project** جديد (مثلًا `hatl3ab`).
2. من **APIs & Services**، وبعدين **Library**، فعّل **Google Play Android Developer API**.
3. من **IAM & Admin**، وبعدين **Service Accounts**، دوس **Create service account** (مثلًا `hatl3ab-purchases`).
4. افتحه، وروح على **Keys**، وبعدين **Add key**، وبعدين **JSON**. هينزل ملف. **ده سر، احفظه كويس.**
5. ارجع لـ **Play Console**، ومن **Users and permissions**، ادعي **إيميل الـ Service Account** (اللي بيخلص بـ `iam.gserviceaccount.com`)، وإدّيله الصلاحيات دي على التطبيق:
   - **View financial data**
   - **Manage orders and subscriptions**

### 4. بلاغات الاسترجاع (Real-time developer notifications)
1. في **console.cloud.google.com**، ادخل **Pub/Sub**، وبعدين **Topics**، وبعدين **Create topic** (مثلًا `play-notifications`).
2. افتح الـ Topic، ومن **Permissions** ضيف `google-play-developer-notifications@system.gserviceaccount.com` بدور **Pub/Sub Publisher**.
3. من **Subscriptions**، دوس **Create subscription**:
   - **Delivery type:** Push
   - **Endpoint URL:** اللينك اللي **هيبعتهولك المطوّر** (فيه كود سري).
4. في **Play Console**، من **Monetize**، وبعدين **Monetization setup**، وبعدين **Real-time developer notifications**:
   - حط اسم الـ Topic كامل، زي `projects/<project-id>/topics/play-notifications`.
   - دوس **Send test notification**.

### 5. حسابات التجربة
من **Settings**، وبعدين **License testing**، ضيف إيميلات اللي هيجربوا. دول بيشتروا **من غير ما يدفعوا فلوس حقيقية**.

---

## App Store

### 1. الحساب والتطبيق
1. اشترك في **developer.apple.com/programs** بالـ Apple ID بتاع اللعبة.
2. من **Certificates, Identifiers & Profiles**، اعمل **Identifier** بالـ **Bundle ID** اللي اتفقتوا عليه.
3. في **appstoreconnect.apple.com**، ادخل **Apps**، ودوس **+**، وبعدين **New App** بنفس الـ Bundle ID.
4. **ضيف المطوّر:** من **Users and Access**، دوس **+**، واختار دور **Developer** (أو **App Manager**).

### 2. الاتفاقيات (من غيرها الشراء مش هيشتغل)
من **Business** (أو **Agreements, Tax, and Banking**):
- فعّل **Paid Applications Agreement**.
- كمّل **بيانات البنك والضرايب**.

### 3. الباقات
1. من التطبيق، ادخل **Monetization**، وبعدين **In-App Purchases**، ودوس **+**.
2. اختار النوع **Consumable**، واكتب **Product ID** من الجدول اللي فوق.
3. حط السعر، والاسم والوصف بالعربي والإنجليزي، و**صورة للشاشة** (Apple بتطلبها عشان المراجعة).

### 4. مفتاح للسيرفر (In-App Purchase Key)
1. من **Users and Access**، وبعدين **Integrations**، وبعدين **In-App Purchase**، دوس **Generate** (أو **+**).
2. **نزّل ملف `.p8`.** ده بينزل **مرة واحدة بس**، فاحفظه كويس.
3. **اكتب الحاجتين دول:** **Key ID** (جنب المفتاح)، و**Issuer ID** (فوق الصفحة).

### 5. بلاغات الاسترجاع (App Store Server Notifications)
1. من التطبيق، ادخل **App Information**.
2. عند **App Store Server Notifications**:
   - **Production Server URL** و**Sandbox Server URL:** اللينك اللي **هيبعتهولك المطوّر**.
   - **Version:** اختار **Version 2**.

### 6. حسابات التجربة
من **Users and Access**، وبعدين **Sandbox**، وبعدين **Test Accounts**، اعمل حساب تجربة. الحساب ده بيشتري **من غير فلوس حقيقية**.

---

## تبعت للمطوّر إيه، وإزاي
| الحاجة | سرّية؟ |
|---|---|
| Package Name وBundle ID | لأ |
| ملف JSON بتاع Google Service Account | **أيوه، سر** |
| ملف `.p8`، والـ Key ID، والـ Issuer ID بتوع Apple | **أيوه، سر** (الـ Key ID والـ Issuer ID لوحدهم مش سر) |
| اسم الـ Pub/Sub Topic | لأ |

**الأسرار:**
- **ما تتبعتش على واتساب ولا في إيميل عادي.**
- استخدم وسيلة آمنة، زي **Bitwarden Send** أو **1Password**: رابط بيتمسح بعد ما يتفتح.
- **ولو حابب، تقعد مع المطوّر وتحطها بنفسك على السيرفر.**

المطوّر بيحطها على السيرفر كـ **Secrets** بس. **ما بتدخلش الكود ولا GitHub.**

---

## التجربة قبل النشر
1. المطوّر يرفع نسخة على **Internal testing** (Android) و**TestFlight** (iOS).
2. ادخل بحساب تجربة، واشتري كل باقة، واتأكد إن الجيمات اتضافت.
3. جرّب **الاسترجاع:**
   - **Google:** من **Order management** رجّع شراء تجربة.
   - **Apple:** من إعدادات الـ Sandbox.
   - واتأكد إن الجيمات اتشالت.
4. جرّب **شراء والنت فاصل**، وبعدين رجّع النت وافتح اللعبة. المفروض الجيمات تتضاف لوحدها.

---

## للمطوّر
**Secrets بتتحط على المشروع** (Prod أو Dev). ما تتحطش في الريبو، وما تتكتبش في أي Log:
```powershell
npx supabase secrets set --remote ANDROID_PACKAGE_NAME=com.client.hatl3ab APPLE_BUNDLE_ID=com.client.hatl3ab APPLE_ISSUER_ID=<issuer-id> APPLE_KEY_ID=<key-id>
npx supabase secrets set --remote --env-file <path-outside-the-repo>\store.env
```
- **`store.env`** (برّه الريبو): فيه `GOOGLE_SERVICE_ACCOUNT_JSON=<الملف كله في سطر واحد>`، و`APPLE_PRIVATE_KEY=<محتوى الـ .p8 بـ \n>`، و`GOOGLE_PUBSUB_TOKEN=<كود عشوائي طويل>`.
- **اللينكات اللي هتتبعت للعميل:**
  - **Apple:** `https://<project-ref>.supabase.co/functions/v1/store-notifications?store=apple`
  - **Google Pub/Sub push:** `https://<project-ref>.supabase.co/functions/v1/store-notifications?store=google&token=<GOOGLE_PUBSUB_TOKEN>`
- **الـ Deploy:**
  ```powershell
  npx supabase functions deploy verify-purchase store-notifications --remote
  ```
  و`store-notifications` شغال من غير JWT (`config.toml`).
- **الشراء التجريبي (الـ Dev بس):** لحد ما منتجات جوجل بلاي تتعمل، الـ Dev عليه Secret `DEMO_PURCHASES=true`، و`verify-purchase` بيقبل `{ "platform": "demo", "product_id": ... }`: الجيمات بتتضاف بجد والشراء بينزل في السجل (رقم العملية `demo:<uuid>`) من غير متجر ولا فلوس. والموبايل بيستخدمه لما يتبني بـ `DEMO_PURCHASES` في `env/dev.json`. **الـ Secret ده عمره ما يتحط على الـ Prod.** ولو اتشال من الـ Dev، الطلب بيرجع `403 demo_disabled`. ولتظبيطه من غير ما الـ CLI يرفع `supabase/.env` معاه، شغّل الأمر من فولدر فاضي برّه الريبو:
  ```powershell
  npx supabase secrets set DEMO_PURCHASES=true --remote=dtyqroezsxgozmipbbmv
  ```
- **الموبايل:** `PurchaseRepo` بيبعت رقم المستخدم مع كل شراء (`applicationUserName`). والسيرفر بيرفض أي شراء من غيره.
- **الـ Tests:** `npm run fn:test` على الـ Local، بسيرفرات وهمية لـ Google وApple.
