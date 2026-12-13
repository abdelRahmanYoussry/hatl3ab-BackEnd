// Test content for the DEV content sheet (hatl3ab-content), pasted into the
// sheet as rows (see README.md). TEST DATA ONLY: never paste it in the prod sheet.
//
// Codes start at 0101 (SEC-0101, CAT-0101, Q-01001) so they never collide with
// the codes the sheet hands out by itself (it counts up from 0003).
//
// Media is real and free to use, resolved to direct file links by build.mjs:
//   { commons: 'File title' }          Wikimedia Commons file (image thumb or mp3 copy of the audio)
//   { search: 'words', type: 'image' } first matching Commons file
//   { search: 'words', type: 'audio' }
//   { nasa: 'words' }                  NASA library video (public domain), its small mp4

export const sections = [
  { code: 'SEC-0101', ar: 'ثقافة عامة', franco: 'Sakafa 3ama', sort: 3 },
  { code: 'SEC-0102', ar: 'شوف واسمع', franco: 'Shouf w esma3', sort: 4 },
  { code: 'SEC-0103', ar: 'فن وترفيه', franco: 'Fan w tarfeeh', sort: 5 },
];

// Existing sections in the sheet.
const SPORTS = 'SEC-0001 · رياضة';
const SCIENCE = 'SEC-0002 · علوم';
const label = (code) => `${code} · ${[...sections].find((s) => s.code === code).ar}`;

// Each category: 4 paid questions per value (200 / 400 / 600), 2 free per
// value, and 1 trial. q(text, answer, media?, answerMedia?).
const q = (text, answer, media, answerMedia) => ({ text, answer, media, answerMedia });

export const categories = [
  {
    code: 'CAT-0101', section: label('SEC-0102'), ar: 'أعلام الدول', franco: 'A3lam el dowal',
    desc: 'شوف العلم وقول الدولة', image: { commons: 'Flag of Egypt.svg', width: 500 },
    ...flags(),
  },
  {
    code: 'CAT-0102', section: label('SEC-0102'), ar: 'معالم حول العالم', franco: 'Ma3alem 7awl el 3alam',
    desc: 'أشهر الأماكن في الدنيا', image: { search: 'Eiffel Tower from Champ de Mars', type: 'image', width: 500 },
    ...landmarks(),
  },
  {
    code: 'CAT-0103', section: label('SEC-0103'), ar: 'لوحات مشهورة', franco: 'Lawa7at mashhoura',
    desc: 'لوحات ورسامين', image: { commons: 'Mona Lisa, by Leonardo da Vinci, from C2RMF retouched.jpg', width: 500 },
    ...paintings(),
  },
  {
    code: 'CAT-0104', section: label('SEC-0102'), ar: 'أصوات الحيوانات', franco: 'Aswat el 7ayawanat',
    desc: 'اسمع الصوت وقول الحيوان', image: { search: 'lion male portrait Panthera leo', type: 'image', width: 500 },
    ...animalSounds(),
  },
  {
    code: 'CAT-0105', section: label('SEC-0103'), ar: 'آلات موسيقية', franco: 'Alat moseqeya',
    desc: 'اسمع النغمة وقول الآلة', image: { search: 'oud musical instrument', type: 'image', width: 500 },
    ...instruments(),
  },
  {
    code: 'CAT-0106', section: SCIENCE, ar: 'الفضاء في فيديو', franco: 'El fada2 fe video',
    desc: 'فيديوهات من ناسا', image: { commons: 'The Earth seen from Apollo 17.jpg', width: 500 },
    ...space(),
  },
  {
    code: 'CAT-0107', section: label('SEC-0101'), ar: 'عواصم العالم', franco: '3awasem el 3alam',
    desc: 'عاصمة كل دولة', image: { search: 'world map political countries', type: 'image', width: 500 },
    ...capitals(),
  },
  {
    // No image: the app shows its 3D fallback icon.
    code: 'CAT-0108', section: label('SEC-0101'), ar: 'كمّل المثل', franco: 'Kammel el masal',
    desc: 'أمثال مصرية', image: null,
    ...proverbs(),
  },
  {
    code: 'CAT-0109', section: label('SEC-0103'), ar: 'أفلام مصرية', franco: 'Aflam masreya',
    desc: 'أبطال ومخرجين وروايات', image: null,
    ...egyptianFilms(),
  },
  {
    code: 'CAT-0110', section: SPORTS, ar: 'كورة', franco: 'Kora',
    desc: 'كاس العالم ومصر والنجوم', image: { search: 'football soccer ball on grass', type: 'image', width: 500 },
    ...football(),
  },
  {
    code: 'CAT-0111', section: SCIENCE, ar: 'علوم وطبيعة', franco: '3oloum w tabe3a',
    desc: 'جسم الإنسان والكواكب والكيميا', image: { search: 'Earth Western Hemisphere Blue Marble', type: 'image', width: 500 },
    ...science(),
  },
  {
    // Acting: every question is a word one player acts out.
    code: 'CAT-0112', section: label('SEC-0103'), ar: 'مثّلها', franco: 'Masselha',
    desc: 'كلمة تتمثّل من غير كلام', image: null, mode: 'تمثيل',
    ...acting(),
  },
];

// ---------------------------------------------------------------------------

function flags() {
  const f = (country, file) => q('علم أنهي دولة ده؟', country, { commons: `Flag of ${file}.svg`, width: 800 });
  return {
    paid: {
      200: [f('السعودية', 'Saudi Arabia'), f('البرازيل', 'Brazil'), f('اليابان', 'Japan'), f('كندا', 'Canada (Pantone)')],
      400: [f('المكسيك', 'Mexico'), f('اليونان', 'Greece'), f('الهند', 'India'), f('السويد', 'Sweden')],
      600: [f('نيبال', 'Nepal'), f('بوتان', 'Bhutan'), f('سريلانكا', 'Sri Lanka'), f('كازاخستان', 'Kazakhstan')],
    },
    free: {
      200: [f('إيطاليا', 'Italy'), f('ألمانيا', 'Germany')],
      400: [f('المغرب', 'Morocco'), f('لبنان', 'Lebanon')],
      600: [f('منغوليا', 'Mongolia'), f('أوروجواي', 'Uruguay')],
    },
    trial: f('فرنسا', 'France'),
  };
}

function landmarks() {
  const easy = 'المكان ده اسمه إيه؟';
  const hard = 'المكان ده اسمه إيه، وفي أنهي بلد؟';
  const l = (text, answer, search) => q(text, answer, { search, type: 'image', width: 1280 });
  return {
    paid: {
      200: [
        l(easy, 'برج إيفل (باريس، فرنسا)', 'Eiffel Tower Paris'),
        l(easy, 'تمثال الحرية (نيويورك، أمريكا)', 'Statue of Liberty Liberty Island Manhattan'),
        l(easy, 'سور الصين العظيم', 'Great Wall of China Mutianyu'),
        l(easy, 'تاج محل (الهند)', 'Taj Mahal Agra'),
      ],
      400: [
        l(easy, 'الكولوسيوم (روما، إيطاليا)', 'Colosseum Rome exterior'),
        l(easy, 'ماتشو بيتشو (بيرو)', 'Machu Picchu Peru'),
        l(easy, 'دار أوبرا سيدني (أستراليا)', 'Sydney Opera House'),
        l(easy, 'برج بيزا المائل (إيطاليا)', 'Leaning Tower of Pisa'),
      ],
      600: [
        l(hard, 'أنغكور وات، كمبوديا', 'Angkor Wat temple Cambodia'),
        l(hard, 'الخزنة في البتراء، الأردن', 'Petra Treasury Al Khazneh'),
        l(hard, 'ساغرادا فاميليا، برشلونة (إسبانيا)', 'Sagrada Familia Barcelona'),
        l(hard, 'قلعة نويشفانشتاين، ألمانيا', 'Neuschwanstein Castle'),
      ],
    },
    free: {
      200: [l(easy, 'برج خليفة (دبي)', 'Burj Khalifa Dubai'), l(easy, 'ساعة بيج بن (لندن)', 'Big Ben Elizabeth Tower London')],
      400: [
        l(easy, 'تمثال المسيح الفادي (ريو دي جانيرو، البرازيل)', 'Christ the Redeemer Rio de Janeiro'),
        l(easy, 'كوبري جولدن جيت (سان فرانسيسكو)', 'Golden Gate Bridge San Francisco'),
      ],
      600: [
        l(hard, 'هرم الكاستيو في تشيتشن إيتزا، المكسيك', 'Chichen Itza El Castillo'),
        l(hard, 'مون سان ميشيل، فرنسا', 'Mont Saint-Michel'),
      ],
    },
    trial: l(easy, 'أهرامات الجيزة (مصر)', 'Pyramids of Giza'),
  };
}

function paintings() {
  const name = 'اللوحة دي اسمها إيه؟';
  const who = 'مين رسم اللوحة دي؟';
  const both = 'اللوحة دي اسمها إيه، ومين رسمها؟';
  const p = (text, answer, search) => q(text, answer, { search, type: 'image', width: 1280 });
  return {
    paid: {
      200: [
        p(name, 'الموناليزا', 'Mona Lisa Leonardo da Vinci'),
        p(name, 'ليلة النجوم (The Starry Night)', 'Van Gogh Starry Night Google Art Project'),
        p(name, 'الصرخة (The Scream)', 'Edvard Munch The Scream 1893'),
        p(name, 'العشاء الأخير', 'Leonardo da Vinci The Last Supper'),
      ],
      400: [
        p(who, 'يوهانس فيرمير (الفتاة ذات القرط اللؤلؤي)', 'Girl with a Pearl Earring Vermeer'),
        p(who, 'ساندرو بوتيتشيلي (ميلاد فينوس)', 'Botticelli The Birth of Venus'),
        p(who, 'مايكل أنجلو (خلق آدم)', 'Michelangelo Creation of Adam'),
        p(who, 'فينسنت فان جوخ (عباد الشمس)', 'Van Gogh Sunflowers National Gallery'),
      ],
      600: [
        p(both, 'الموجة العظيمة قبالة كاناغاوا، لهوكوساي', 'Great Wave off Kanagawa Hokusai'),
        p(both, 'حراسة الليل، لرامبرانت', 'Rembrandt The Night Watch'),
        p(both, 'القبلة، لجوستاف كليمت', 'Gustav Klimt The Kiss'),
        p(both, 'انطباع، شروق الشمس، لكلود مونيه', 'Monet Impression Sunrise'),
      ],
    },
    free: {
      200: [
        p(who, 'فينسنت فان جوخ (صورة شخصية ليه)', 'Van Gogh self-portrait 1887 Art Institute'),
        p(who, 'كلود مونيه (زنابق الماء)', 'Claude Monet Water Lilies'),
      ],
      400: [
        p(who, 'جرانت وود (القوطية الأمريكية)', 'Grant Wood American Gothic'),
        p(who, 'يان فان آيك (صورة آرنولفيني)', 'Van Eyck Arnolfini Portrait'),
      ],
      600: [
        p(both, 'لاس مينيناس (الوصيفات)، لدييجو فيلاثكيث', 'Las Meninas Velazquez'),
        p(both, 'حديقة المسرّات الأرضية، لهيرونيموس بوش', 'Garden of Earthly Delights Bosch'),
      ],
    },
    trial: p(who, 'فينسنت فان جوخ (تراس المقهى بالليل)', 'Van Gogh Cafe Terrace at Night'),
  };
}

function animalSounds() {
  const t = 'الصوت ده بتاع أنهي حيوان؟';
  const a = (answer, search) => q(t, answer, { search, type: 'audio' });
  return {
    paid: {
      200: [a('أسد', 'Panthera leo roaring'), a('كلب', 'dog barking'), a('قطة', 'cat meow'), a('ديك', 'rooster crowing')],
      400: [q(t, 'حمار', { commons: '157763 felix-blume a-donkey-is-braying-in-his-enclosure-in-south-of-france.wav', type: 'audio' }), a('بقرة', 'cow moo'), a('خروف', 'sheep bleat'), q(t, 'بطة', { commons: 'Pekin duck & mallard.ogg', type: 'audio' })],
      600: [a('فيل', 'elephant trumpet'), a('ديب', 'wolf howl'), a('بومة', 'owl hoot'), a('دولفين', 'dolphin')],
    },
    free: {
      200: [a('حصان', 'horse neigh'), a('معزة', 'goat bleat')],
      400: [a('ضفدع', 'frog croak'), a('غراب', 'carrion crow call Corvus')],
      600: [a('ضبع', 'spotted hyena call'), a('صرصار الليل', 'cricket chirping')],
    },
    trial: a('حمامة', 'pigeon cooing'),
  };
}

function instruments() {
  const t = 'الصوت ده بتاع أنهي آلة؟';
  const i = (answer, search) => q(t, answer, { search, type: 'audio' });
  return {
    paid: {
      200: [i('بيانو', 'piano solo'), i('جيتار', 'acoustic guitar'), i('طبلة', 'darbuka'), i('كمان', 'Bach violin partita')],
      400: [i('عود', 'oud'), q(t, 'جيتار باص (Bass guitar)', { commons: 'Fretless bass solo - harmonics.ogg', type: 'audio' }), i('ساكسفون', 'saxophone'), i('أكورديون', 'accordion')],
      600: [i('قانون', 'qanun kanun zither'), i('هارب', 'harp glissando'), q(t, 'تشيلو', { commons: 'Bach Cello Suite BWV 1008 Gigue.ogg', type: 'audio' }), q(t, 'كلارينيت', { commons: 'Clarinet lead sample.oga', type: 'audio' })],
    },
    free: {
      200: [i('درامز', 'drum kit'), i('ترومبيت', 'trumpet')],
      400: [i('فلوت', 'flute'), i('زيلوفون', 'xylophone')],
      600: [i('قربة (Bagpipes)', 'Great Highland bagpipe'), i('سيتار', 'sitar')],
    },
    trial: i('هارمونيكا', 'harmonica'),
  };
}

function space() {
  const v = (text, answer, nasa) => q(text, answer, { nasa });
  return {
    paid: {
      200: [
        q('رواد الفضاء دول ماشيين على إيه؟', 'القمر (أبولو 11)', { nasaId: 'Apollo_11_moonwalk_montage_720p' }),
        v('الظاهرة اللي في الفيديو ده اسمها إيه؟', 'كسوف الشمس', 'total solar eclipse'),
        v('اللي شايفه من الفضاء ده إيه؟', 'إعصار', 'hurricane from space station'),
        v('رائد الفضاء ده بيعمل إيه؟', 'سير في الفضاء (Spacewalk) برّه محطة الفضاء', 'astronauts spacewalk outside International Space Station'),
      ],
      400: [
        q('أول نزول للإنسان على القمر، اللي في الفيديو ده، كان سنة كام؟', '1969 (أبولو 11)', { nasaId: 'Buzz_Descends_Comparison__720p' }),
        v('المركبة دي نزلت على أنهي كوكب؟', 'المريخ', 'Perseverance rover landing Mars'),
        q('الكوكب أبو الحلقات ده اسمه إيه؟', 'زحل', { nasaId: 'GSFC_20121025_Saturn_m11038_Storm' }),
        v('أكبر كوكب في المجموعة الشمسية، اللي في الفيديو، اسمه إيه؟', 'المشتري', 'Jupiter Juno'),
      ],
      600: [
        v('التلسكوب ده اسمه إيه؟', 'جيمس ويب (James Webb)', 'Webb telescope unfolding'),
        v('أول طيارة هليكوبتر طارت على كوكب تاني، اسمها إيه؟', 'إنجنيويتي (Ingenuity) على المريخ', 'Ingenuity Mars helicopter flight'),
        v('اللي بيطلع من سطح الشمس ده اسمه إيه؟', 'توهّج شمسي (Solar flare)', 'solar flare Solar Dynamics Observatory'),
        v('الجسم اللي ليه ديل ده في الفضاء اسمه إيه؟', 'مذنّب', 'comet'),
      ],
    },
    free: {
      200: [
        v('ليه الميه بتطير كده جوه المحطة؟', 'عشان انعدام الجاذبية', 'water in microgravity'),
        q('الكوكب اللي باين من كاميرا المركبة ده إيه؟', 'الأرض', { nasaId: 'art002m1200912231B_SAJ-Jettison_SAW4' }),
      ],
      400: [
        v('البقعة الحمرا الكبيرة دي على أنهي كوكب؟', 'المشتري (البقعة الحمراء العظيمة)', 'Great Red Spot'),
        v('اللي بيتغير في شكل القمر ده اسمه إيه؟', 'أطوار القمر', 'moon phases'),
      ],
      600: [
        v('التلسكوب اللي في الفيديو ده اسمه إيه؟', 'هابل (Hubble)', 'Hubble Space Telescope'),
        v('المركبة دي اسمها إيه؟', 'مكوك الفضاء (Space Shuttle)', 'STS-135 Atlantis launch'),
      ],
    },
    trial: v('اللي في الفيديو ده إيه؟', 'إطلاق صاروخ', 'rocket launch'),
  };
}

function capitals() {
  const c = (country, capital) => q(`عاصمة ${country} إيه؟`, capital);
  return {
    paid: {
      200: [c('فرنسا', 'باريس'), c('اليابان', 'طوكيو'), c('السعودية', 'الرياض'), c('إيطاليا', 'روما')],
      400: [c('كندا', 'أوتاوا'), c('تركيا', 'أنقرة'), c('البرازيل', 'برازيليا'), c('سويسرا', 'برن')],
      600: [c('أستراليا', 'كانبرا'), c('نيجيريا', 'أبوجا'), c('كازاخستان', 'أستانا'), c('ميانمار', 'نايبيداو')],
    },
    free: {
      200: [c('ألمانيا', 'برلين'), c('المغرب', 'الرباط')],
      400: [c('باكستان', 'إسلام آباد'), c('نيوزيلندا', 'ويلينغتون')],
      600: [c('بوليفيا', 'سوكري (الدستورية)، ولاباز مقر الحكومة'), c('سريلانكا', 'سري جاياواردنابورا كوتي')],
    },
    trial: c('إسبانيا', 'مدريد'),
  };
}

function proverbs() {
  const p = (start, end) => q(`كمّل المثل: «${start}...»`, end);
  return {
    paid: {
      200: [
        p('اللي اختشوا', 'ماتوا'),
        p('القرد في عين أمه', 'غزال'),
        p('اللي ما يعرفش يقول', 'عدس'),
        p('إن جالك الطوفان', 'حط ولادك تحت رجليك'),
      ],
      400: [
        p('يا واخد القرد على ماله', 'يروح المال ويفضل القرد على حاله'),
        p('الباب اللي يجيلك منه الريح', 'سدّه واستريح'),
        p('اللي يحضّر العفريت', 'يصرفه'),
        p('امشي عدل', 'يحتار عدوك فيك'),
      ],
      600: [
        p('زي الأطرش في', 'الزفة'),
        p('خد من التل', 'يختل'),
        p('اللي يتلسع من الشوربة', 'ينفخ في الزبادي'),
        p('يموت الزمار و', 'صوابعه بتلعب'),
      ],
    },
    free: {
      200: [p('الجار قبل', 'الدار'), p('اللي فات', 'مات')],
      400: [p('اطبخي يا جارية', 'كلّف يا سيدي'), p('على قد لحافك', 'مد رجليك')],
      600: [p('دخول الحمام مش زي', 'خروجه'), p('إن كان حبيبك عسل', 'ما تلحسوش كله')],
    },
    trial: p('الصبر', 'مفتاح الفرج'),
  };
}

function egyptianFilms() {
  return {
    paid: {
      200: [
        q('مين بطل فيلم «الناظر»؟', 'علاء ولي الدين'),
        q('مين بطلة فيلم «صغيرة على الحب»؟', 'سعاد حسني'),
        q('فيلم «الإرهاب والكباب» بطولة مين؟', 'عادل إمام'),
        q('مين بطل فيلم «اللمبي»؟', 'محمد سعد'),
      ],
      400: [
        q('فيلم «الكيت كات» بطولة مين؟', 'محمود عبد العزيز'),
        q('مين المخرج اللي عمل «باب الحديد» ومثّل فيه دور قناوي؟', 'يوسف شاهين'),
        q('مين غنّى ومثّل في فيلم «أبي فوق الشجرة»؟', 'عبد الحليم حافظ'),
        q('فيلم «سواق الأتوبيس» بطولة مين؟', 'نور الشريف'),
      ],
      600: [
        q('فيلم «المومياء» (1969) إخراج مين؟', 'شادي عبد السلام'),
        q('فيلم «الأرض» ليوسف شاهين عن رواية مين؟', 'عبد الرحمن الشرقاوي'),
        q('رواية «اللص والكلاب» اللي اتعملت فيلم سنة 1962 بتاعة مين؟', 'نجيب محفوظ'),
        q('مين مثّل دور «عتريس» الكبير في «شيء من الخوف»؟', 'محمود مرسي'),
      ],
    },
    free: {
      200: [
        q('مين بطل فيلم «همام في أمستردام»؟', 'محمد هنيدي'),
        q('مين قدّم شخصية «الريس حنفي» في «ابن حميدو»؟', 'عبد الفتاح القصري'),
      ],
      400: [
        q('مين مثّلت دور «فاطمة» في فيلم «الزوجة الثانية»؟', 'سعاد حسني'),
        q('مين بطل فيلم «البيه البواب»؟', 'أحمد زكي'),
      ],
      600: [
        q('فيلم «دعاء الكروان» عن رواية مين؟', 'طه حسين'),
        q('مين أخرج فيلم «الكرنك» (1975)؟', 'علي بدرخان'),
      ],
    },
    trial: q('مين بطل فيلم «عسل أسود»؟', 'أحمد حلمي'),
  };
}

function football() {
  return {
    paid: {
      200: [
        q('كاس العالم 2022 اتلعب في أنهي بلد؟', 'قطر'),
        q('مين كسب كاس العالم 2022؟', 'الأرجنتين'),
        q('كام لاعب لكل فريق جوه الملعب؟', '11'),
        q('الماتش كام دقيقة من غير الوقت بدل الضايع؟', '90 دقيقة'),
      ],
      400: [
        q('محمد صلاح لعب لأنهي نادي إنجليزي قبل ليفربول؟', 'تشيلسي'),
        q('أنهي منتخب كسب كاس العالم أكتر مرة؟', 'البرازيل (5 مرات)'),
        q('أول كاس عالم اتلعب سنة كام؟', '1930 في أوروجواي'),
        q('مصر كسبت كاس الأمم الأفريقية 3 مرات ورا بعض، في أنهي سنين؟', '2006 و2008 و2010'),
      ],
      600: [
        q('مصر لعبت أول كاس عالم ليها سنة كام؟', '1934 في إيطاليا'),
        q('مين كان هدّاف كاس العالم 2018؟', 'هاري كين'),
        q('أول منتخب أفريقي يوصل نص نهائي كاس العالم؟', 'المغرب (2022)'),
        q('مين المدرب اللي كسب مع مصر كاس الأمم 2006 و2008 و2010؟', 'حسن شحاتة'),
      ],
    },
    free: {
      200: [q('الكارت اللي بيطرد اللاعب لونه إيه؟', 'أحمر'), q('أنهي نادي اسمه «القلعة البيضا»؟', 'الزمالك')],
      400: [
        q('محمد صلاح من أنهي محافظة؟', 'الغربية (قرية نجريج)'),
        q('كاس العالم 2026 بيتلعب في أنهي دول؟', 'أمريكا وكندا والمكسيك'),
      ],
      600: [
        q('مين جاب جول مصر قدام هولندا في كاس العالم 1990؟', 'مجدي عبد الغني (ضربة جزاء)'),
        q('مين أكتر لاعب كسب الكورة الدهبية (Ballon d\'Or)؟', 'ليونيل ميسي (8 مرات)'),
      ],
    },
    trial: q('مين كسب كاس العالم 2018؟', 'فرنسا'),
  };
}

function science() {
  return {
    paid: {
      200: [
        q('أقرب كوكب للشمس إيه؟', 'عطارد'),
        q('الميه بتغلي عند كام درجة مئوية؟', '100'),
        q('أكبر عضو في جسم الإنسان إيه؟', 'الجلد'),
        q('النبات بياخد أنهي غاز من الجو؟', 'ثاني أكسيد الكربون'),
      ],
      400: [
        q('الرمز الكيميائي للدهب إيه؟', 'Au'),
        q('جسم الإنسان البالغ فيه كام عضمة؟', '206'),
        q('أسرع حيوان على الأرض إيه؟', 'الفهد'),
        q('مين اكتشف البنسلين؟', 'ألكسندر فليمنج'),
      ],
      600: [
        q('سرعة الضوء تقريبًا قد إيه؟', 'حوالي 300 ألف كيلومتر في الثانية'),
        q('أصلب مادة طبيعية إيه؟', 'الألماس'),
        q('أقرب نجم للأرض بعد الشمس اسمه إيه؟', 'بروكسيما سنتوري'),
        q('أكتر غاز في الهوا اللي حوالينا إيه؟', 'النيتروجين (حوالي 78%)'),
      ],
    },
    free: {
      200: [q('العنكبوت ليه كام رجل؟', '8'), q('الشمس نجم ولا كوكب؟', 'نجم')],
      400: [q('قلب الإنسان فيه كام حجرة؟', '4'), q('أكبر كوكب في المجموعة الشمسية إيه؟', 'المشتري')],
      600: [q('الرمز الكيميائي للصوديوم إيه؟', 'Na'), q('مين صاحب النظرية النسبية؟', 'ألبرت أينشتاين')],
    },
    trial: q('أكبر محيط في العالم إيه؟', 'المحيط الهادي'),
  };
}

function acting() {
  const w = (word) => q(word, word);
  return {
    paid: {
      200: [w('أسد'), w('طيارة'), w('سباحة'), w('تليفون')],
      400: [w('طبّاخ'), w('دكتور أسنان'), w('مصوّر'), w('حلّاق')],
      600: [w('برج إيفل'), w('فيلم رعب'), w('عريس'), w('روبوت')],
    },
    free: {
      200: [w('قطة'), w('كورة')],
      400: [w('ساعي البريد'), w('عسكري مرور')],
      600: [w('نينجا'), w('مومياء')],
    },
    trial: w('كرة السلة'),
  };
}
