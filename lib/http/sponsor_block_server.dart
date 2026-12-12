import 'dart:math' show max, min;

/// How a node of the community server network handles write requests.
enum SponsorBlockNodeMode {
  readWrite,
  upstreamFirst,
  readOnly,
}

/// A SponsorBlock server.
class SponsorBlockNode {
  const SponsorBlockNode(
    this.address, [
    this.mode = SponsorBlockNodeMode.readWrite,
  ]);

  final String address;
  final SponsorBlockNodeMode mode;

  bool get writable => mode != SponsorBlockNodeMode.readOnly;
}

/// Nodes of the community server network, in the order requests prefer them.
///
/// Kept in step with https://github.com/BilibiliSponsorBlock/server_list.
const officialSponsorBlockNodes = <SponsorBlockNode>[
  SponsorBlockNode('https://bsb.prts.cc'),
  SponsorBlockNode('https://bsb.mugendaimewtype.com'),
  SponsorBlockNode(
    'https://120-25-171-215.sslip.io',
    SponsorBlockNodeMode.upstreamFirst,
  ),
  SponsorBlockNode('https://bsb.nkbe.top', SponsorBlockNodeMode.upstreamFirst),
  SponsorBlockNode('https://bsb.958008.xyz'),
  SponsorBlockNode('https://bsb.nekoha149.dpdns.org'),
  SponsorBlockNode('https://bsbvc.nekoha149.dpdns.org'),
  SponsorBlockNode('https://bsb.yqu.moe'),
  SponsorBlockNode(
    'https://bsb.9612306.xyz',
    SponsorBlockNodeMode.upstreamFirst,
  ),
  SponsorBlockNode(
    'https://eo.bsb.9612306.xyz',
    SponsorBlockNodeMode.upstreamFirst,
  ),
  SponsorBlockNode('https://bsb.moemc.eu.org'),
  SponsorBlockNode(
    'https://bili.vps-hz2-ali.wzjer.com',
    SponsorBlockNodeMode.upstreamFirst,
  ),
  SponsorBlockNode('https://bsb.0doo.dev', SponsorBlockNodeMode.upstreamFirst),
  SponsorBlockNode('https://bsb.konfan.cn', SponsorBlockNodeMode.upstreamFirst),
];

final _trailingSlashes = RegExp(r'/+$');

/// [address] without surrounding whitespace and trailing slashes.
String normalizeServerAddress(String address) =>
    address.trim().replaceFirst(_trailingSlashes, '');

final _retiredServer = RegExp(
  r'^(?:https?://)?(?:www\.)?bsbsb\.top/?$',
  caseSensitive: false,
);

/// Whether [address] spells the default server that has shut down.
bool isRetiredServer(String address) => _retiredServer.hasMatch(address.trim());

/// How many further nodes a request may try after the first one fails.
enum SponsorBlockRetry { none, single, all }

/// Result of a routed request. A negative [status] means no server answered.
class SponsorBlockReply {
  const SponsorBlockReply(this.status, this.data);

  /// Result of a request that failed before a server answered.
  static const failed = SponsorBlockReply(-1, null);

  final int status;
  final Object? data;

  /// Whether the node itself failed, so that another node may still answer.
  bool get isNodeFailure => status < 0 || status == 408 || status >= 500;

  bool get isOk => status >= 200 && status < 300;

  bool get isNotFound => status == 404;
}

typedef SponsorBlockSend = Future<SponsorBlockReply> Function(
  String method,
  String url,
  Object? data,
  Duration timeout,
);

/// Sends SponsorBlock requests to a list of server nodes, skipping the nodes
/// that failed recently and failing over to the next healthy one.
///
/// This follows the router of the community browser extension, see
/// https://github.com/BilibiliSponsorBlock/plugin/blob/main/src/requests/serverRouter.ts
class SponsorBlockRouter {
  ///
  /// [loadActiveNode] and [saveActiveNode] persist the node requests start
  /// from. [now] returns milliseconds since the epoch and [random] a value in
  /// `[0, 1)`, both injectable for tests.
  SponsorBlockRouter(
    this._getNodes,
    this._send,
    String Function() loadActiveNode,
    this._saveActiveNode,
    this._now,
    this._random,
  ) : _active = loadActiveNode();

  static const _backoff = [
    Duration(minutes: 15),
    Duration(hours: 1),
    Duration(hours: 6),
    Duration(hours: 24),
  ];
  static const _probeInterval = Duration(minutes: 5);

  final List<SponsorBlockNode> Function() _getNodes;
  final SponsorBlockSend _send;
  final Future<void> Function(String address) _saveActiveNode;
  final int Function() _now;
  final double Function() _random;

  /// Node new requests start from.
  String _active;

  /// Remembers the rotation over nodes that are all in backoff.
  String _lastUnavailableProbe = '';

  /// Node list the in-memory state belongs to.
  String _signature = '';

  final Map<String, _NodeHealth> _health = {};
  final Set<String> _probing = {};

  /// Node new requests start from.
  String get activeNode => _active;

  /// Sends [method] to [endpoint], a path below `/api` including its query.
  ///
  /// Read requests may be [retry]ed on other nodes when the first one fails.
  /// Writes are sent once and never to read-only nodes. [validate], if given,
  /// rejects an answer that must not be used, e.g. a malformed body.
  Future<SponsorBlockReply> request(
    String method,
    String endpoint, {
    Object? data,
    SponsorBlockRetry retry = SponsorBlockRetry.none,
    Duration timeout = const Duration(seconds: 15),
    bool Function(SponsorBlockReply reply)? validate,
  }) async {
    final nodes = await _resolveNodes();
    if (nodes.isEmpty) return SponsorBlockReply.failed;

    final write = method != 'GET' && method != 'HEAD' && method != 'OPTIONS';
    var candidates = nodes;
    if (write) {
      final writable = [
        for (final node in nodes)
          if (node.writable) node,
      ];
      if (writable.isNotEmpty) candidates = writable;
    }

    final canRetry = retry != SponsorBlockRetry.none;
    final selection = await _selectNode(
      candidates,
      probe: canRetry,
      switchActive: !write,
    );
    final reply = await _execute(
      method,
      selection.address,
      endpoint,
      data,
      timeout,
    );
    final valid = _validate(reply, validate);

    if (!canRetry) {
      if (_isRetryable(reply, valid)) {
        await _recordFailure(selection.address, candidates, switchActive: true);
      } else if (valid != false) {
        await _recordSuccess(selection.address);
      }
      return reply;
    }

    if (selection.probe) {
      try {
        if (_isRetryable(reply, valid)) {
          await _recordFailure(
            selection.address,
            candidates,
            switchActive: false,
          );
          return await _retryOnAvailableNodes(
                method,
                endpoint,
                data: data,
                candidates: candidates,
                attempted: {selection.address},
                retry: retry,
                timeout: timeout,
                validate: validate,
              ) ??
              reply;
        } else if (_isUsable(reply, valid)) {
          await _recordSuccess(selection.address);
        } else {
          // Neither an answer nor a node failure: ask again later.
          _healthOf(selection.address).nextRecoveryProbeAt =
              _now() + _probeInterval.inMilliseconds;
        }
        return reply;
      } finally {
        _probing.remove(selection.address);
      }
    }

    if (!_isRetryable(reply, valid)) {
      if (_isUsable(reply, valid)) {
        await _recordSuccess(selection.address);
      }
      return reply;
    }

    await _recordFailure(selection.address, candidates, switchActive: false);
    return await _retryOnAvailableNodes(
          method,
          endpoint,
          data: data,
          candidates: candidates,
          attempted: {selection.address},
          retry: retry,
          timeout: timeout,
          validate: validate,
        ) ??
        reply;
  }

  Future<List<SponsorBlockNode>> _resolveNodes() async {
    final nodes = <SponsorBlockNode>[];
    final addresses = <String>{};
    for (final node in _getNodes()) {
      final address = normalizeServerAddress(node.address);
      if (address.isNotEmpty && addresses.add(address)) {
        nodes.add(SponsorBlockNode(address, node.mode));
      }
    }

    final signature = addresses.join('\n');
    if (signature != _signature) {
      // Another node list: whatever was remembered about the old one is void.
      _signature = signature;
      _health.removeWhere((address, _) => !addresses.contains(address));
    }
    if (!addresses.contains(_active)) {
      _active =
          _firstAvailable(nodes, const {}) ?? nodes.firstOrNull?.address ?? '';
      await _persist();
    }
    return nodes;
  }

  Future<_Selection> _selectNode(
    List<SponsorBlockNode> candidates, {
    required bool probe,
    required bool switchActive,
  }) async {
    final activeIndex = max(
      candidates.indexWhere((node) => node.address == _active),
      0,
    );

    if (probe && activeIndex > 0) {
      // Only nodes ranked above the active one are probed, so that a node
      // which recovered takes over instead of a lower-ranked one.
      for (final node in candidates.take(activeIndex)) {
        if (!_probing.contains(node.address) && _probeDue(node.address)) {
          _probing.add(node.address);
          return _Selection(node.address, probe: true);
        }
      }
    }

    final active = candidates[activeIndex].address;
    if (_isHealthy(active)) return _Selection(active, probe: false);

    final available = _firstAvailable(candidates, const {});
    if (available != null) {
      if (switchActive && _setActive(available)) await _persist();
      return _Selection(available, probe: false);
    }

    // Every node is in backoff: take them in turn.
    return _Selection(_nextUnavailable(candidates), probe: false);
  }

  String _nextUnavailable(List<SponsorBlockNode> candidates) {
    var start = candidates.indexWhere(
      (node) => node.address == _lastUnavailableProbe,
    );
    if (start < 0) {
      start = candidates.indexWhere((node) => node.address == _active);
    }
    final address = candidates[(max(start, 0) + 1) % candidates.length].address;
    _lastUnavailableProbe = address;
    return address;
  }

  Future<SponsorBlockReply?> _retryOnAvailableNodes(
    String method,
    String endpoint, {
    required Object? data,
    required List<SponsorBlockNode> candidates,
    required Set<String> attempted,
    required SponsorBlockRetry retry,
    required Duration timeout,
    required bool Function(SponsorBlockReply reply)? validate,
  }) async {
    final limit = retry == SponsorBlockRetry.all ? candidates.length : 1;
    SponsorBlockReply? last;
    var address = _firstAvailable(candidates, attempted);
    for (var count = 0; address != null && count < limit; count++) {
      attempted.add(address);
      final reply = await _execute(method, address, endpoint, data, timeout);
      final valid = _validate(reply, validate);
      last = reply;
      if (_isRetryable(reply, valid)) {
        await _recordFailure(address, candidates, switchActive: false);
        address = _firstAvailable(candidates, attempted);
        continue;
      }
      if (_isUsable(reply, valid)) {
        if (_setActive(address)) await _persist();
        await _recordSuccess(address);
      }
      return reply;
    }
    return last;
  }

  Future<SponsorBlockReply> _execute(
    String method,
    String address,
    String endpoint,
    Object? data,
    Duration timeout,
  ) async {
    try {
      return await _send(method, '$address$endpoint', data, timeout);
    } catch (_) {
      return SponsorBlockReply.failed;
    }
  }

  bool _probeDue(String address) {
    final health = _health[address];
    if (health == null || health.backoffLevel == 0) return false;
    final now = _now();
    return health.openUntil <= now && health.nextRecoveryProbeAt <= now;
  }

  String? _firstAvailable(List<SponsorBlockNode> candidates, Set<String> skip) {
    for (final node in candidates) {
      if (!skip.contains(node.address) && _isHealthy(node.address)) {
        return node.address;
      }
    }
    return null;
  }

  bool _isHealthy(String address) => (_health[address]?.backoffLevel ?? 0) == 0;

  Future<void> _recordFailure(
    String address,
    List<SponsorBlockNode> candidates, {
    required bool switchActive,
  }) async {
    final health = _healthOf(address);
    final now = _now();
    var changed = false;
    // A failure inside an open backoff leaves the backoff as it is.
    if (health.openUntil <= now) {
      final level = min(health.backoffLevel, _backoff.length - 1);
      final jitter = 0.9 + _random() * 0.2;
      final openUntil = now + (_backoff[level] * jitter).inMilliseconds;
      health
        ..openUntil = openUntil
        ..backoffLevel = min(level + 1, _backoff.length - 1)
        ..recoverySuccesses = 0
        ..nextRecoveryProbeAt = openUntil;
      changed = true;
    }
    if (switchActive && _active == address) {
      final alternative = _firstAvailable(candidates, {address});
      changed = (alternative != null && _setActive(alternative)) || changed;
    }
    if (changed) await _persist();
  }

  Future<void> _recordSuccess(String address) async {
    final health = _health[address];
    if (health == null || health.backoffLevel == 0) return;
    // One answer per probe interval counts as a recovery step.
    if (health.recoverySuccesses > 0 && health.nextRecoveryProbeAt > _now()) {
      return;
    }

    final successes = health.recoverySuccesses + 1;
    if (successes < 2) {
      health
        ..openUntil = 0
        ..recoverySuccesses = successes
        ..nextRecoveryProbeAt = _now() + _probeInterval.inMilliseconds;
    } else {
      // Answered twice in a row: the node is trusted again and takes over.
      _health[address] = _NodeHealth();
      _active = address;
    }
    await _persist();
  }

  bool _setActive(String address) {
    if (_active == address) return false;
    _active = address;
    return true;
  }

  _NodeHealth _healthOf(String address) => _health[address] ??= _NodeHealth();

  Future<void> _persist() async {
    try {
      await _saveActiveNode(_active);
    } catch (_) {}
  }

  static bool? _validate(
    SponsorBlockReply reply,
    bool Function(SponsorBlockReply reply)? validate,
  ) {
    if (validate == null) return null;
    try {
      return validate(reply);
    } catch (_) {
      return false;
    }
  }

  static bool _isRetryable(SponsorBlockReply reply, bool? valid) =>
      valid == false || reply.isNodeFailure;

  static bool _isUsable(SponsorBlockReply reply, bool? valid) =>
      valid ?? (reply.isOk || reply.isNotFound);
}

class _Selection {
  const _Selection(this.address, {required this.probe});

  final String address;
  final bool probe;
}

class _NodeHealth {
  /// Timestamp until which the node is skipped.
  int openUntil = 0;

  /// Zero while the node is healthy, growing with each backoff otherwise.
  int backoffLevel = 0;

  int recoverySuccesses = 0;
  int nextRecoveryProbeAt = 0;
}
