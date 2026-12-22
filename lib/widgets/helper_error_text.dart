import '../services/helper_client.dart';
import '../state/installer_state.dart';

/// User-facing text for a helper failure. These refusals share INVALID_REQUEST
/// and are told apart by the helper's fixed message; everything else keeps the
/// generic text with the error code.
String helperErrorText(InstallerState state, HelperException error) {
  if (error.code == 'INVALID_REQUEST') {
    switch (error.message) {
      case 'ESP contains another operating system.':
        return state.t('manual_esp_has_os');
      case 'ESP could not be inspected and cannot be formatted.':
        return state.t('manual_esp_unreadable');
      case 'The old /boot was not unmounted cleanly.':
        return state.t('replace_boot_unclean');
    }
  }
  return '${state.t('helper_error')} (${error.code})';
}
