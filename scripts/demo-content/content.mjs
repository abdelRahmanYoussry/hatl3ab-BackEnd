// Demo content for testing the app end to end, written as if the client added
// it from the sheet. TEST DATA ONLY: never publish it to production.
//
// Codes use the 9xxx range (SEC-9001, CAT-9001, Q-90001...) so they never
// collide with the codes the client's sheet generates (SEC-0001...).
//
// Media is generated locally with ffmpeg (see publish.mjs), so no file with
// someone else's rights is used:
//   { type: "image", lines: [...] }                    text card
//   { type: "audio", tones: [[hz, start, seconds], ...] } beeps
//   { type: "video", boxes: [[color, start, seconds], ...] } colored squares

const COLORS = { red: "أحمر", blue: "أزرق", green: "أخضر", yellow: "أصفر" };

// ---------------------------------------------------------------------------
// Media helpers
// ---------------------------------------------------------------------------
const sequence = (text) => ({ type: "image", lines: [text], big: true });
const card = (...lines) => ({ type: "image", lines });

/** count beeps at one pitch, `gap` seconds apart */
const beeps = (count, gap = 0.8, hz = 880) => ({
  type: "audio",
  tones: Array.from({ length: count }, (_, i) => [hz, 0.5 + i * gap, 0.25]),
});
/** a list of "h"/"l" (high / low) beeps */
const pitches = (pattern, gap = 0.6) => ({
  type: "audio",
  tones: [...pattern].map((p, i) => [p === "h" ? 1320 : 330, 0.5 + i * gap, 0.25]),
});
/** Morse code: "." and "-" separated by spaces between letters */
const morse = (code) => {
  const tones = [];
  let t = 0.5;
  for (const letter of code.split(" ")) {
    for (const sym of letter) {
      const d = sym === "." ? 0.15 : 0.45;
      tones.push([700, t, d]);
      t += d + 0.15;
    }
    t += 0.3;
  }
  return { type: "audio", tones };
};
/** colored squares shown one after another */
const squares = (colors, show = 0.9, gap = 0.4) => ({
  type: "video",
  boxes: colors.map((c, i) => [c, 0.8 + i * (show + gap), show]),
});
const colorList = (colors) => colors.map((c) => COLORS[c]).join("، ");

// ---------------------------------------------------------------------------
// Questions per category: 6 paid (2 per value), 6 free, 1 preview
// Each row: [kind, value, question, answer, questionMedia?, answerMedia?]
// ---------------------------------------------------------------------------
const SEQ_Q = "كمّل السلسلة: إيه الرقم اللي مكان علامة الاستفهام؟";
const numbers = [
  ["paid", 200, SEQ_Q, "10", sequence("2   4   6   8   ?")],
  ["paid", 200, SEQ_Q, "25", sequence("5   10   15   20   ?")],
  ["paid", 400, SEQ_Q, "25 (مربعات الأرقام)", sequence("1   4   9   16   ?")],
  ["paid", 400, SEQ_Q, "48 (كل رقم ضعف اللي قبله)", sequence("3   6   12   24   ?")],
  ["paid", 600, SEQ_Q, "13", sequence("1   1   2   3   5   8   ?"), card("كل رقم = مجموع الرقمين اللي قبله", "5 + 8 = 13")],
  ["paid", 600, SEQ_Q, "125 (مكعبات الأرقام)", sequence("1   8   27   64   ?"), card("1×1×1   2×2×2   3×3×3   4×4×4", "5×5×5 = 125")],
  ["free", 200, SEQ_Q, "50", sequence("10   20   30   40   ?")],
  ["free", 200, SEQ_Q, "9", sequence("1   3   5   7   ?")],
  ["free", 400, SEQ_Q, "60", sequence("100   90   80   70   ?")],
  ["free", 400, SEQ_Q, "162 (كل رقم في 3)", sequence("2   6   18   54   ?")],
  ["free", 600, SEQ_Q, "720", sequence("1   2   6   24   120   ?"), card("×2   ×3   ×4   ×5   ×6", "120 × 6 = 720")],
  ["free", 600, SEQ_Q, "37", sequence("2   5   10   17   26   ?"), card("الفرق بيزيد 2 كل مرة", "+3  +5  +7  +9  +11")],
  ["preview", null, SEQ_Q, "5", sequence("1   2   3   4   ?")],
];

const COUNT_Q = "اسمع كويس: كام صفارة سمعت؟";
const HIGH_Q = "اسمع كويس: كام صفارة رفيعة (حادة) سمعت؟";
const LOW_Q = "اسمع كويس: كام صفارة تخينة (واطية) سمعت؟";
const COMPARE_Q = "اسمع الصفارتين: التانية أعلى ولا أوطى من الأولى؟";
const sounds = [
  ["paid", 200, COUNT_Q, "3", beeps(3)],
  ["paid", 200, COUNT_Q, "5", beeps(5)],
  ["paid", 400, COUNT_Q, "8", beeps(8, 0.45)],
  ["paid", 400, COMPARE_Q, "التانية أعلى", pitches("lh", 1)],
  ["paid", 600, HIGH_Q, "4", pitches("lhllhlhhl", 0.45)],
  ["paid", 600, "الصوت ده رسالة استغاثة مشهورة بشفرة مورس. هي إيه؟", "SOS", morse("... --- ..."), card("...   ---   ...", "S   O   S")],
  ["free", 200, COUNT_Q, "4", beeps(4)],
  ["free", 200, COUNT_Q, "6", beeps(6)],
  ["free", 400, COUNT_Q, "7", beeps(7, 0.45)],
  ["free", 400, COMPARE_Q, "التانية أوطى", pitches("hl", 1)],
  ["free", 600, LOW_Q, "3", pitches("hhlhlhhl", 0.45)],
  ["free", 600, COUNT_Q, "12", beeps(12, 0.35)],
  ["preview", null, COUNT_Q, "2", beeps(2)],
];

const COUNT_RED_Q = "ركّز: كام مربع أحمر ظهر في الفيديو؟";
const COUNT_GREEN_Q = "ركّز: كام مربع أخضر ظهر في الفيديو؟";
const nth = (n) => `ركّز: المربع رقم ${n} كان لونه إيه؟`;
const v = {
  p1: ["red", "red", "red"],
  p2: ["blue", "red", "green"],
  p3: ["red", "blue", "yellow", "red", "green", "blue"],
  p4: ["red", "green", "blue", "yellow", "red"],
  p5: ["green", "red", "green", "blue", "yellow", "green", "red", "blue", "yellow", "red"],
  p6: ["yellow", "green", "red", "yellow", "blue", "green", "blue", "red"],
  f1: ["blue", "blue"],
  f2: ["green", "yellow", "red"],
  f3: ["red", "green", "red", "blue", "red"],
  f4: ["yellow", "blue", "green", "red", "blue", "yellow"],
  f5: ["blue", "green", "yellow", "green", "red", "green", "blue", "yellow", "green"],
  f6: ["red", "yellow", "blue", "green", "yellow", "red", "green"],
};
const video = [
  ["paid", 200, "ركّز: كام مربع ظهر في الفيديو؟", "3", squares(v.p1)],
  ["paid", 200, nth(1), COLORS[v.p2[0]], squares(v.p2)],
  ["paid", 400, COUNT_RED_Q, "2", squares(v.p3, 0.7, 0.3)],
  ["paid", 400, nth(4), COLORS[v.p4[3]], squares(v.p4, 0.7, 0.3)],
  ["paid", 600, COUNT_GREEN_Q, "3", squares(v.p5, 0.45, 0.2), squares(v.p5, 1.2, 0.4)],
  ["paid", 600, "ركّز: آخر مربعين كانوا لونهم إيه بالترتيب؟", "أزرق، وبعده أحمر", squares(v.p6, 0.45, 0.2), card(colorList(v.p6))],
  ["free", 200, "ركّز: كام مربع ظهر في الفيديو؟", "2", squares(v.f1)],
  ["free", 200, nth(2), COLORS[v.f2[1]], squares(v.f2)],
  ["free", 400, COUNT_RED_Q, "3", squares(v.f3, 0.7, 0.3)],
  ["free", 400, nth(5), COLORS[v.f4[4]], squares(v.f4, 0.7, 0.3)],
  ["free", 600, COUNT_GREEN_Q, "4", squares(v.f5, 0.45, 0.2), squares(v.f5, 1.2, 0.4)],
  ["free", 600, "ركّز: أول تلات مربعات كانوا لونهم إيه بالترتيب؟", "أحمر، وأصفر، وأزرق", squares(v.f6, 0.45, 0.2), card(colorList(v.f6))],
  ["preview", null, "ركّز: كام مربع ظهر في الفيديو؟", "1", squares(["yellow"])],
];

const food = [
  ["paid", 200, "أشهر أكلة شعبية مصرية فيها رز وعدس ومكرونة وصلصة وبصل محمّر. اسمها إيه؟", "الكشري"],
  ["paid", 200, "الطعمية في إسكندرية بيسمّوها إيه؟", "فلافل"],
  ["paid", 400, "إيه هي «الطشّة» اللي بتتحط على الملوخية؟", "توم متحمّر في السمنة مع الكزبرة الناشفة"],
  ["paid", 400, "حلويات المولد النبوي اللي على شكل بنت بفستان ملوّن اسمها إيه؟", "عروسة المولد"],
  ["paid", 600, "الفسيخ والرنجة أكلة مشهورة في أنهي مناسبة مصرية؟", "شم النسيم"],
  ["paid", 600, "البصارة بتتعمل أساسًا من إيه؟", "فول مدشوش مع خضرة (ملوخية أو شبت وكزبرة)"],
  ["free", 200, "أكلة مصرية من ورق عنب أو كرنب ملفوف على رز. اسمها إيه؟", "المحشي"],
  ["free", 200, "الفول اللي بيتاكل في الفطار وبيتطبخ على نار هادية طول الليل اسمه إيه؟", "الفول المدمس"],
  ["free", 400, "حلو مصري بيتعمل من رقاق أو عيش مع لبن ومكسرات، وبيتخبز في الفرن. اسمه إيه؟", "أم علي"],
  ["free", 400, "الحواوشي بيتعمل من إيه؟", "عيش بلدي محشي لحمة مفرومة متبّلة، وبيتخبز"],
  ["free", 600, "الفتّة المصرية بالرز والعيش والخل والتوم أكلة مشهورة في أنهي عيد؟", "عيد الأضحى"],
  ["free", 600, "الكوارع بتبقى من أنهي جزء في العجل أو الخروف؟", "الرجلين"],
  ["preview", null, "مشروب رمضاني غامق بيتباع في الشارع من إبريق نحاس على الضهر. اسمه إيه؟", "العرقسوس"],
];

const PROVERB_Q = (start) => `كمّل المثل: «${start} ...»`;
const proverbs = [
  ["paid", 200, PROVERB_Q("اللي ميعرفش يقول"), "عدس"],
  ["paid", 200, PROVERB_Q("القرد في عين أمه"), "غزال"],
  ["paid", 400, PROVERB_Q("اطبخي يا جارية"), "كلّف يا سيدي"],
  ["paid", 400, PROVERB_Q("الباب اللي يجيلك منه الريح"), "سدّه واستريح"],
  ["paid", 600, PROVERB_Q("إيش تعمل الماشطة"), "في الوش العِكِر"],
  ["paid", 600, PROVERB_Q("يا واخد القرد على ماله"), "يروح المال ويفضل القرد على حاله"],
  ["free", 200, PROVERB_Q("على قد لحافك"), "مد رجليك"],
  ["free", 200, PROVERB_Q("ابن الوز"), "عوّام"],
  ["free", 400, PROVERB_Q("الجواب يبان"), "من عنوانه"],
  ["free", 400, PROVERB_Q("اللي فات"), "مات"],
  ["free", 600, PROVERB_Q("اكفي القدرة على فمها"), "تطلع البنت لأمها"],
  ["free", 600, PROVERB_Q("مش كل مرة"), "تسلم الجرة"],
  ["preview", null, PROVERB_Q("الحركة"), "بركة"],
];

const geography = [
  ["paid", 200, "قناة السويس بتوصّل بين أنهي بحرين؟", "البحر المتوسط والبحر الأحمر"],
  ["paid", 200, "السد العالي في أنهي محافظة؟", "أسوان"],
  ["paid", 400, "البحيرة الصناعية الكبيرة اللي اتكونت ورا السد العالي اسمها إيه؟", "بحيرة ناصر"],
  ["paid", 400, "شبه جزيرة سيناء بين خليجين. هما إيه؟", "خليج السويس وخليج العقبة"],
  ["paid", 600, "أعلى قمة جبل في مصر اسمها إيه؟", "جبل سانت كاترين"],
  ["paid", 600, "مدينة بورسعيد اتسمّت على اسم مين؟", "سعيد باشا (والي مصر)"],
  ["free", 200, "مين اللي أسس مدينة الإسكندرية؟", "الإسكندر الأكبر"],
  ["free", 200, "نهر النيل بيصب في أنهي بحر؟", "البحر المتوسط"],
  ["free", 400, "معبد أبو سمبل في أنهي محافظة؟", "أسوان"],
  ["free", 400, "منخفض القطارة في أنهي صحرا؟", "الصحرا الغربية"],
  ["free", 600, "واحة سيوة تبع أنهي محافظة؟", "مطروح"],
  ["free", 600, "مدينة رشيد، اللي اتلقى فيها حجر رشيد، تبع أنهي محافظة؟", "البحيرة"],
  ["preview", null, "عاصمة مصر إيه؟", "القاهرة"],
];

// Acting: the question is the word one player acts out; the answer is the same word.
const act = (kind, value, word) => [kind, value, word, word];
const acting = [
  act("paid", 200, "بيّاع فول"),
  act("paid", 200, "سوّاق ميكروباص"),
  act("paid", 400, "حلاق بيحلق لزبون"),
  act("paid", 400, "واحد بيصطاد سمك"),
  act("paid", 600, "مكوجي رجل"),
  act("paid", 600, "عازف عود"),
  act("free", 200, "بيشرب شاي"),
  act("free", 200, "بيلعب كورة"),
  act("free", 400, "بيعدّي الشارع"),
  act("free", 400, "بيغسل المواعين"),
  act("free", 600, "عريس في فرح"),
  act("free", 600, "بيطيّر طيارة ورق"),
  act("preview", null, "بيتكلم في التليفون"),
];

// ---------------------------------------------------------------------------
// Sections and categories
// ---------------------------------------------------------------------------
export const sections = [
  { code: "SEC-9001", name_ar: "تحديات الميديا", name_franco: "Ta7addeyat el media", sort: 1 },
  { code: "SEC-9002", name_ar: "مصر في القلب", name_franco: "Masr fel 2alb", sort: 2 },
];

export const categories = [
  { code: "CAT-9001", section_code: "SEC-9001", name_ar: "ألغاز الأرقام", name_franco: "Alghaz el ar2am", color: "0x1E2A5A",
    description_ar: "سلاسل أرقام بالصور: اعرف القاعدة وكمّل.", description_franco: "Selselet ar2am bel sowar: e3raf el 2a3da w kammel.", questions: numbers },
  { code: "CAT-9002", section_code: "SEC-9001", name_ar: "ودنك معانا", name_franco: "Wdnak ma3ana", color: "0x5A1E4A",
    description_ar: "صفارات وأصوات: ركّز بودنك.", description_franco: "Saffarat w aswat: rakkez b wdnak.", questions: sounds },
  { code: "CAT-9003", section_code: "SEC-9001", name_ar: "ركّز في الفيديو", name_franco: "Rakkez fel video", color: "0x1E5A3A",
    description_ar: "فيديوهات قصيرة بمربعات ملوّنة: ركّز في الألوان والعدد.", description_franco: "Videohat 2osayara b moraba3at metlawena: rakkez fel alwan wel 3add.", questions: video },
  { code: "CAT-9004", section_code: "SEC-9002", name_ar: "أكلات مصرية", name_franco: "Aklat masreya", color: "0x8A4B12",
    description_ar: "من الكشري للعرقسوس.", description_franco: "Men el koshary lel 3er2soos.", questions: food },
  { code: "CAT-9005", section_code: "SEC-9002", name_ar: "أمثال شعبية", name_franco: "Amsal sha3beya", color: "0x4A3A8A",
    description_ar: "كمّل المثل المصري.", description_franco: "Kammel el masal el masry.", questions: proverbs },
  { code: "CAT-9006", section_code: "SEC-9002", name_ar: "جغرافيا مصر", name_franco: "Gografyet Masr", color: "0x0E6A7A",
    description_ar: "محافظات وبحور وجبال.", description_franco: "Mo7afzat w bo7oor w gebal.", questions: geography },
  { code: "CAT-9007", section_code: "SEC-9002", name_ar: "مثّلها", name_franco: "Massel-ha", color: "0x7A1E1E", mode: "acting",
    description_ar: "لاعب يمثّل الكلمة وفريقه يخمّن.", description_franco: "La3eb ymassel el kelma w fare2o y5ammen.", questions: acting },
];
