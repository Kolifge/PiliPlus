import 'package:PiliPlus/http/sponsor_block_api.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('SponsorBlockApi.withQuery', () {
    test('appends encoded parameters to the path', () {
      expect(
        SponsorBlockApi.withQuery('skipSegments', {
          'videoID': 'BV1GJ411x7h7',
          'cid': 123,
        }),
        'skipSegments?videoID=BV1GJ411x7h7&cid=123',
      );
    });

    test('encodes reserved characters and skips null values', () {
      expect(
        SponsorBlockApi.withQuery('voteOnSponsorTime', {
          'UUID': 'a b&c',
          'type': null,
          'category': 'intro',
          'userID': 'x/y',
        }),
        'voteOnSponsorTime?UUID=a+b%26c&category=intro&userID=x%2Fy',
      );
    });

    test('returns the path unchanged without values to append', () {
      expect(SponsorBlockApi.withQuery('ready', const {}), 'ready');
      expect(SponsorBlockApi.withQuery('ready', {'type': null}), 'ready');
    });

    test('keeps a JSON list intact as a single parameter', () {
      final uri = Uri.parse(
        'https://bsb.prts.cc/api/${SponsorBlockApi.withQuery(
          'userInfo',
          {
            'userID': 'abc',
            'values': '["viewCount","minutesSaved"]',
          },
        )}',
      );

      expect(uri.path, '/api/userInfo');
      expect(uri.queryParameters['userID'], 'abc');
      expect(uri.queryParameters['values'], '["viewCount","minutesSaved"]');
    });
  });

  group('SponsorBlockApi.portVideo', () {
    test('indexes a bvID by the first four characters of its sha256', () {
      expect(SponsorBlockApi.portVideoPath('BV1GJ411x7h7'), 'portVideo/d5c2');
      expect(SponsorBlockApi.portVideoPath('BV1xx411c7mD'), 'portVideo/4df8');
    });

    test('finds the entry of a video', () {
      final entries = [
        {'bvID': 'BV1xx411c7mD', 'cid': 123, 'ytbID': 'aaa'},
        {'bvID': 'BV1GJ411x7h7', 'cid': 123, 'ytbID': 'dQw4w9WgXcQ'},
      ];

      expect(
        SponsorBlockApi.matchPortVideo(entries, 'BV1GJ411x7h7', 123),
        'dQw4w9WgXcQ',
      );
    });

    test('accepts a cid stored as a string', () {
      final entries = [
        {'bvID': 'BV1GJ411x7h7', 'cid': '123', 'ytbID': 'dQw4w9WgXcQ'},
      ];

      expect(
        SponsorBlockApi.matchPortVideo(entries, 'BV1GJ411x7h7', 123),
        'dQw4w9WgXcQ',
      );
    });

    test('finds nothing when no entry belongs to the video', () {
      expect(SponsorBlockApi.matchPortVideo([], 'BV1GJ411x7h7', 123), isNull);
      expect(
        SponsorBlockApi.matchPortVideo(
          [
            {'bvID': 'BV1GJ411x7h7', 'cid': 456, 'ytbID': 'aaa'},
            {'bvID': 'BV1xx411c7mD', 'cid': 123, 'ytbID': 'bbb'},
          ],
          'BV1GJ411x7h7',
          123,
        ),
        isNull,
      );
    });
  });
}
