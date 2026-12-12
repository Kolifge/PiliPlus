import 'dart:convert';

import 'package:crypto/crypto.dart';

/// Endpoints and request formats of the community SponsorBlock server, see
/// https://github.com/BilibiliSponsorBlock/plugin
abstract final class SponsorBlockApi {
  static const String skipSegments = 'skipSegments';
  static const String voteOnSponsorTime = 'voteOnSponsorTime';
  static const String viewedVideoSponsorTime = 'viewedVideoSponsorTime';
  static const String portVideo = 'portVideo';

  static const String userInfo = 'userInfo';
  static const String ready = 'ready';

  /// [path] followed by [params] as a query string, skipping null values.
  static String withQuery(String path, Map<String, Object?> params) {
    final query = [
      for (final MapEntry(:key, :value) in params.entries)
        if (value != null)
          '${Uri.encodeQueryComponent(key)}='
              '${Uri.encodeQueryComponent('$value')}',
    ].join('&');
    return query.isEmpty ? path : '$path?$query';
  }

  /// Path listing the ported videos whose bvID hashes to the same first four
  /// characters as [bvid].
  static String portVideoPath(String bvid) {
    final hash = sha256.convert(utf8.encode(bvid)).toString();
    return '$portVideo/${hash.substring(0, 4)}';
  }

  /// YouTube id bound to [bvid] and [cid] in a portVideo listing, if any.
  static String? matchPortVideo(List entries, String bvid, int cid) {
    for (final entry in entries) {
      if (entry is Map &&
          entry['bvID'] == bvid &&
          '${entry['cid']}' == '$cid') {
        return entry['ytbID'] as String?;
      }
    }
    return null;
  }
}
