/**
 * Hatl3ab content sheet -> Supabase.
 *
 * Paste this file into the sheet's Apps Script editor (Extensions > Apps Script),
 * then use the "هتلعب" menu: "إعدادات الاتصال" once, then "جهّز الشيت" once.
 * Publishing: tick the "انشر" checkbox on the "النشر" tab (works from the
 * Google Sheets mobile app too), or use the menu.
 *
 * Nothing is ever deleted in the database: untick "مفعّل" to hide a row.
 * See docs/GOOGLE_SHEETS.md for the full guide.
 */

// ---------------------------------------------------------------------------
// Layout
// ---------------------------------------------------------------------------
var TABS = {
  publish: 'النشر',
  sections: 'الأقسام',
  categories: 'الفئات',
  questions: 'الأسئلة',
};

var HEADERS = {
  sections: ['الكود', 'الاسم عربي', 'الاسم إنجليزي', 'الترتيب', 'مفعّل', 'الحالة', 'للاختيار'],
  categories: ['الكود', 'القسم', 'الاسم عربي', 'الاسم إنجليزي', 'الوصف عربي', 'الوصف إنجليزي',
    'صورة الفئة (لينك)', 'الترتيب', 'مفعّل', 'الحالة', 'للاختيار'],
  questions: ['الكود', 'الفئة', 'النوع', 'النقط', 'السؤال', 'ميديا السؤال (لينك)', 'الإجابة',
    'ميديا الإجابة (لينك)', 'مفعّل', 'الحالة'],
};

// 1-based column numbers.
var COL = {
  sections: { code: 1, nameAr: 2, nameEn: 3, sort: 4, active: 5, status: 6, label: 7 },
  categories: { code: 1, section: 2, nameAr: 3, nameEn: 4, descAr: 5, descEn: 6, image: 7, sort: 8,
    active: 9, status: 10, label: 11 },
  questions: { code: 1, category: 2, kind: 3, value: 4, question: 5, questionMedia: 6, answer: 7,
    answerMedia: 8, active: 9, status: 10 },
};

var CODE_FORMAT = {
  sections: { prefix: 'SEC-', width: 4 },
  categories: { prefix: 'CAT-', width: 4 },
  questions: { prefix: 'Q-', width: 5 },
};

var KINDS = { 'مدفوع': 'paid', 'مجاني': 'free', 'تجريبي': 'preview' };
var POINT_VALUES = ['200', '400', '600'];      // must match app_settings.point_values
var MAX_ROWS = 3000;                            // rows prepared with dropdowns
var MB = 1024 * 1024;
// Size limits come from the server (app_settings.media_max_bytes, returned by
// the media plan as max_bytes): category image 500 KB, image 2 MB, audio 5 MB,
// video 15 MB.
var EXT_TYPE = { jpg: 'image', jpeg: 'image', png: 'image', webp: 'image', mp4: 'video',
  mp3: 'audio', m4a: 'audio', aac: 'audio' };
var MIME = { jpg: 'image/jpeg', jpeg: 'image/jpeg', png: 'image/png', webp: 'image/webp',
  mp4: 'video/mp4', mp3: 'audio/mpeg', m4a: 'audio/mp4', aac: 'audio/aac' };
var PAGE_HOSTS = /(^|\.)(youtube\.com|youtu\.be|instagram\.com|tiktok\.com|facebook\.com|fb\.watch|x\.com|twitter\.com)$/i;
var TIME_ZONE = 'Africa/Cairo';

var OK = '✓ اتنشر';
var EDITED = '• اتعدّل، لسه ماتنشرش';
var FAIL = '✗ ';

// ---------------------------------------------------------------------------
// Menu
// ---------------------------------------------------------------------------
function onOpen() {
  SpreadsheetApp.getUi()
    .createMenu('هتلعب')
    .addItem('انشر دلوقتي', 'publishNow')
    .addSeparator()
    .addItem('جهّز الشيت', 'setupSheet')
    .addItem('إعدادات الاتصال', 'askConnection')
    .addToUi();
}

function askConnection() {
  var ui = SpreadsheetApp.getUi();
  var props = PropertiesService.getScriptProperties();

  var url = ui.prompt('إعدادات الاتصال (1/2)',
    'لينك مشروع Supabase، زي: https://abcd1234.supabase.co', ui.ButtonSet.OK_CANCEL);
  if (url.getSelectedButton() !== ui.Button.OK) return;
  var secret = ui.prompt('إعدادات الاتصال (2/2)',
    'كلمة سر النشر (CONTENT_PUBLISH_SECRET). مش بتتحفظ جوه الشيت.', ui.ButtonSet.OK_CANCEL);
  if (secret.getSelectedButton() !== ui.Button.OK) return;

  props.setProperty('SUPABASE_URL', url.getResponseText().trim().replace(/\/+$/, ''));
  props.setProperty('PUBLISH_SECRET', secret.getResponseText().trim());
  ui.alert('تم حفظ إعدادات الاتصال.');
}

// ---------------------------------------------------------------------------
// Setup: tabs, headers, dropdowns, checkboxes, colors, protection, trigger.
// Safe to run again: it never deletes data.
// ---------------------------------------------------------------------------
function setupSheet() {
  var ss = SpreadsheetApp.getActive();
  ss.setSpreadsheetTimeZone(TIME_ZONE);

  var publish = getOrCreate_(ss, TABS.publish);
  var sections = getOrCreate_(ss, TABS.sections);
  var categories = getOrCreate_(ss, TABS.categories);
  var questions = getOrCreate_(ss, TABS.questions);

  // ---- النشر ----
  publish.setRightToLeft(true);
  publish.getRange('A1:A5').setValues([['انشر'], ['آخر نشر'], ['اترفع'], ['فيه غلط'], ['الحالة']])
    .setFontWeight('bold');
  publish.getRange('B1').insertCheckboxes();
  publish.getRange('A7').setValue('علّم على «انشر» عشان ترفع التعديلات. العلامة بتتشال لوحدها لما النشر يخلص.');
  publish.setColumnWidth(1, 120).setColumnWidth(2, 320);

  // ---- data tabs ----
  prepareDataTab_(sections, 'sections');
  prepareDataTab_(categories, 'categories');
  prepareDataTab_(questions, 'questions');

  // Dropdown labels "CODE · name" (hidden helper columns).
  sections.getRange(2, COL.sections.label)
    .setFormula('=ARRAYFORMULA(IF(A2:A="","",A2:A&" · "&B2:B))');
  categories.getRange(2, COL.categories.label)
    .setFormula('=ARRAYFORMULA(IF(A2:A="","",A2:A&" · "&C2:C))');
  sections.hideColumns(COL.sections.label);
  categories.hideColumns(COL.categories.label);

  setDropdownFromRange_(categories, COL.categories.section,
    sections.getRange(2, COL.sections.label, MAX_ROWS, 1));
  setDropdownFromRange_(questions, COL.questions.category,
    categories.getRange(2, COL.categories.label, MAX_ROWS, 1));
  setDropdownFromList_(questions, COL.questions.kind, Object.keys(KINDS));
  setDropdownFromList_(questions, COL.questions.value, POINT_VALUES);

  installEditTrigger_();
  ss.setActiveSheet(publish);
  SpreadsheetApp.getUi().alert('الشيت جاهز ✓');
}

function getOrCreate_(ss, name) {
  return ss.getSheetByName(name) || ss.insertSheet(name);
}

function prepareDataTab_(sheet, tab) {
  var headers = HEADERS[tab];
  var cols = COL[tab];
  sheet.setRightToLeft(true);
  sheet.getRange(1, 1, 1, headers.length).setValues([headers])
    .setFontWeight('bold').setBackground('#430272').setFontColor('#FFFFFF');
  sheet.setFrozenRows(1);
  if (sheet.getMaxRows() < MAX_ROWS + 1) {
    sheet.insertRowsAfter(sheet.getMaxRows(), MAX_ROWS + 1 - sheet.getMaxRows());
  }

  sheet.getRange(2, cols.active, MAX_ROWS, 1).insertCheckboxes();
  sheet.getRange(1, 1, MAX_ROWS + 1, headers.length).setWrap(true).setVerticalAlignment('top');
  sheet.setColumnWidth(cols.code, 90);
  sheet.setColumnWidth(cols.status, 220);

  // Red rows when the status starts with ✗.
  var statusLetter = columnLetter_(cols.status);
  var rule = SpreadsheetApp.newConditionalFormatRule()
    .whenFormulaSatisfied('=LEFT($' + statusLetter + '2,1)="✗"')
    .setBackground('#F8D7DA')
    .setRanges([sheet.getRange(2, 1, MAX_ROWS, headers.length)])
    .build();
  sheet.setConditionalFormatRules([rule]);

  // Code and status are written by the script (warning only, so it still can).
  [cols.code, cols.status].forEach(function (c) {
    var range = sheet.getRange(1, c, MAX_ROWS + 1, 1);
    var existing = sheet.getProtections(SpreadsheetApp.ProtectionType.RANGE).filter(function (p) {
      return p.getRange().getA1Notation() === range.getA1Notation();
    });
    if (!existing.length) {
      range.protect().setDescription('بيتكتب أوتوماتيك').setWarningOnly(true);
    }
  });
}

function setDropdownFromRange_(sheet, col, sourceRange) {
  var rule = SpreadsheetApp.newDataValidation().requireValueInRange(sourceRange, true)
    .setAllowInvalid(false).build();
  sheet.getRange(2, col, MAX_ROWS, 1).setDataValidation(rule);
}

function setDropdownFromList_(sheet, col, values) {
  var rule = SpreadsheetApp.newDataValidation().requireValueInList(values, true)
    .setAllowInvalid(false).build();
  sheet.getRange(2, col, MAX_ROWS, 1).setDataValidation(rule);
}

function installEditTrigger_() {
  var exists = ScriptApp.getProjectTriggers().some(function (t) {
    return t.getHandlerFunction() === 'handleEdit';
  });
  if (!exists) {
    ScriptApp.newTrigger('handleEdit').forSpreadsheet(SpreadsheetApp.getActive()).onEdit().create();
  }
}

function columnLetter_(col) {
  var s = '';
  while (col > 0) {
    var m = (col - 1) % 26;
    s = String.fromCharCode(65 + m) + s;
    col = Math.floor((col - 1) / 26);
  }
  return s;
}

// ---------------------------------------------------------------------------
// Installable onEdit trigger: publish checkbox, auto codes, "edited" status.
// ---------------------------------------------------------------------------
function handleEdit(e) {
  var sheet = e.range.getSheet();
  var name = sheet.getName();

  if (name === TABS.publish) {
    if (e.range.getA1Notation() === 'B1' && e.range.getValue() === true) {
      publishNow();
    }
    return;
  }

  var tab = tabKey_(name);
  if (!tab) return;
  var cols = COL[tab];
  var first = Math.max(e.range.getRow(), 2);
  var last = e.range.getLastRow();
  if (last < first) return;

  var lock = LockService.getDocumentLock();
  if (!lock.tryLock(10000)) return;
  try {
    var width = HEADERS[tab].length;
    var values = sheet.getRange(first, 1, last - first + 1, width).getValues();
    for (var i = 0; i < values.length; i++) {
      var row = values[i];
      if (!rowHasContent_(row, cols)) continue;
      var r = first + i;
      if (!row[cols.code - 1]) {
        sheet.getRange(r, cols.code).setValue(nextCode_(tab, sheet));
        sheet.getRange(r, cols.active).setValue(true);
      }
      sheet.getRange(r, cols.status).setValue(EDITED);
    }
  } finally {
    lock.releaseLock();
  }
}

function tabKey_(name) {
  for (var key in TABS) {
    if (TABS[key] === name && key !== 'publish') return key;
  }
  return null;
}

// Content = any filled cell except code, status, active and helper columns.
function rowHasContent_(row, cols) {
  var skip = [cols.code, cols.status, cols.active, cols.label];
  for (var c = 1; c <= row.length; c++) {
    if (skip.indexOf(c) !== -1) continue;
    if (String(row[c - 1]).trim() !== '') return true;
  }
  return false;
}

function nextCode_(tab, sheet) {
  var fmt = CODE_FORMAT[tab];
  var props = PropertiesService.getDocumentProperties();
  var key = 'next_' + fmt.prefix;
  var next = Number(props.getProperty(key));
  if (!next) {
    // First time: continue after the biggest code already in the sheet.
    next = 1;
    var last = sheet.getLastRow();
    if (last >= 2) {
      sheet.getRange(2, 1, last - 1, 1).getValues().forEach(function (v) {
        var m = String(v[0]).match(/(\d+)$/);
        if (m) next = Math.max(next, Number(m[1]) + 1);
      });
    }
  }
  props.setProperty(key, String(next + 1));
  return fmt.prefix + ('00000000' + next).slice(-fmt.width);
}

// ---------------------------------------------------------------------------
// Publish
// ---------------------------------------------------------------------------
function publishNow() {
  var ss = SpreadsheetApp.getActive();
  var panel = ss.getSheetByName(TABS.publish);
  var lock = LockService.getDocumentLock();
  if (!lock.tryLock(1000)) {
    panel.getRange('B5').setValue('فيه نشر شغال دلوقتي، استنى لما يخلص');
    return;
  }

  try {
    var props = PropertiesService.getScriptProperties();
    var base = props.getProperty('SUPABASE_URL');
    var secret = props.getProperty('PUBLISH_SECRET');
    if (!base || !secret) {
      throw new Error('إعدادات الاتصال ناقصة: من قايمة «هتلعب» اختار «إعدادات الاتصال»');
    }

    panel.getRange('B5').setValue('جاري النشر...');
    SpreadsheetApp.flush();

    var data = {
      sections: readTab_(ss, 'sections'),
      categories: readTab_(ss, 'categories'),
      questions: readTab_(ss, 'questions'),
    };

    validate_(data);
    uploadMedia_(data, base, secret);

    var payload = {
      sections: toPayload_(data.sections),
      categories: toPayload_(data.categories),
      questions: toPayload_(data.questions),
    };
    var result = callFunction_(base, secret, { action: 'publish', payload: payload });

    var tabsByName = { sections: data.sections, categories: data.categories, questions: data.questions };
    (result.errors || []).forEach(function (err) {
      var rows = tabsByName[err.tab] || [];
      rows.forEach(function (r) {
        if (r.row === err.row) r.error = err.message;
      });
    });

    var failed = 0;
    ['sections', 'categories', 'questions'].forEach(function (tab) {
      failed += writeStatuses_(ss, tab, data[tab]);
    });

    panel.getRange('B2').setValue(Utilities.formatDate(new Date(), TIME_ZONE, 'yyyy-MM-dd HH:mm'));
    panel.getRange('B3').setValue(result.changed || 0);
    panel.getRange('B4').setValue(failed);
    panel.getRange('B5').setValue(failed ? 'اتنشر، وفيه صفوف غلط باللون الأحمر' : 'اتنشر ✓');
  } catch (err) {
    panel.getRange('B5').setValue(FAIL + (err && err.message ? err.message : err));
  } finally {
    panel.getRange('B1').setValue(false);
    lock.releaseLock();
  }
}

// Reads a data tab into row objects; assigns missing codes.
function readTab_(ss, tab) {
  var sheet = ss.getSheetByName(TABS[tab]);
  if (!sheet) throw new Error('التاب «' + TABS[tab] + '» مش موجود: اعمل «جهّز الشيت»');
  var cols = COL[tab];
  var last = sheet.getLastRow();
  if (last < 2) return [];

  var values = sheet.getRange(2, 1, last - 1, HEADERS[tab].length).getValues();
  var rows = [];
  for (var i = 0; i < values.length; i++) {
    var v = values[i];
    if (!rowHasContent_(v, cols)) continue;
    var rowNumber = i + 2;
    var code = String(v[cols.code - 1]).trim();
    if (!code) {
      code = nextCode_(tab, sheet);
      sheet.getRange(rowNumber, cols.code).setValue(code);
      sheet.getRange(rowNumber, cols.active).setValue(true);
      v[cols.active - 1] = true;
    }
    rows.push({ row: rowNumber, code: code, v: v, cols: cols, error: null, data: {} });
  }
  return rows;
}

function cell_(r, key) {
  var value = r.v[r.cols[key] - 1];
  return value === null || value === undefined ? '' : String(value).trim();
}

function codeFromLabel_(label) {
  return String(label).split(' · ')[0].trim();
}

// Checks the rows before sending; bad rows get an error and are not sent.
function validate_(data) {
  data.sections.forEach(function (r) {
    if (!cell_(r, 'nameAr')) r.error = 'ناقص: الاسم عربي';
    r.data = {
      code: r.code, name_ar: cell_(r, 'nameAr'), name_en: cell_(r, 'nameEn'),
      sort: Number(cell_(r, 'sort')) || 0, is_active: r.v[r.cols.active - 1] === true,
    };
  });

  data.categories.forEach(function (r) {
    if (!cell_(r, 'section')) r.error = 'ناقص: القسم';
    else if (!cell_(r, 'nameAr')) r.error = 'ناقص: الاسم عربي';
    r.data = {
      code: r.code, section_code: codeFromLabel_(cell_(r, 'section')),
      name_ar: cell_(r, 'nameAr'), name_en: cell_(r, 'nameEn'),
      description_ar: cell_(r, 'descAr'), description_en: cell_(r, 'descEn'),
      sort: Number(cell_(r, 'sort')) || 0, is_active: r.v[r.cols.active - 1] === true,
    };
    r.media = { image: cell_(r, 'image') };
  });

  data.questions.forEach(function (r) {
    var kind = KINDS[cell_(r, 'kind')];
    var value = cell_(r, 'value');
    if (!cell_(r, 'category')) r.error = 'ناقص: الفئة';
    else if (!kind) r.error = 'ناقص: النوع';
    else if (kind === 'preview' && value) r.error = 'السؤال التجريبي ملوش نقط: سيب «النقط» فاضية';
    else if (kind !== 'preview' && POINT_VALUES.indexOf(value) === -1) r.error = 'ناقص: النقط';
    else if (!cell_(r, 'question')) r.error = 'ناقص: السؤال';
    else if (!cell_(r, 'answer')) r.error = 'ناقص: الإجابة';
    r.data = {
      code: r.code, category_code: codeFromLabel_(cell_(r, 'category')), kind: kind,
      value: kind === 'preview' ? null : Number(value),
      question_text: cell_(r, 'question'), answer_text: cell_(r, 'answer'),
      is_active: r.v[r.cols.active - 1] === true,
    };
    r.media = { question_media: cell_(r, 'questionMedia'), answer_media: cell_(r, 'answerMedia') };
  });
}

// ---------------------------------------------------------------------------
// Media: Drive links and direct file links are copied to Supabase Storage.
// ---------------------------------------------------------------------------
function uploadMedia_(data, base, secret) {
  var refs = {};   // key -> { item, rows: [], blobFn }

  function addRef(r, field, link, bucket) {
    if (!link || r.error) return;
    var parsed;
    try {
      parsed = parseMediaLink_(link);
    } catch (err) {
      r.error = err.message;
      return;
    }
    var key = parsed.source + '|' + parsed.version + '|' + bucket;
    if (!refs[key]) {
      refs[key] = {
        item: { source: parsed.source, version: parsed.version, bucket: bucket, ext: parsed.ext, size: parsed.size },
        size: parsed.size, blob: parsed.blob, rows: [],
      };
    }
    refs[key].rows.push(r);
    r.data[field] = { source: parsed.source, version: parsed.version };
  }

  data.categories.forEach(function (r) { addRef(r, 'image', r.media.image, 'category-images'); });
  data.questions.forEach(function (r) {
    addRef(r, 'question_media', r.media.question_media, 'question-media');
    addRef(r, 'answer_media', r.media.answer_media, 'question-media');
  });

  var keys = Object.keys(refs);
  for (var start = 0; start < keys.length; start += 100) {
    var chunk = keys.slice(start, start + 100);
    var plan = callFunction_(base, secret, {
      action: 'media-plan',
      items: chunk.map(function (k) { return refs[k].item; }),
    });

    plan.items.forEach(function (planned, i) {
      var ref = refs[chunk[i]];
      var fail = function (message) {
        ref.rows.forEach(function (r) { if (!r.error) r.error = message; });
      };
      if (planned.error) return fail(planned.error);
      if (!planned.needs_upload) return;

      try {
        // Drive files were already checked by the server (their size is known);
        // plain links are checked here, after downloading.
        var blob = ref.blob();
        var size = blob.getBytes().length;
        if (planned.max_bytes && size > planned.max_bytes) {
          return fail(tooBigMessage_(ref.item.bucket, planned.media_type, size, planned.max_bytes));
        }
        var res = UrlFetchApp.fetch(base + planned.upload_url, {
          method: 'put',
          contentType: MIME[ref.item.ext],
          payload: blob.getBytes(),
          muteHttpExceptions: true,
        });
        if (res.getResponseCode() >= 300) {
          fail('رفع الملف فشل (' + res.getResponseCode() + ')');
        }
      } catch (err) {
        fail('رفع الملف فشل: ' + err.message);
      }
    });
  }
}

// Returns { source, version, ext, size|null, blob: () => Blob } or throws an Arabic error.
function parseMediaLink_(link) {
  if (!/^https?:\/\//i.test(link)) {
    throw new Error('ده مش لينك: لازم يبدأ بـ https://');
  }

  var driveId = (link.match(/\/d\/([\w-]{20,})/) || link.match(/[?&]id=([\w-]{20,})/) || [])[1];
  if (driveId && /drive\.google\.com|docs\.google\.com/i.test(link)) {
    var file;
    try {
      file = DriveApp.getFileById(driveId);
    } catch (err) {
      throw new Error('مش قادر أفتح الملف ده من Drive: اتأكد إنه متشارك معاك');
    }
    var ext = extOf_(file.getName());
    if (!EXT_TYPE[ext]) throw new Error('نوع الملف مش مدعوم: ' + file.getName());
    return {
      source: 'drive:' + driveId,
      version: file.getLastUpdated().toISOString(),
      ext: ext,
      size: file.getSize(),
      blob: function () { return file.getBlob(); },
    };
  }

  var host = (link.match(/^https?:\/\/([^\/?#]+)/i) || [])[1] || '';
  if (PAGE_HOSTS.test(host)) {
    throw new Error('ده لينك صفحة مش ملف: نزّل الملف نفسه وارفعه على Drive');
  }
  var urlExt = extOf_(link.split(/[?#]/)[0]);
  if (!EXT_TYPE[urlExt]) {
    throw new Error('اللينك لازم يبقى لملف (jpg/png/webp/mp4/mp3/m4a/aac) أو لينك Google Drive');
  }
  return {
    source: 'url:' + link,
    version: '',
    ext: urlExt,
    size: null,
    blob: function () {
      var res = UrlFetchApp.fetch(link, { muteHttpExceptions: true, followRedirects: true });
      if (res.getResponseCode() >= 300) {
        throw new Error('مش قادر أنزّل الملف من اللينك (' + res.getResponseCode() + ')');
      }
      return res.getBlob();
    },
  };
}

// Same wording as the server's private.media_size_error.
function tooBigMessage_(bucket, mediaType, size, maxBytes) {
  var what = bucket === 'category-images' ? 'صورة الفئة'
    : mediaType === 'image' ? 'الصورة'
    : mediaType === 'audio' ? 'الصوت' : 'الفيديو';
  return 'حجم ' + what + ' ' + sizeText_(size) + '، والحد الأقصى ' + sizeText_(maxBytes)
    + '. صغّره وانشر تاني (الطريقة في دليل الشيت)';
}

// 1572864 -> '1.5 ميجا', 800000 -> '782 كيلو'.
function sizeText_(bytes) {
  if (bytes >= MB) return String(Math.round(bytes / MB * 10) / 10) + ' ميجا';
  return String(Math.ceil(bytes / 1024)) + ' كيلو';
}

function extOf_(name) {
  var m = String(name).toLowerCase().match(/\.([a-z0-9]+)$/);
  return m ? m[1] : '';
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------
function toPayload_(rows) {
  return rows.filter(function (r) { return !r.error; }).map(function (r) {
    var out = { row: r.row };
    for (var k in r.data) out[k] = r.data[k];
    return out;
  });
}

function writeStatuses_(ss, tab, rows) {
  if (!rows.length) return 0;
  var sheet = ss.getSheetByName(TABS[tab]);
  var lastRow = rows[rows.length - 1].row;
  var range = sheet.getRange(2, COL[tab].status, lastRow - 1, 1);
  var values = range.getValues();   // one read + one write, fast for big tabs
  var failed = 0;
  rows.forEach(function (r) {
    if (r.error) failed++;
    values[r.row - 2][0] = r.error ? FAIL + r.error : OK;
  });
  range.setValues(values);
  return failed;
}

function callFunction_(base, secret, body) {
  var res = UrlFetchApp.fetch(base + '/functions/v1/content-publish', {
    method: 'post',
    contentType: 'application/json',
    headers: { 'x-publish-secret': secret },
    payload: JSON.stringify(body),
    muteHttpExceptions: true,
  });
  var code = res.getResponseCode();
  if (code === 401) throw new Error('كلمة سر النشر غلط: راجع «إعدادات الاتصال»');
  if (code >= 300) throw new Error('السيرفر رجّع خطأ (' + code + ')، جرّب تاني');
  return JSON.parse(res.getContentText());
}
