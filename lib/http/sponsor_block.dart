import 'dart:convert';
import 'dart:math' show Random;

import 'package:PiliPlus/build_config.dart';
import 'package:PiliPlus/common/constants.dart';
import 'package:PiliPlus/http/constants.dart';
import 'package:PiliPlus/http/init.dart';
import 'package:PiliPlus/http/loading_state.dart';
import 'package:PiliPlus/http/sponsor_block_api.dart';
import 'package:PiliPlus/http/sponsor_block_server.dart';
import 'package:PiliPlus/models/common/sponsor_block/post_segment_model.dart';
import 'package:PiliPlus/models/common/sponsor_block/segment_type.dart';
import 'package:PiliPlus/models_new/sponsor_block/segment_item.dart';
import 'package:PiliPlus/models_new/sponsor_block/user_info.dart';
import 'package:PiliPlus/utils/accounts/account.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show kDebugMode;

/// Client of the community SponsorBlock server network, see
/// https://github.com/BilibiliSponsorBlock/plugin
abstract final class SponsorBlock {
  static final _random = Random();

  static final _router = SponsorBlockRouter(
    _nodes,
    _send,
    () => Pref.blockActiveServer,
    (address) => GStorage.setting.put(SettingBoxKey.blockActiveServer, address),
    () => DateTime.now().millisecondsSinceEpoch,
    _random.nextDouble,
  );

  static const _defaultTimeout = Duration(seconds: 15);
  static const _lookupTimeout = Duration(seconds: 6);

  /// Mirrors hand writes to the primary server, so a write that fails on the
  /// network usually means the primary is offline.
  static const _offline = '服务端主节点离线或不可用，请稍后重试';

  /// Node the next request starts from.
  static String get activeNode => _router.activeNode;

  static List<SponsorBlockNode> _nodes() {
    if (Pref.blockFollowOfficial) return officialSponsorBlockNodes;
    final address = Pref.blockServer.trim();
    return [
      SponsorBlockNode(
        address.isEmpty ? HttpString.sponsorBlockBaseUrl : address,
      ),
    ];
  }

  static Future<SponsorBlockReply> _send(
    String method,
    String url,
    Object? data,
    Duration timeout,
  ) async {
    final res = await Request().request<Object?>(
      url,
      data: data,
      options: Options(
        method: method,
        headers: kDebugMode
            ? null
            : {
                'origin': Constants.appName,
                'x-ext-version': BuildConfig.versionName,
              },
        connectTimeout: timeout,
        sendTimeout: timeout,
        receiveTimeout: timeout,
        // Requests are not tied to a Bilibili account, so no credentials are
        // sent. Failover is up to the node router, and failures surface
        // through the returned state instead of a toast.
        extra: const {'account': NoAccount(), 'noRetry': true, 'silent': true},
        validateStatus: (status) => true,
      ),
    );
    return SponsorBlockReply(res.statusCode ?? -1, res.data);
  }

  static Future<SponsorBlockReply> _get(
    String endpoint, {
    SponsorBlockRetry retry = SponsorBlockRetry.none,
    Duration timeout = _defaultTimeout,
    bool Function(SponsorBlockReply reply)? validate,
  }) => _router.request(
    'GET',
    endpoint,
    retry: retry,
    timeout: timeout,
    validate: validate,
  );

  static Future<SponsorBlockReply> _post(String endpoint, {Object? data}) =>
      _router.request('POST', endpoint, data: data);

  static bool _isList(SponsorBlockReply reply) =>
      reply.status != 200 || reply.data is List;

  static LoadingState<T> _error<T>(SponsorBlockReply reply) => getErrMsg(
    Response(
      // A request that no server answered carries its reason in `message`.
      data: reply.status < 0 && reply.data is! Map
          ? {'message': reply.data}
          : reply.data,
      statusCode: reply.status,
      requestOptions: RequestOptions(path: ''),
    ),
  );

  static LoadingState<T> _writeError<T>(SponsorBlockReply reply) =>
      reply.isNodeFailure ? const Error(_offline) : _error(reply);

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

  static Future<LoadingState<List<SegmentItemModel>>> getSkipSegments({
    required String bvid,
    required int cid,
  }) async {
    final res = await _get(
      SponsorBlockApi.withQuery(SponsorBlockApi.skipSegments, {
        'videoID': bvid,
        'cid': cid,
      }),
      retry: SponsorBlockRetry.all,
      timeout: _lookupTimeout,
      validate: _isList,
    );

    if (res.status == 200) {
      if (res.data case final List list) {
        return Success([for (final i in list) SegmentItemModel.fromJson(i)]);
      }
    }
    return _error(res);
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
    return res.status == 200 ? const Success(null) : _writeError(res);
  }

  /// Reports a skip. The server takes [uuid] from the query string.
  static Future<LoadingState<void>> viewedVideoSponsorTime(String uuid) async {
    final res = await _post(
      SponsorBlockApi.withQuery(SponsorBlockApi.viewedVideoSponsorTime, {
        'UUID': uuid,
      }),
      data: const {},
    );
    return res.status == 200 ? const Success(null) : _error(res);
  }

  static Future<LoadingState<void>> healthCheck() async {
    final res = await _get(
      SponsorBlockApi.ready,
      retry: SponsorBlockRetry.single,
      timeout: _lookupTimeout,
    );
    return res.status == 200 ? const Success(null) : _error(res);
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
      retry: SponsorBlockRetry.single,
    );
    if (res.status == 200) {
      if (res.data case final Map<String, dynamic> data) {
        return Success(UserInfo.fromJson(data));
      }
    }
    return _error(res);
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

    if (res.status == 200) {
      if (res.data case final List list) {
        return Success([for (final i in list) SegmentItemModel.fromJson(i)]);
      }
    }
    return _writeError(res);
  }

  /// YouTube video that [bvid] / [cid] is bound to, if any.
  ///
  /// Ported videos are looked up by the first four characters of the sha256
  /// of the bvID, then matched by bvID and cid.
  static Future<LoadingState<String>> getPortVideo({
    required String bvid,
    required int cid,
  }) async {
    final res = await _get(
      SponsorBlockApi.portVideoPath(bvid),
      retry: SponsorBlockRetry.single,
      validate: _isList,
    );

    if (res.status == 200) {
      if (res.data case final List list) {
        final ytbId = SponsorBlockApi.matchPortVideo(list, bvid, cid);
        if (ytbId != null) {
          return Success(ytbId);
        }
        return const Error('未找到数据', code: 404);
      }
    }
    return _error(res);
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

    if (res.status == 200) {
      if (res.data case final Map<String, dynamic> data) {
        if (data['UUID'] case String uuid) {
          return Success(uuid);
        }
      }
    }
    return _writeError(res);
  }
}
