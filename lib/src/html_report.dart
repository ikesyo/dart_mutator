import 'dart:convert';

/// HTML reporter (batch 10): renders a run's schema-v2 report
/// with the mutation-testing-elements web component, following
/// the standard Stryker approach — a single HTML file with the
/// report JSON inlined in a `application/json` script block and
/// assigned to a `<mutation-test-report-app>` element by a small
/// inline script. The component itself is loaded from a CDN, so
/// viewing the report needs network access; the data is exactly
/// what the JSON reporter emits.

/// The pinned mutation-testing-elements release the generated
/// page loads. Pinned exactly so a report renders the same way
/// for every reader (and a bad upstream release cannot change
/// or break old reports).
const mutationTestingElementsVersion = '3.9.0';

/// Where the component script is loaded from.
const mutationTestingElementsCdnUrl =
    'https://unpkg.com/mutation-testing-elements'
    '@$mutationTestingElementsVersion'
    '/dist/mutation-test-elements.js';

/// The HTML report path for a JSON report at [jsonReportPath]:
/// a `.json` suffix becomes `.html`; anything else gains one.
String htmlReportPathFor(String jsonReportPath) {
  if (jsonReportPath.endsWith('.json')) {
    return '${jsonReportPath.substring(0, jsonReportPath.length - 5)}.html';
  }
  return '$jsonReportPath.html';
}

/// Builds the single-file HTML report for [report] (the same map
/// the JSON reporter writes).
String buildHtmlReport(Map<String, Object?> report, {String title = ''}) {
  final json = const JsonEncoder.withIndent('  ').convert(report);
  // The JSON sits inside a <script> block: a literal `</script>`
  // in a string value (say, in a mutated file's source) would end
  // the block early and break the page. `<` only ever occurs
  // inside JSON string values, where the \u003c escape is valid
  // JSON and JSON.parse restores the exact character.
  final safeJson = json.replaceAll('<', r'\u003c');
  final titleSuffix = title.isEmpty ? '' : ' — ${_escapeHtml(title)}';
  return '''
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Mutation report$titleSuffix — dart_mutator</title>
<script src="$mutationTestingElementsCdnUrl"></script>
</head>
<body>
<mutation-test-report-app title-postfix="dart_mutator">
  Your report is loading&hellip;
</mutation-test-report-app>
<script type="application/json" id="mutation-report-data">
$safeJson
</script>
<script>
  document.querySelector('mutation-test-report-app').report =
    JSON.parse(document.getElementById('mutation-report-data').textContent);
</script>
</body>
</html>
''';
}

String _escapeHtml(String text) => text
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;');
