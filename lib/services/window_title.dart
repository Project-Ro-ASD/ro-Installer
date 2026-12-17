import 'package:flutter/services.dart';

/// Keeps the native window title (task bar, window switcher) in the session
/// language. Flutter's Linux embedder ignores `MaterialApp.title`, so the GTK
/// runner (linux/runner/my_application.cc) exposes `setTitle` on
/// [channelName].
class WindowTitle {
  WindowTitle({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel(channelName);

  static const String channelName = 'ro_installer/window';

  static final WindowTitle instance = WindowTitle();

  final MethodChannel _channel;
  String? _current;

  /// Sends [title] to the runner when it changed since the last call.
  Future<void> update(String title) async {
    if (title.isEmpty || title == _current) {
      return;
    }
    _current = title;
    try {
      await _channel.invokeMethod<void>('setTitle', title);
    } on MissingPluginException {
      // No runner channel (tests, other platforms): nothing to update.
    } on PlatformException {
      _current = null;
    }
  }
}
