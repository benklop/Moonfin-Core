import 'dart:convert';

import 'package:flutter/services.dart';

import '../../util/platform_detection.dart';

/// Sign-in details handed to the app by whoever set the device up. They hold
/// nothing secret: users are signed in with Jellyfin's own Quick Connect.
///
/// On Android they come from the app's managed configuration, set by an MDM,
/// or from `adb shell content call` to the provisioning provider when there
/// is no MDM. Both arrive here in the same shape. See
/// android/app/src/main/res/xml/app_restrictions.xml for the keys.
class ManagedProvisioning {
  /// Where the details came from: `managed` for an MDM, `adb` for ADB.
  final String source;
  final String? serverUrl;
  final String? deviceId;

  /// How many users to sign in. Each one takes a Quick Connect request of
  /// its own, approved on the server (by a pre-armed grant, or by a person
  /// with the code). No credentials ever reach the device this way.
  final int userCount;

  /// Raised by the provisioner on every change. Null means the details are
  /// applied on every launch.
  final int? revision;

  /// Hide sign out, add user and server changes on a device set up for
  /// someone else.
  final bool lockServer;

  const ManagedProvisioning({
    required this.source,
    this.serverUrl,
    this.deviceId,
    this.userCount = 0,
    this.revision,
    this.lockServer = false,
  });

  static const _channel = MethodChannel('org.moonfin.androidtv/provisioning');

  /// The device's provisioning, or null when it has none or the platform
  /// offers none.
  static Future<ManagedProvisioning?> read() async {
    if (!PlatformDetection.isAndroid) return null;
    try {
      return parse(await _channel.invokeMethod<String>('read'));
    } on MissingPluginException {
      // An engine started without the activity, for background audio.
      return null;
    } on PlatformException {
      return null;
    }
  }

  /// Calls [onChanged] when the provisioning changes while the app is open.
  static void listen(Future<void> Function() onChanged) {
    if (!PlatformDetection.isAndroid) return;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'changed') await onChanged();
    });
  }

  /// Parses the JSON object the platform side hands over. Anything that
  /// isn't usable is left out rather than failing the whole configuration.
  static ManagedProvisioning? parse(String? json) {
    if (json == null || json.trim().isEmpty) return null;
    final Object? decoded;
    try {
      decoded = jsonDecode(json);
    } on FormatException {
      return null;
    }
    if (decoded is! Map) return null;

    String? text(Object? value) {
      if (value is! String) return null;
      final trimmed = value.trim();
      return trimmed.isEmpty ? null : trimmed;
    }

    int? number(Object? value) => switch (value) {
      final int v => v,
      final num v => v.toInt(),
      final String v => int.tryParse(v.trim()),
      _ => null,
    };

    final revision = number(decoded['config_revision']);
    // A handful at most: each is a sign-in request on the server.
    final userCount = (number(decoded['user_count']) ?? 0).clamp(0, 20);

    final lock = decoded['lock_server'];

    return ManagedProvisioning(
      source: text(decoded['source']) ?? 'managed',
      serverUrl: text(decoded['server_url']),
      deviceId: text(decoded['device_id']),
      userCount: userCount,
      revision: revision,
      lockServer: lock == true || lock == 'true',
    );
  }
}
