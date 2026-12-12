import 'package:PiliPlus/http/sponsor_block_server.dart';
import 'package:flutter_test/flutter_test.dart';

const _a = 'https://a.test';
const _b = 'https://b.test';
const _c = 'https://c.test';

const _nodes = [
  SponsorBlockNode(_a),
  SponsorBlockNode(_b),
  SponsorBlockNode(_c),
];

const _readOnlyNode = SponsorBlockNode(
  'https://ro.test',
  SponsorBlockNodeMode.readOnly,
);

const _minute = Duration(minutes: 1);

const _ok = SponsorBlockReply(200, 'ok');

/// Stands in for the network: a node answers unless it is down or given a
/// reply of its own. Remembers what was sent where.
class _Network {
  final down = <String>{};
  final replies = <String, SponsorBlockReply>{};
  final calls = <(String method, String url)>[];
  final bodies = <Object?>[];
  final timeouts = <Duration>[];
  int now = 1000000000;
  double jitter = 0.5;

  Future<SponsorBlockReply> send(
    String method,
    String url,
    Object? data,
    Duration timeout,
  ) async {
    final host = Uri.parse(url).host;
    calls.add((method, url));
    bodies.add(data);
    timeouts.add(timeout);
    return replies[host] ??
        (down.contains(host) ? SponsorBlockReply.failed : _ok);
  }
}

/// A router over [nodes] whose persisted active node starts as [active].
(SponsorBlockRouter, List<String>) _router(
  _Network network, {
  List<SponsorBlockNode> nodes = _nodes,
  String active = '',
}) {
  final saved = <String>[];
  return (
    SponsorBlockRouter(
      () => nodes,
      network.send,
      () => active,
      (address) async => saved.add(address),
      () => network.now,
      () => network.jitter,
    ),
    saved,
  );
}

List<String> _hosts(_Network network) => [
  for (final call in network.calls) Uri.parse(call.$2).host,
];

void main() {
  group('SponsorBlockRouter', () {
    test('starts from the first node and keeps using it', () async {
      final network = _Network();
      final (router, saved) = _router(network);

      final reply = await router.request('GET', '/api/ready');
      await router.request('GET', '/api/ready');

      expect(reply.status, 200);
      expect(network.calls.map((call) => call.$2), [
        '$_a/api/ready',
        '$_a/api/ready',
      ]);
      expect(router.activeNode, _a);
      expect(saved, [_a]);
    });

    test('continues from the node saved earlier', () async {
      final network = _Network();
      final (router, saved) = _router(network, active: _b);

      await router.request('GET', '/api/ready');

      expect(_hosts(network), ['b.test']);
      expect(saved, isEmpty);
    });

    test('moves on from a node that fails', () async {
      final network = _Network()..down.add('a.test');
      final (router, saved) = _router(network);

      final reply = await router.request('GET', '/api/ready');
      await router.request('GET', '/api/ready');

      expect(reply.status, -1);
      expect(_hosts(network), ['a.test', 'b.test']);
      expect(saved.last, _b);
    });

    test('fails over within the request when allowed to retry', () async {
      final network = _Network()..down.add('a.test');
      final (router, _) = _router(network);

      final reply = await router.request(
        'GET',
        '/api/skipSegments?videoID=x',
        retry: SponsorBlockRetry.all,
        timeout: const Duration(seconds: 6),
      );

      expect(reply.status, 200);
      expect(_hosts(network), ['a.test', 'b.test']);
      expect(network.timeouts, [
        const Duration(seconds: 6),
        const Duration(seconds: 6),
      ]);
    });

    test('retries one other node, or all of them on request', () async {
      final single = _Network()..down.addAll(['a.test', 'b.test']);
      final (singleRouter, _) = _router(single);
      final all = _Network()..down.addAll(['a.test', 'b.test']);
      final (allRouter, _) = _router(all);

      final singleReply = await singleRouter.request(
        'GET',
        '/api/ready',
        retry: SponsorBlockRetry.single,
      );
      final allReply = await allRouter.request(
        'GET',
        '/api/ready',
        retry: SponsorBlockRetry.all,
      );

      expect(singleReply.status, -1);
      expect(_hosts(single), ['a.test', 'b.test']);
      expect(allReply.status, 200);
      expect(_hosts(all), ['a.test', 'b.test', 'c.test']);
    });

    test('sends a write only once', () async {
      final network = _Network()..down.add('a.test');
      final (router, _) = _router(network);

      final reply = await router.request(
        'POST',
        '/api/skipSegments',
        data: const {'videoID': 'x'},
      );

      expect(reply.status, -1);
      expect(network.calls.single.$1, 'POST');
      expect(network.bodies.single, {'videoID': 'x'});
      expect(_hosts(network), ['a.test']);
    });

    test('keeps writes away from read-only nodes', () async {
      final network = _Network();
      final (router, _) = _router(network, nodes: [_readOnlyNode, ..._nodes]);

      await router.request('GET', '/api/ready');
      await router.request('POST', '/api/voteOnSponsorTime?UUID=1');

      expect(_hosts(network), ['ro.test', 'a.test']);
      expect(router.activeNode, 'https://ro.test');
    });

    test(
      'falls back to read-only nodes when nothing else is writable',
      () async {
        final network = _Network();
        final (router, _) = _router(network, nodes: const [_readOnlyNode]);

        final reply = await router.request(
          'POST',
          '/api/voteOnSponsorTime?UUID=1',
        );

        expect(reply.status, 200);
        expect(_hosts(network), ['ro.test']);
      },
    );

    test('takes nodes in turn once every node is in backoff', () async {
      final network = _Network()..down.addAll(['a.test', 'b.test', 'c.test']);
      final (router, saved) = _router(network);

      for (var i = 0; i < 6; i++) {
        await router.request('GET', '/api/ready');
      }

      expect(_hosts(network), [
        'a.test',
        'b.test',
        'c.test',
        'a.test',
        'b.test',
        'c.test',
      ]);
      expect(saved.last, _c);
    });

    test('backs off for 15 minutes, then an hour, six and a day', () async {
      final network = _Network()..down.add('a.test');
      final (router, _) = _router(network, nodes: [_nodes[0], _nodes[1]]);

      Future<void> request() => router.request(
        'GET',
        '/api/ready',
        retry: SponsorBlockRetry.all,
      );

      void advance(Duration duration) {
        network.now += duration.inMilliseconds;
      }

      await request();
      expect(_hosts(network), ['a.test', 'b.test']);

      for (final backoff in [
        const Duration(minutes: 15),
        const Duration(hours: 1),
        const Duration(hours: 6),
        const Duration(hours: 24),
        const Duration(hours: 24),
      ]) {
        // Until the backoff ends the node is left alone.
        advance(backoff - const Duration(seconds: 1));
        network.calls.clear();
        await request();
        expect(_hosts(network), ['b.test'], reason: '$backoff not over yet');

        // When it ends the node is probed and, failing again, backs off longer.
        advance(const Duration(seconds: 1));
        network.calls.clear();
        await request();
        expect(_hosts(network), ['a.test', 'b.test'], reason: '$backoff over');
      }
    });

    test('spreads the backoff by up to ten percent', () async {
      final short = _Network()
        ..down.add('a.test')
        ..jitter = 0;
      final (shortRouter, _) = _router(short, nodes: [_nodes[0], _nodes[1]]);
      final long = _Network()
        ..down.add('a.test')
        ..jitter = 1;
      final (longRouter, _) = _router(long, nodes: [_nodes[0], _nodes[1]]);

      Future<void> request() async {
        await shortRouter.request(
          'GET',
          '/api/ready',
          retry: SponsorBlockRetry.all,
        );
        await longRouter.request(
          'GET',
          '/api/ready',
          retry: SponsorBlockRetry.all,
        );
      }

      await request();
      short.now += 13 * _minute.inMilliseconds + 30 * 1000 - 1000;
      long.now += 16 * _minute.inMilliseconds + 30 * 1000 - 1000;
      short.calls.clear();
      long.calls.clear();
      await request();
      expect(_hosts(short), ['b.test']);
      expect(_hosts(long), ['b.test']);

      short.now += 1000;
      long.now += 1000;
      short.calls.clear();
      long.calls.clear();
      await request();
      expect(_hosts(short), ['a.test', 'b.test']);
      expect(_hosts(long), ['a.test', 'b.test']);
    });

    test('leaves an open backoff untouched by further failures', () async {
      final network = _Network()..down.addAll(['a.test', 'b.test']);
      final (router, _) = _router(network, nodes: [_nodes[0], _nodes[1]]);

      // a fails, then b, then a again while its backoff is still open.
      await router.request('GET', '/api/ready');
      network.now += 1000;
      await router.request('GET', '/api/ready');
      network.now += 1000;
      await router.request('GET', '/api/ready');
      expect(_hosts(network), ['a.test', 'b.test', 'a.test']);

      // Fifteen minutes after its first failure, a is probed again.
      network
        ..now += 15 * _minute.inMilliseconds - 1000
        ..calls.clear();
      await router.request('GET', '/api/ready', retry: SponsorBlockRetry.all);
      expect(_hosts(network), ['a.test']);

      // Failing the probe backs it off for an hour, not for six.
      network
        ..now += _minute.inMilliseconds * 60 - 1000
        ..calls.clear();
      await router.request('GET', '/api/ready', retry: SponsorBlockRetry.all);
      expect(_hosts(network), ['b.test']);

      network
        ..now += 1000
        ..calls.clear();
      await router.request('GET', '/api/ready', retry: SponsorBlockRetry.all);
      expect(_hosts(network), ['a.test']);
    });

    test('returns to a recovered node after two answers in a row', () async {
      final network = _Network()..down.add('a.test');
      final (router, saved) = _router(network, nodes: [_nodes[0], _nodes[1]]);

      Future<void> request() => router.request(
        'GET',
        '/api/ready',
        retry: SponsorBlockRetry.all,
      );

      await request();
      expect(router.activeNode, _b);
      network
        ..calls.clear()
        ..down.clear()
        ..now += 15 * _minute.inMilliseconds;
      await request();
      expect(_hosts(network), ['a.test']);
      expect(router.activeNode, _b, reason: 'one answer is not enough yet');

      network.now += 5 * _minute.inMilliseconds - 1000;
      network.calls.clear();
      await request();
      expect(_hosts(network), ['b.test']);

      network.now += 1000;
      network.calls.clear();
      await request();
      expect(_hosts(network), ['a.test']);
      expect(router.activeNode, _a);
      expect(saved.last, _a);

      network.calls.clear();
      await request();
      expect(_hosts(network), ['a.test']);
    });

    test('starts a recovering node over when it fails again', () async {
      final network = _Network()..down.add('a.test');
      final (router, _) = _router(network, nodes: [_nodes[0], _nodes[1]]);

      Future<void> request() => router.request(
        'GET',
        '/api/ready',
        retry: SponsorBlockRetry.all,
      );

      await request();
      network
        ..down.clear()
        ..now += 15 * _minute.inMilliseconds;
      await request();
      network
        ..down.add('a.test')
        ..now += 5 * _minute.inMilliseconds;
      await request();
      expect(_hosts(network), [
        'a.test',
        'b.test',
        'a.test',
        'a.test',
        'b.test',
      ]);

      network
        ..now += _minute.inMilliseconds * 60 - 1000
        ..calls.clear();
      await request();
      expect(_hosts(network), ['b.test']);

      network
        ..now += 1000
        ..calls.clear();
      await request();
      expect(_hosts(network), ['a.test', 'b.test']);
    });

    test('takes a 404 for an answer', () async {
      final network = _Network()
        ..replies['a.test'] = const SponsorBlockReply(404, null);
      final (router, _) = _router(network);

      final reply = await router.request(
        'GET',
        '/api/ready',
        retry: SponsorBlockRetry.all,
      );
      await router.request('GET', '/api/ready', retry: SponsorBlockRetry.all);

      expect(reply.status, 404);
      expect(_hosts(network), ['a.test', 'a.test']);
    });

    test('passes a client error through without blaming the node', () async {
      const rejected = SponsorBlockReply(400, 'bad cid');
      final network = _Network()..replies['a.test'] = rejected;
      final (router, _) = _router(network);

      final reply = await router.request(
        'GET',
        '/api/ready',
        retry: SponsorBlockRetry.all,
      );
      await router.request('GET', '/api/ready', retry: SponsorBlockRetry.all);

      expect(reply.status, 400);
      expect(reply.data, 'bad cid');
      expect(_hosts(network), ['a.test', 'a.test']);
    });

    test('tries another node when the answer cannot be used', () async {
      final network = _Network()
        ..replies['a.test'] = const SponsorBlockReply(200, 'not json');
      final (router, _) = _router(network);

      final reply = await router.request(
        'GET',
        '/api/skipSegments?videoID=x',
        retry: SponsorBlockRetry.all,
        validate: (reply) => reply.data != 'not json',
      );

      expect(reply.data, 'ok');
      expect(_hosts(network), ['a.test', 'b.test']);
      expect(router.activeNode, _b);
    });

    test('uses the timeout of the request', () async {
      final network = _Network();
      final (router, _) = _router(network);

      await router.request('GET', '/api/ready');
      await router.request(
        'GET',
        '/api/skipSegments?videoID=x',
        timeout: const Duration(seconds: 6),
      );

      expect(network.timeouts, [
        const Duration(seconds: 15),
        const Duration(seconds: 6),
      ]);
    });

    test('fails at once without any node', () async {
      final network = _Network();
      final (router, _) = _router(network, nodes: const []);

      final reply = await router.request('GET', '/api/ready');

      expect(reply.status, -1);
      expect(network.calls, isEmpty);
    });

    test('follows a changed node list', () async {
      final network = _Network();
      final saved = <String>[];
      var nodes = [..._nodes];
      final router = SponsorBlockRouter(
        () => nodes,
        network.send,
        () => '',
        (address) async => saved.add(address),
        () => network.now,
        () => network.jitter,
      );

      await router.request('GET', '/api/ready');
      nodes = [_nodes[1], _nodes[0]];
      await router.request('GET', '/api/ready');
      expect(_hosts(network), ['a.test', 'a.test']);
      expect(router.activeNode, _a);

      nodes = [_nodes[2], _nodes[1]];
      await router.request('GET', '/api/ready');
      expect(_hosts(network), ['a.test', 'a.test', 'c.test']);
      expect(router.activeNode, _c);
    });

    test('normalizes node addresses and drops duplicates', () async {
      final network = _Network();
      final (router, _) = _router(
        network,
        nodes: const [
          SponsorBlockNode(' $_a/ '),
          SponsorBlockNode(_a),
          SponsorBlockNode('  '),
        ],
      );

      await router.request('GET', '/api/ready');

      expect(network.calls.single.$2, '$_a/api/ready');
    });
  });

  group('server addresses', () {
    test('normalizeServerAddress trims and drops trailing slashes', () {
      expect(normalizeServerAddress(' https://a.test/ '), 'https://a.test');
      expect(normalizeServerAddress('https://a.test///'), 'https://a.test');
      expect(normalizeServerAddress('  '), '');
    });

    test('isRetiredServer recognizes every spelling of the old default', () {
      const retired = [
        'https://www.bsbsb.top',
        'https://bsbsb.top',
        'http://www.bsbsb.top/',
        'bsbsb.top',
      ];

      for (final address in retired) {
        expect(isRetiredServer(address), isTrue, reason: address);
      }
      expect(isRetiredServer('https://bsb.prts.cc'), isFalse);
      expect(isRetiredServer('https://bsbsb.top.example.com'), isFalse);
    });

    test('officialSponsorBlockNodes is normalized and free of duplicates', () {
      final addresses = officialSponsorBlockNodes.map((node) => node.address);

      expect(addresses.toSet().length, addresses.length);
      for (final node in officialSponsorBlockNodes) {
        expect(node.address, normalizeServerAddress(node.address));
      }
    });
  });
}
