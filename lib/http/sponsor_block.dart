import 'dart:convert';

import 'package:PiliPlus/build_config.dart';
import 'package:PiliPlus/common/constants.dart';
import 'package:PiliPlus/http/init.dart';
import 'package:PiliPlus/http/loading_state.dart';
import 'package:PiliPlus/http/sponsor_block_api.dart';
import 'package:PiliPlus/models/common/sponsor_block/post_segment_model.dart';
import 'package:PiliPlus/models/common/sponsor_block/segment_type.dart';
import 'package:PiliPlus/models_new/sponsor_block/segment_item.dart';
import 'package:PiliPlus/models_new/sponsor_block/user_info.dart';
import 'package:PiliPlus/utils/accounts/account.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show kDebugMode;

/// Client of the community SponsorBlock server, see
/// https://github.com/BilibiliSponsorBlock/plugin
abstract final class SponsorBlock {
  static String get _server => Pref.blockServer;

  static Options _options(String method) => Options(
    method: method,
    headers: kDebugMode
        ? null
        : {
            'origin': Constants.appName,
            'x-ext-version': BuildConfig.versionName,
          },
    // Requests are not tied to a Bilibili account, so no credentials are sent.
    // Failures surface through the returned state instead of a toast.
    extra: const {'account': NoAccount(), 'silent': true},
    validateStatus: (status) => true,
  );

  static Error getErrMsg(Response res) {
    String statusMessage = switch (res.statusCode) {
      200 => '意料之外的响应',
      400 => '参数错误',
      403 => '被自动审核机制拒绝',
      404 => '未找到数据',
      409 => '重复提交',
      429 => '提交太快（触发速率控制）',
      500 => '服务器无法获取信息',
      -1 => res.data['message'].toString(), // DioException
      _ => res.statusMessage ?? res.statusCode.toString(),
    };
    if (res.statusCode != null && res.statusCode != -1) {
      final data = res.data;
      if (res.statusCode == 200 ||
          (data is String && data.isNotEmpty && data.length < 200)) {
        statusMessage = '$statusMessage：$data';
      }
    }
    return Error(statusMessage, code: res.statusCode);
  }

  static String get _userAgent => kDebugMode
      ? Constants.userAgent
      : '${Constants.appName}/${BuildConfig.versionName}';

  static String _api(String endpoint) => '$_server/api/$endpoint';

  static Future<Response> _get(String endpoint) => Request().request<Object?>(
    _api(endpoint),
    options: _options('GET'),
  );

  static Future<Response> _post(String endpoint, {Object? data}) =>
      Request().request<Object?>(
        _api(endpoint),
        data: data,
        options: _options('POST'),
      );

  static Future<LoadingState<List<SegmentItemModel>>> getSkipSegments({
    required String bvid,
    required int cid,
  }) async {
    final res = await _get(
      SponsorBlockApi.withQuery(SponsorBlockApi.skipSegments, {
        'videoID': bvid,
        'cid': cid,
      }),
    );

    if (res.statusCode == 200) {
      if (res.data case final List list) {
        return Success([for (final i in list) SegmentItemModel.fromJson(i)]);
      }
    }
    return getErrMsg(res);
  }

  static Future<LoadingState<void>> voteOnSponsorTime({
    required String uuid,
    int? type,
    SegmentType? category,
  }) async {
    assert((type == null) != (category == null));
    final res = await _post(
      SponsorBlockApi.withQuery(SponsorBlockApi.voteOnSponsorTime, {
        'UUID': uuid,
        'type': ?type,
        'category': ?category?.name,
        'userID': Pref.blockUserID,
      }),
    );
    return res.statusCode == 200 ? const Success(null) : getErrMsg(res);
  }

  /// Reports a skip. The server takes [uuid] from the query string.
  static Future<LoadingState<void>> viewedVideoSponsorTime(String uuid) async {
    final res = await _post(
      SponsorBlockApi.withQuery(SponsorBlockApi.viewedVideoSponsorTime, {
        'UUID': uuid,
      }),
      data: const {},
    );
    return res.statusCode == 200 ? const Success(null) : getErrMsg(res);
  }

  static Future<LoadingState<void>> healthCheck() async {
    final res = await _get(SponsorBlockApi.ready);
    return res.statusCode == 200 ? const Success(null) : getErrMsg(res);
  }

  static Future<LoadingState<UserInfo>> userInfo(
    List<String> query, {
    String? userId,
  }) async {
    final res = await _get(
      SponsorBlockApi.withQuery(SponsorBlockApi.userInfo, {
        'userID': userId ?? Pref.blockUserID,
        'values': jsonEncode(query),
      }),
    );
    if (res.statusCode == 200) {
      if (res.data case final Map<String, dynamic> data) {
        return Success(UserInfo.fromJson(data));
      }
    }
    return getErrMsg(res);
  }

  static Future<LoadingState<List<SegmentItemModel>>> postSkipSegments({
    required String bvid,
    required int cid,
    required double videoDuration,
    required List<PostSegmentModel> segments,
  }) async {
    final res = await _post(
      SponsorBlockApi.skipSegments,
      data: {
        'videoID': bvid,
        'cid': cid.toString(),
        'userID': Pref.blockUserID,
        'userAgent': _userAgent,
        'videoDuration': videoDuration,
        'segments': [
          for (final item in segments)
            {
              'segment': [item.segment.first, item.segment.second],
              'category': item.category.name,
              'actionType': item.actionType.name,
            },
        ],
      },
    );

    if (res.statusCode == 200) {
      if (res.data case final List list) {
        return Success([for (final i in list) SegmentItemModel.fromJson(i)]);
      }
    }
    return getErrMsg(res);
  }

  /// YouTube video that [bvid] / [cid] is bound to, if any.
  ///
  /// Ported videos are looked up by the first four characters of the sha256
  /// of the bvID, then matched by bvID and cid.
  static Future<LoadingState<String>> getPortVideo({
    required String bvid,
    required int cid,
  }) async {
    final res = await _get(SponsorBlockApi.portVideoPath(bvid));

    if (res.statusCode == 200) {
      if (res.data case final List list) {
        final ytbId = SponsorBlockApi.matchPortVideo(list, bvid, cid);
        if (ytbId != null) {
          return Success(ytbId);
        }
        return const Error('未找到数据', code: 404);
      }
    }
    return getErrMsg(res);
  }

  static Future<LoadingState<String>> postPortVideo({
    required String bvid,
    required int cid,
    required String ytbId,
    required int videoDuration,
  }) async {
    final res = await _post(
      SponsorBlockApi.portVideo,
      data: {
        'bvID': bvid,
        'cid': cid.toString(),
        'ytbID': ytbId,
        'userID': Pref.blockUserID,
        'userAgent': _userAgent,
        'biliDuration': videoDuration,
      },
    );

    if (res.statusCode == 200) {
      if (res.data case final Map<String, dynamic> data) {
        if (data['UUID'] case String uuid) {
          return Success(uuid);
        }
      }
    }
    return getErrMsg(res);
  }
}
