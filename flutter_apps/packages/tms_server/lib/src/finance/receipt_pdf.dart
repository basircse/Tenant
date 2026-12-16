import 'dart:typed_data';

import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

import '../common/dates.dart';
import '../common/money.dart';
import '../util.dart';

/// Text for the PDF's built-in Helvetica (Latin-1 only), as the cloud server printed it:
/// `৳` → `Tk`, dashes and bullets → `-`, other non-Latin characters → `?`.
String pdfSafe(Object? v) {
  if (v == null) return '';
  return v
      .toString()
      .replaceAll('৳', 'Tk')
      .replaceAll(RegExp('[•–—]'), '-')
      .replaceAll(RegExp(r'[^\u0000-ÿ]'), '?');
}

/// The footer on every generated PDF: `{org} - generated 2026-12-16 21:30` and the page number.
pw.Widget pdfFooter(pw.Context context, String orgName) {
  final t = clock().toUtc().add(businessOffset);
  String two(int v) => v.toString().padLeft(2, '0');
  final stamp = '${iso(Day.utc(t.year, t.month, t.day))} ${two(t.hour)}:${two(t.minute)}';
  final style = const pw.TextStyle(fontSize: 8, color: PdfColors.grey);
  return pw.Row(mainAxisAlignment: pw.MainAxisAlignment.spaceBetween, children: [
    pw.Text(pdfSafe('$orgName - generated $stamp'), style: style),
    pw.Text('Page ${context.pageNumber}', style: style),
  ]);
}

/// The A5 money receipt (staff and tenant downloads).
Future<Uint8List> receiptPdf(Map<String, Object?> r) async {
  final currency = pdfSafe(r['currency']);
  String money(Object? v) => '$currency ${Money.fixed(Money.parse(v) ?? 0)}';
  final label = pw.TextStyle(fontWeight: pw.FontWeight.bold, fontSize: 9);
  const value = pw.TextStyle(fontSize: 9);
  final rows = <List<String>>[
    ['Receipt No', pdfSafe(r['receiptNo'])],
    ['Date', pdfSafe(r['date'])],
    [
      'Tenant',
      pdfSafe(r['tenantName']) + (isBlank(r['tenantCode']) ? '' : ' (${pdfSafe(r['tenantCode'])})'),
    ],
    ['Property / Unit', '${pdfSafe(r['propertyName'])} - ${pdfSafe(r['unitNo'])}'],
    ['Invoice', '${pdfSafe(r['invoiceCode'])} (${pdfSafe(r['billingMonth'])})'],
    ['Invoice total', money(r['invoiceTotal'])],
    ['Amount paid', money(r['amountPaid'])],
    ['Method', pdfSafe(r['method']).replaceAll('_', ' ')],
    if (!isBlank(r['referenceNo'])) ['Reference', pdfSafe(r['referenceNo'])],
    ['Balance after', money(r['balanceAfter'])],
    if (!isBlank(r['remarks'])) ['Remarks', pdfSafe(r['remarks'])],
    ['Received by', pdfSafe(r['receivedBy'])],
  ];
  final org = r['organization'] as String? ?? '';
  final doc = pw.Document();
  doc.addPage(pw.MultiPage(
    pageFormat: PdfPageFormat.a5.copyWith(marginLeft: 30, marginRight: 30, marginTop: 30, marginBottom: 40),
    footer: (context) => pdfFooter(context, org),
    build: (context) => [
      pw.Center(child: pw.Text(pdfSafe(org.toUpperCase()), style: pw.TextStyle(fontWeight: pw.FontWeight.bold, fontSize: 15))),
      pw.Center(
          child: pw.Text('MONEY RECEIPT',
              style: pw.TextStyle(fontWeight: pw.FontWeight.bold, fontSize: 11, color: PdfColor.fromInt(0xff3c3c3c)))),
      pw.SizedBox(height: 9),
      pw.Table(
        columnWidths: {0: const pw.FractionColumnWidth(0.35), 1: const pw.FractionColumnWidth(0.65)},
        children: [
          for (final row in rows)
            pw.TableRow(children: [
              pw.Padding(padding: const pw.EdgeInsets.all(3), child: pw.Text(row[0], style: label)),
              pw.Padding(padding: const pw.EdgeInsets.all(3), child: pw.Text(row[1], style: value)),
            ]),
        ],
      ),
      if (r['voided'] == true) ...[
        pw.SizedBox(height: 9),
        pw.Center(
            child: pw.Text('VOIDED: ${pdfSafe(r['voidReason'])}',
                style: pw.TextStyle(fontWeight: pw.FontWeight.bold, fontSize: 12, color: PdfColors.red))),
      ],
    ],
  ));
  return doc.save();
}
