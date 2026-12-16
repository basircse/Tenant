/// A report as the apps show it: typed columns, rows keyed by column, a totals row and an
/// optional summary. Values: text as String, money/number/percent as num, dates as `yyyy-MM-dd`.
class ReportTable {
  ReportTable(this.title, this.subtitle, this.columns, this.rows, this.totals, [this.summary = const []]);

  final String title;
  final String subtitle;
  final List<Col> columns;
  final List<Map<String, Object?>> rows;
  final Map<String, Object?> totals;
  final List<SummaryItem> summary;

  Map<String, Object?> toJson() => {
        'title': title,
        'subtitle': subtitle,
        'columns': [for (final c in columns) c.toJson()],
        'rows': rows,
        'totals': totals,
        if (summary.isNotEmpty) 'summary': [for (final s in summary) s.toJson()],
      };
}

enum ColType { text, money, date, number, percent }

class Col {
  const Col(this.key, this.label, this.type);

  final String key;
  final String label;
  final ColType type;

  bool get numeric => type == ColType.money || type == ColType.number || type == ColType.percent;

  Map<String, Object?> toJson() => {'key': key, 'label': label, 'type': type.name};
}

class SummaryItem {
  const SummaryItem(this.label, this.value, this.type);

  final String label;
  final num value;
  final ColType type;

  Map<String, Object?> toJson() => {'label': label, 'value': value, 'type': type.name};
}

/// Number formats shared by the PDF: `#,##0.00`, `#,##0.##`, `0.0%`.
String formatCell(Object? v, ColType type) {
  if (v == null) return '';
  if (v is! num) return v.toString();
  switch (type) {
    case ColType.money:
      return _grouped(v, 2, keepZeros: true);
    case ColType.number:
      return _grouped(v, 2, keepZeros: false);
    case ColType.percent:
      return '${v.toStringAsFixed(1)}%';
    case ColType.text:
    case ColType.date:
      return v.toString();
  }
}

String _grouped(num v, int decimals, {required bool keepZeros}) {
  final negative = v < 0;
  final fixed = v.abs().toStringAsFixed(decimals);
  final dot = fixed.indexOf('.');
  final whole = fixed.substring(0, dot);
  var frac = fixed.substring(dot + 1);
  if (!keepZeros) frac = frac.replaceAll(RegExp(r'0+$'), '');
  final out = StringBuffer();
  for (var i = 0; i < whole.length; i++) {
    if (i > 0 && (whole.length - i) % 3 == 0) out.write(',');
    out.write(whole[i]);
  }
  return '${negative ? '-' : ''}$out${frac.isEmpty ? '' : '.$frac'}';
}
