import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

import '../finance/receipt_pdf.dart';
import 'report_table.dart';

// ------------------------------------------------------------------ Excel

/// A report as an .xlsx workbook: title block, a bold grey header row frozen in place,
/// formatted cells, a bold totals row and the summary below.
Uint8List xlsxReport(ReportTable t, String orgName, String generatedAt) {
  final rows = <String>[];
  var r = 0;
  final widths = List<int>.filled(t.columns.length < 2 ? 2 : t.columns.length, 10);

  String ref(int col, int row) => '${_colName(col)}${row + 1}';
  void track(int col, String text) {
    if (col < widths.length && text.length + 2 > widths[col]) widths[col] = (text.length + 2).clamp(10, 60);
  }

  String str(int col, int row, String v, [int style = 0]) {
    track(col, v);
    return '<c r="${ref(col, row)}" t="inlineStr"${style == 0 ? '' : ' s="$style"'}><is><t xml:space="preserve">${_esc(v)}</t></is></c>';
  }

  String numCell(int col, int row, num v, int style) {
    track(col, formatCell(v, ColType.number));
    return '<c r="${ref(col, row)}" s="$style"><v>$v</v></c>';
  }

  String empty(int col, int row, int style) => '<c r="${ref(col, row)}" s="$style"/>';

  /// A cell by column type; [totals] adds bold + top border (except non-dates in date columns).
  String cell(int col, int row, Col c, Object? v, {bool totals = false}) {
    final base = totals ? 4 : 0;
    if (v == null) return totals ? empty(col, row, _sTotalText) : '';
    switch (c.type) {
      case ColType.money:
        return numCell(col, row, v as num, _sMoney + base);
      case ColType.number:
        return numCell(col, row, v as num, _sNumber + base);
      case ColType.percent:
        return numCell(col, row, (v as num) / 100, _sPercent + base);
      case ColType.date:
        final d = v is String ? DateTime.tryParse(v) : null;
        if (d == null) return str(col, row, v.toString());
        track(col, v as String);
        final serial = DateTime.utc(d.year, d.month, d.day).difference(DateTime.utc(1899, 12, 30)).inDays;
        return '<c r="${ref(col, row)}" s="${_sDate + base}"><v>$serial</v></c>';
      case ColType.text:
        return str(col, row, v.toString(), totals ? _sTotalText : 0);
    }
  }

  void row(List<String> cells, {double? height}) {
    rows.add('<row r="${r + 1}"${height == null ? '' : ' ht="$height" customHeight="1"'}>${cells.join()}</row>');
    r++;
  }

  row([str(0, r, t.title, _sTitle)], height: 20);
  row([str(0, r, t.subtitle)]);
  row([str(0, r, '$orgName · Generated $generatedAt', _sMeta)]);
  r++;
  row([for (var i = 0; i < t.columns.length; i++) str(i, r, t.columns[i].label, _sHeader)]);
  for (final data in t.rows) {
    row([for (var i = 0; i < t.columns.length; i++) cell(i, r, t.columns[i], data[t.columns[i].key])]);
  }
  row([for (var i = 0; i < t.columns.length; i++) cell(i, r, t.columns[i], t.totals[t.columns[i].key], totals: true)]);
  if (t.summary.isNotEmpty) {
    r++;
    for (final s in t.summary) {
      row([
        str(0, r, s.label, _sBold),
        numCell(1, r, s.type == ColType.percent ? s.value / 100 : s.value,
            switch (s.type) { ColType.money => _sMoney, ColType.percent => _sPercent, _ => _sNumber }),
      ]);
    }
  }

  final cols = [
    for (var i = 0; i < widths.length; i++) '<col min="${i + 1}" max="${i + 1}" width="${widths[i]}" customWidth="1"/>',
  ].join();
  final sheet = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
      '<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">'
      '<sheetViews><sheetView workbookViewId="0"><pane ySplit="5" topLeftCell="A6" activePane="bottomLeft" state="frozen"/>'
      '</sheetView></sheetViews><cols>$cols</cols><sheetData>${rows.join()}</sheetData></worksheet>';
  final name = t.title.length > 31 ? t.title.substring(0, 31) : t.title;

  final archive = Archive()
    ..addFile(ArchiveFile.string('[Content_Types].xml',
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
        '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
        '<Default Extension="xml" ContentType="application/xml"/>'
        '<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>'
        '<Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>'
        '<Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>'
        '</Types>'))
    ..addFile(ArchiveFile.string('_rels/.rels',
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
        '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>'
        '</Relationships>'))
    ..addFile(ArchiveFile.string('xl/workbook.xml',
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" '
        'xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">'
        '<sheets><sheet name="${_esc(name)}" sheetId="1" r:id="rId1"/></sheets></workbook>'))
    ..addFile(ArchiveFile.string('xl/_rels/workbook.xml.rels',
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
        '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>'
        '<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>'
        '</Relationships>'))
    ..addFile(ArchiveFile.string('xl/styles.xml', _styles))
    ..addFile(ArchiveFile.bytes('xl/worksheets/sheet1.xml', utf8.encode(sheet)));
  return ZipEncoder().encodeBytes(archive);
}

// Style ids (cellXfs order in [_styles]); +4 gives the bold, top-bordered totals variant.
const _sTitle = 1, _sMeta = 2, _sHeader = 3, _sMoney = 4, _sNumber = 5, _sPercent = 6, _sDate = 7;
const _sTotalText = 12, _sBold = 13;

const _styles = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
    '<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">'
    '<numFmts count="4"><numFmt numFmtId="164" formatCode="#,##0.00"/><numFmt numFmtId="165" formatCode="#,##0.##"/>'
    '<numFmt numFmtId="166" formatCode="0.0%"/><numFmt numFmtId="167" formatCode="yyyy-mm-dd"/></numFmts>'
    '<fonts count="4"><font><sz val="11"/><name val="Calibri"/></font>'
    '<font><b/><sz val="14"/><name val="Calibri"/></font>'
    '<font><i/><sz val="11"/><color rgb="FF808080"/><name val="Calibri"/></font>'
    '<font><b/><sz val="11"/><name val="Calibri"/></font></fonts>'
    '<fills count="3"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill>'
    '<fill><patternFill patternType="solid"><fgColor rgb="FFC0C0C0"/><bgColor indexed="64"/></patternFill></fill></fills>'
    '<borders count="3"><border><left/><right/><top/><bottom/><diagonal/></border>'
    '<border><left/><right/><top/><bottom style="thin"/><diagonal/></border>'
    '<border><left/><right/><top style="thin"/><bottom/><diagonal/></border></borders>'
    '<cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>'
    '<cellXfs count="14">'
    '<xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/>' // 0 default
    '<xf numFmtId="0" fontId="1" fillId="0" borderId="0" xfId="0" applyFont="1"/>' // 1 title
    '<xf numFmtId="0" fontId="2" fillId="0" borderId="0" xfId="0" applyFont="1"/>' // 2 meta
    '<xf numFmtId="0" fontId="3" fillId="2" borderId="1" xfId="0" applyFont="1" applyFill="1" applyBorder="1"/>' // 3 header
    '<xf numFmtId="164" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/>' // 4 money
    '<xf numFmtId="165" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/>' // 5 number
    '<xf numFmtId="166" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/>' // 6 percent
    '<xf numFmtId="167" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/>' // 7 date
    '<xf numFmtId="164" fontId="3" fillId="0" borderId="2" xfId="0" applyNumberFormat="1" applyFont="1" applyBorder="1"/>' // 8
    '<xf numFmtId="165" fontId="3" fillId="0" borderId="2" xfId="0" applyNumberFormat="1" applyFont="1" applyBorder="1"/>' // 9
    '<xf numFmtId="166" fontId="3" fillId="0" borderId="2" xfId="0" applyNumberFormat="1" applyFont="1" applyBorder="1"/>' // 10
    '<xf numFmtId="167" fontId="3" fillId="0" borderId="2" xfId="0" applyNumberFormat="1" applyFont="1" applyBorder="1"/>' // 11
    '<xf numFmtId="0" fontId="3" fillId="0" borderId="2" xfId="0" applyFont="1" applyBorder="1"/>' // 12 totals text
    '<xf numFmtId="0" fontId="3" fillId="0" borderId="0" xfId="0" applyFont="1"/>' // 13 bold
    '</cellXfs></styleSheet>';

String _colName(int i) {
  var n = i + 1;
  var s = '';
  while (n > 0) {
    final rem = (n - 1) % 26;
    s = String.fromCharCode(65 + rem) + s;
    n = (n - 1) ~/ 26;
  }
  return s;
}

String _esc(String s) => s
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;')
    .replaceAll(RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f]'), '');

// ------------------------------------------------------------------ PDF

/// A report as a PDF: landscape A4 when there are more than six columns, the header row
/// repeated on every page, totals in bold and the summary below.
Future<Uint8List> pdfReport(ReportTable t, String orgName, String generatedAt) async {
  final format = t.columns.length > 6 ? PdfPageFormat.a4.landscape : PdfPageFormat.a4;
  final bold9 = pw.TextStyle(fontWeight: pw.FontWeight.bold, fontSize: 9);
  const plain9 = pw.TextStyle(fontSize: 9);
  pw.Alignment align(Col c) => c.numeric ? pw.Alignment.centerRight : pw.Alignment.centerLeft;
  pw.Widget text(String s, pw.TextStyle style, pw.Alignment a, double pad) =>
      pw.Container(alignment: a, padding: pw.EdgeInsets.all(pad), child: pw.Text(pdfSafe(s), style: style));

  final rows = <pw.TableRow>[
    pw.TableRow(
      repeat: true,
      decoration: const pw.BoxDecoration(color: PdfColor.fromInt(0xffe6e6e6)),
      children: [for (final c in t.columns) text(c.label, bold9, align(c), 4)],
    ),
    for (final r in t.rows)
      pw.TableRow(children: [for (final c in t.columns) text(formatCell(r[c.key], c.type), plain9, align(c), 3)]),
    pw.TableRow(
      decoration: const pw.BoxDecoration(border: pw.Border(top: pw.BorderSide(width: 1.2))),
      children: [for (final c in t.columns) text(formatCell(t.totals[c.key], c.type), bold9, align(c), 3)],
    ),
  ];

  final doc = pw.Document();
  doc.addPage(pw.MultiPage(
    pageFormat: format.copyWith(marginLeft: 30, marginRight: 30, marginTop: 30, marginBottom: 40),
    footer: (context) => pdfFooter(context, orgName),
    build: (context) => [
      pw.Text(pdfSafe(orgName),
          style: pw.TextStyle(fontWeight: pw.FontWeight.bold, fontSize: 11, color: PdfColor.fromInt(0xff3c3c3c))),
      pw.Text(pdfSafe(t.title), style: pw.TextStyle(fontWeight: pw.FontWeight.bold, fontSize: 15)),
      pw.Text(pdfSafe(t.subtitle), style: plain9),
      pw.Text('Generated $generatedAt', style: const pw.TextStyle(fontSize: 8, color: PdfColors.grey)),
      pw.SizedBox(height: 9),
      if (t.rows.isEmpty)
        pw.Table(border: pw.TableBorder.all(width: 0.5), children: [
          rows.first,
          pw.TableRow(children: [
            pw.Padding(padding: const pw.EdgeInsets.all(6), child: pw.Text('No data for the selected filters', style: plain9)),
            for (var i = 1; i < t.columns.length; i++) pw.SizedBox(),
          ]),
          rows.last,
        ])
      else
        pw.Table(border: pw.TableBorder.all(width: 0.5), children: rows),
      if (t.summary.isNotEmpty) ...[
        pw.SizedBox(height: 9),
        pw.SizedBox(
          width: format.availableWidth * 0.45,
          child: pw.Table(border: pw.TableBorder.all(width: 0.5), children: [
            for (final s in t.summary)
              pw.TableRow(children: [
                text(s.label, bold9, pw.Alignment.centerLeft, 3),
                text(formatCell(s.value, s.type), plain9, pw.Alignment.centerRight, 3),
              ]),
          ]),
        ),
      ],
    ],
  ));
  return doc.save();
}
