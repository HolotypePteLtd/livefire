import 'package:web/web.dart' as web;

void main() {
  // Include the visible keyboard shortcut in the accessible search name.
  final search = web.document.querySelector('site-search [data-open-modal]');
  final keys = search?.querySelector('kbd')?.textContent?.trim();
  final label = search?.getAttribute('aria-label');
  if (search != null && label != null && keys != null && keys.isNotEmpty) {
    search.setAttribute('aria-label', '$label $keys');
  }
}
