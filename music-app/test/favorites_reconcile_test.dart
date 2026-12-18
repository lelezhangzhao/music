import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:music_app/models/models.dart';
import 'package:music_app/services/api_client.dart';
import 'package:music_app/services/app_controller.dart';
import 'package:music_app/services/favorites_sync.dart';
import 'package:shared_preferences/shared_preferences.dart';

Track _track({
  required String id,
  String title = '歌名',
  String artist = '歌手',
  String ext = 'mp3',
  String rid = '',
  int size = 0,
  int mtime = 0,
}) =>
    Track(
      id: id,
      title: title,
      artist: artist,
      ext: ext,
      rid: rid,
      size: size,
      mtime: mtime,
    );

TrackPage _page(List<Track> tracks, {int limit = 200, int offset = 0}) =>
    TrackPage(
      tracks: tracks,
      total: tracks.length,
      limit: limit,
      offset: offset,
      agent: null,
    );

class _FakeApiClient extends ApiClient {
  _FakeApiClient({this.library = const [], this.fail = false})
      : super('http://127.0.0.1:18080');

  final List<Track> library;
  final bool fail;
  int tracksCalls = 0;

  @override
  Future<TrackPage> tracks({
    Map<String, dynamic> filterQuery = const {},
    String agentId = '',
    int limit = 60,
    int offset = 0,
  }) async {
    tracksCalls++;
    if (fail) throw Exception('network down');
    final rawIds = (filterQuery['ids'] ?? '').toString();
    final q = (filterQuery['q'] ?? '').toString();
    List<Track> matched;
    if (rawIds.isNotEmpty) {
      final ids = rawIds.split(',').toSet();
      matched = library.where((t) => ids.contains(t.id)).toList();
    } else if (q.isNotEmpty) {
      final lower = q.toLowerCase();
      matched = library
          .where((t) =>
              t.title.toLowerCase().contains(lower) ||
              t.artist.toLowerCase().contains(lower))
          .toList();
    } else {
      matched = library;
    }
    final slice = matched.skip(offset).take(limit).toList();
    return TrackPage(
      tracks: slice,
      total: matched.length,
      limit: limit,
      offset: offset,
      agent: null,
    );
  }

  @override
  void close() {}
}

class _FakeFavoritesRemote implements FavoritesRemote {
  _FakeFavoritesRemote({Map<String, Track>? server})
      : server = <String, Track>{...?server};

  final Map<String, Track> server;
  int fetchCalls = 0;
  final List<String> setCalls = <String>[];

  @override
  Future<List<Track>> fetchFavorites({String agentId = ''}) async {
    fetchCalls++;
    return server.values.toList();
  }

  @override
  Future<void> setFavorite({
    required String trackId,
    required bool favorite,
    String agentId = '',
    Track? track,
  }) async {
    setCalls.add('$trackId:$favorite');
    if (!favorite) {
      server.remove(trackId);
      return;
    }
    server[trackId] ??= track ?? _track(id: trackId);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('搜索词与匹配打分', () {
    test('搜索词：原歌名、拆分片段与歌手去重后最多 4 个', () {
      final track = _track(id: 'x', title: '周杰伦 - 晴天', artist: '周杰伦');
      final terms = favoriteSearchTerms(track);
      expect(terms.first, '周杰伦 - 晴天');
      expect(terms, contains('晴天'));
      expect(terms.length, lessThanOrEqualTo(4));
      expect(terms.where((t) => t == '周杰伦').length, 1);
    });

    test('搜索词：空标题仅返回歌手，全空返回空列表', () {
      expect(
        favoriteSearchTerms(_track(id: 'x', title: '', artist: '歌手A')),
        ['歌手A'],
      );
      expect(
        favoriteSearchTerms(_track(id: 'x', title: '  ', artist: ' ')),
        isEmpty,
      );
    });

    test('匹配分数：size+mtime+ext、rid、归一化歌名+歌手、互换等档位', () {
      final stale = _track(
        id: 'old',
        title: '旧名',
        artist: '旧歌手',
        ext: 'flac',
        rid: 'r1',
        size: 1000,
        mtime: 2000,
      );
      // 纯改名：size/mtime/ext 相同（扩展名大小写不敏感）
      expect(
        favoriteMatchScore(
          stale,
          _track(
            id: 'new',
            title: '新名',
            artist: '新歌手',
            ext: 'FLAC',
            rid: 'r2',
            size: 1000,
            mtime: 2000,
          ),
        ),
        100,
      );
      // rid+size+ext
      expect(
        favoriteMatchScore(
          stale,
          _track(
            id: 'new',
            title: '新名',
            artist: '新歌手',
            ext: 'flac',
            rid: 'r1',
            size: 1000,
            mtime: 999,
          ),
        ),
        92,
      );
      // 归一化歌名+歌手+ext+size
      expect(
        favoriteMatchScore(
          stale,
          _track(
            id: 'new',
            title: '旧名',
            artist: '旧歌手',
            ext: 'flac',
            size: 1000,
            mtime: 999,
          ),
        ),
        88,
      );
      // 歌名+歌手+ext（size/mtime 不同）
      expect(
        favoriteMatchScore(
          stale,
          _track(
            id: 'new',
            title: '旧名',
            artist: '旧歌手',
            ext: 'flac',
            size: 5,
            mtime: 6,
          ),
        ),
        84,
      );
      // 歌名/歌手互换
      expect(
        favoriteMatchScore(
          stale,
          _track(
            id: 'new',
            title: '旧歌手',
            artist: '旧名',
            ext: 'flac',
            size: 5,
            mtime: 6,
          ),
        ),
        78,
      );

      final stale2 = _track(
        id: 'old',
        title: '同名',
        artist: '歌手A',
        ext: 'mp3',
        size: 500,
        mtime: 100,
      );
      // 歌名+size+ext（歌手不同）
      expect(
        favoriteMatchScore(
          stale2,
          _track(
            id: 'new',
            title: '同名',
            artist: '歌手B',
            ext: 'mp3',
            rid: 'x',
            size: 500,
            mtime: 999,
          ),
        ),
        74,
      );
      // 歌名+mtime+ext（size/歌手不同）
      expect(
        favoriteMatchScore(
          stale2,
          _track(
            id: 'new',
            title: '同名',
            artist: '歌手B',
            ext: 'mp3',
            size: 999,
            mtime: 100,
          ),
        ),
        72,
      );
      // 扩展名不兼容
      expect(
        favoriteMatchScore(
          stale2,
          _track(
            id: 'new',
            title: '同名',
            artist: '歌手A',
            ext: 'flac',
            size: 500,
            mtime: 100,
          ),
        ),
        0,
      );
      // 完全无关
      expect(
        favoriteMatchScore(
          stale2,
          _track(id: 'new', title: '别的', artist: '别人', ext: 'mp3', size: 1, mtime: 2),
        ),
        0,
      );
    });

    test('候选并列高分时拒绝匹配', () {
      final stale = _track(
        id: 'old',
        title: '歌名',
        artist: '歌手',
        ext: 'mp3',
        size: 100,
        mtime: 200,
      );
      final a = _track(id: 'a', title: '新A', artist: 'X', ext: 'mp3', size: 100, mtime: 200);
      final b = _track(id: 'b', title: '新B', artist: 'Y', ext: 'mp3', size: 100, mtime: 200);
      expect(matchMovedFavorite(stale, [a, b]), isNull);
    });

    test('唯一高分胜出，takenIds 与同 ID 被排除', () {
      final stale = _track(
        id: 'old',
        title: '歌名',
        artist: '歌手',
        ext: 'mp3',
        size: 100,
        mtime: 200,
      );
      final a = _track(id: 'a', title: '新A', artist: 'X', ext: 'mp3', size: 100, mtime: 200);
      final b = _track(id: 'b', title: '新B', artist: 'Y', ext: 'mp3', size: 100, mtime: 999);
      expect(matchMovedFavorite(stale, [a, b])?.id, 'a');
      expect(matchMovedFavorite(stale, [a, b], takenIds: {'a'}), isNull);
      expect(
        matchMovedFavorite(stale, [
          _track(
            id: 'old',
            title: '歌名',
            artist: '歌手',
            ext: 'mp3',
            size: 100,
            mtime: 200,
          ),
        ]),
        isNull,
      );
    });
  });

  group('reconcileFavorites', () {
    test('快照刷新、改名映射到新 ID、无法匹配的移除', () async {
      final staleExisting = _track(
        id: 'keep',
        title: '旧标题',
        artist: '歌手',
        ext: 'mp3',
        size: 10,
        mtime: 20,
      );
      final staleMoved = _track(
        id: 'old-moved',
        title: '旧名',
        artist: '旧歌手',
        ext: 'flac',
        size: 3000,
        mtime: 4000,
      );
      final staleGone = _track(
        id: 'old-gone',
        title: '已删除',
        artist: '无名',
        ext: 'mp3',
        size: 1,
        mtime: 2,
      );
      final refreshed = _track(
        id: 'keep',
        title: '新标题',
        artist: '歌手',
        ext: 'mp3',
        size: 10,
        mtime: 20,
      );
      final moved = _track(
        id: 'new-moved',
        title: '周杰伦 - 晴天',
        artist: '周杰伦',
        ext: 'flac',
        size: 3000,
        mtime: 4000,
      );

      final result = await reconcileFavorites(
        favorites: {
          staleExisting.id: staleExisting,
          staleMoved.id: staleMoved,
          staleGone.id: staleGone,
        },
        fetchByIds: (ids, limit, offset) async {
          if (offset > 0) return _page(const [], offset: offset);
          return _page([refreshed]);
        },
        search: (query) async {
          if (query.contains('旧名') || query.contains('旧歌手')) {
            return _page([moved]);
          }
          return _page(const []);
        },
      );
      expect(result.changed, isTrue);
      expect(result.refreshed, 1);
      expect(result.remapped, 1);
      expect(result.removed, 1);
      expect(result.favorites.keys.toList(), ['keep', 'new-moved']);
      expect(result.favorites['keep']!.title, '新标题');
      expect(result.favorites['new-moved']!.title, '周杰伦 - 晴天');
    });

    test('按归一化歌名+歌手匹配新 ID', () async {
      final stale = _track(
        id: 'old',
        title: ' 晴天 ',
        artist: '周杰伦',
        ext: 'mp3',
        size: 111,
        mtime: 222,
      );
      final candidate = _track(
        id: 'new',
        title: '晴天',
        artist: '周杰伦',
        ext: 'mp3',
        size: 999,
        mtime: 888,
      );
      final result = await reconcileFavorites(
        favorites: {stale.id: stale},
        fetchByIds: (ids, limit, offset) async => _page(const []),
        search: (query) async =>
            query == '晴天' ? _page([candidate]) : _page(const []),
      );
      expect(result.favorites.keys.single, 'new');
      expect(result.remapped, 1);
      expect(result.removed, 0);
    });

    test('旧收藏改名后与已存在收藏指向同一曲目时不重复添加', () async {
      final existing = _track(
        id: 'new-id',
        title: '歌名',
        artist: '歌手',
        ext: 'mp3',
        size: 100,
        mtime: 200,
      );
      final stale = _track(
        id: 'old-id',
        title: '旧名',
        artist: '歌手',
        ext: 'mp3',
        size: 100,
        mtime: 200,
      );
      final result = await reconcileFavorites(
        favorites: {existing.id: existing, stale.id: stale},
        fetchByIds: (ids, limit, offset) async => _page([existing]),
        search: (query) async => _page([existing]),
      );
      expect(result.favorites.keys.toList(), ['new-id']);
      expect(result.remapped, 0);
      expect(result.removed, 1);
    });

    test('超过 50 个收藏分批查询，单批结果按 offset 分页拉全', () async {
      final favorites = <String, Track>{
        for (var i = 0; i < 55; i++)
          'id$i': _track(
            id: 'id$i',
            title: '歌$i',
            artist: '手$i',
            ext: 'mp3',
            size: 10 + i,
            mtime: 100 + i,
          ),
      };
      final batchSizes = <int>[];
      final pageOffsets = <int>[];
      final all = favorites.values.toList();
      final result = await reconcileFavorites(
        favorites: favorites,
        fetchByIds: (ids, limit, offset) async {
          if (offset == 0) batchSizes.add(ids.length);
          pageOffsets.add(offset);
          final matched =
              all.where((t) => ids.contains(t.id)).toList(growable: false);
          final slice = matched.skip(offset).take(20).toList();
          return TrackPage(
            tracks: slice,
            total: matched.length,
            limit: limit,
            offset: offset,
            agent: null,
          );
        },
        search: (query) async => _page(const []),
      );
      expect(batchSizes, [50, 5]);
      expect(pageOffsets, [0, 20, 40, 0]);
      expect(result.favorites.length, 55);
      expect(result.changed, isFalse);
    });

    test('网络异常直接抛出，由调用方保留原收藏', () async {
      final stale = _track(id: 'id1', title: '歌', artist: '手', ext: 'mp3');
      await expectLater(
        reconcileFavorites(
          favorites: {'id1': stale},
          fetchByIds: (ids, limit, offset) async => throw Exception('network down'),
          search: (query) async => _page(const []),
        ),
        throwsA(isA<Exception>()),
      );
    });

    test('取消标记为真时返回原收藏且不产生变更', () async {
      final stale = _track(id: 'id1', title: '歌', artist: '手', ext: 'mp3');
      final result = await reconcileFavorites(
        favorites: {'id1': stale},
        fetchByIds: (ids, limit, offset) async => _page([
          _track(id: 'id1', title: '新标题', artist: '手', ext: 'mp3'),
        ]),
        search: (query) async => _page(const []),
        isCanceled: () => true,
      );
      expect(result.changed, isFalse);
      expect(result.favorites['id1']!.title, '歌');
    });

    test('空收藏不发起任何请求', () async {
      var calls = 0;
      final result = await reconcileFavorites(
        favorites: const {},
        fetchByIds: (_, __, ___) async {
          calls++;
          return _page(const []);
        },
        search: (_) async {
          calls++;
          return _page(const []);
        },
      );
      expect(calls, 0);
      expect(result.changed, isFalse);
    });
  });

  group('AppController.syncFavorites', () {
    const key = 'favorites::http://127.0.0.1:18080::tester';

    test('把改名后的旧收藏映射为新 ID 并持久化，二次对账幂等', () async {
      final oldTrack = _track(
        id: 'old-id',
        title: '晴天',
        artist: '周杰伦',
        ext: 'flac',
        size: 3000,
        mtime: 4000,
      );
      final newTrack = _track(
        id: 'new-id',
        title: '周杰伦 - 晴天',
        artist: '周杰伦',
        ext: 'flac',
        size: 3000,
        mtime: 4000,
      );
      SharedPreferences.setMockInitialValues(<String, Object>{
        key: jsonEncode([oldTrack.toJson()]),
      });
      final controller = AppController();
      addTearDown(controller.dispose);
      await controller.init();
      controller.api = _FakeApiClient(library: [newTrack]);
      controller.username = 'tester';
      controller.favorites[oldTrack.id] = oldTrack;

      var notified = 0;
      controller.addListener(() => notified++);

      final changed = await controller.syncFavorites();
      expect(changed, isTrue);
      expect(controller.favorites.keys.toList(), ['new-id']);
      expect(controller.favorites['new-id']!.title, '周杰伦 - 晴天');
      expect(notified, greaterThan(0));

      final stored =
          jsonDecode(controller.prefs!.getString(key)!) as List<dynamic>;
      expect((stored.single as Map)['id'], 'new-id');
      expect((stored.single as Map)['title'], '周杰伦 - 晴天');

      // 幂等：再次对账无变化
      expect(await controller.syncFavorites(), isFalse);
    });

    test('并发调用 share 同一次对账', () async {
      final oldTrack = _track(
        id: 'old-id',
        title: '晴天',
        artist: '周杰伦',
        ext: 'flac',
        size: 3000,
        mtime: 4000,
      );
      final newTrack = _track(
        id: 'new-id',
        title: '周杰伦 - 晴天',
        artist: '周杰伦',
        ext: 'flac',
        size: 3000,
        mtime: 4000,
      );
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final controller = AppController();
      addTearDown(controller.dispose);
      await controller.init();
      final fake = _FakeApiClient(library: [newTrack]);
      controller.api = fake;
      controller.username = 'tester';
      controller.favorites[oldTrack.id] = oldTrack;

      final f1 = controller.syncFavorites();
      final f2 = controller.syncFavorites();
      expect(identical(f1, f2), isTrue);
      expect(await f1, isTrue);
      expect(fake.tracksCalls, 2); // 1 次按 ids 查询 + 1 次搜索
    });

    test('网络失败时保留原收藏且不改动持久化数据', () async {
      final oldTrack = _track(
        id: 'old-id',
        title: '旧名',
        artist: '旧歌手',
        ext: 'mp3',
        size: 10,
        mtime: 20,
      );
      final initialJson = jsonEncode([oldTrack.toJson()]);
      SharedPreferences.setMockInitialValues(<String, Object>{
        key: initialJson,
      });
      final controller = AppController();
      addTearDown(controller.dispose);
      await controller.init();
      controller.api = _FakeApiClient(fail: true);
      controller.username = 'tester';
      controller.favorites[oldTrack.id] = oldTrack;

      expect(await controller.syncFavorites(), isFalse);
      expect(controller.favorites.keys.toList(), ['old-id']);
      expect(controller.favorites['old-id']!.title, '旧名');
      expect(controller.prefs!.getString(key), initialJson);
    });

    test('未登录/空收藏时安全返回 false', () async {
      final controller = AppController();
      addTearDown(controller.dispose);
      expect(await controller.syncFavorites(), isFalse);
      controller.api = _FakeApiClient();
      expect(await controller.syncFavorites(), isFalse);
    });
  });

  group('FavoritesSyncController 首次迁移与运行期对账', () {
    const baseUrl = 'http://127.0.0.1:18080';
    const user = 'tester';
    const favoritesKey = 'favorites::$baseUrl::$user';
    const migratedKey = 'favorites_server_v1::$baseUrl::$user';

    test('首次迁移先对账旧收藏再上传新 ID，服务端列表不覆盖新收藏', () async {
      final oldTrack = _track(
        id: 'old-id',
        title: '晴天',
        artist: '周杰伦',
        ext: 'flac',
        size: 3000,
        mtime: 4000,
      );
      final newTrack = _track(
        id: 'new-id',
        title: '周杰伦 - 晴天',
        artist: '周杰伦',
        ext: 'flac',
        size: 3000,
        mtime: 4000,
      );
      SharedPreferences.setMockInitialValues(<String, Object>{
        favoritesKey: jsonEncode([oldTrack.toJson()]),
      });
      final prefs = await SharedPreferences.getInstance();
      final favorites = <String, Track>{oldTrack.id: oldTrack};
      final remote = _FakeFavoritesRemote();
      var migrateCalls = 0;
      final sync = FavoritesSyncController(
        prefs: prefs,
        baseUrl: baseUrl,
        user: user,
        favorites: favorites,
        remote: remote,
        onChanged: () {},
        migrateLegacy: (local) async {
          migrateCalls++;
          return <String, Track>{newTrack.id: newTrack};
        },
      );
      addTearDown(sync.dispose);

      await sync.start();
      await sync.syncNow();

      expect(migrateCalls, 1);
      expect(favorites.keys.toList(), ['new-id']);
      expect(remote.setCalls, ['old-id:false', 'new-id:true']);
      expect(remote.server.keys.toList(), ['new-id']);
      expect(prefs.getBool(migratedKey), isTrue);
      final stored =
          jsonDecode(prefs.getString(favoritesKey)!) as List<dynamic>;
      expect((stored.single as Map)['id'], 'new-id');
    });

    test('首次迁移对账失败时不写迁移标记、不覆盖本地旧收藏', () async {
      final oldTrack = _track(id: 'old-id', title: '晴天', artist: '周杰伦');
      SharedPreferences.setMockInitialValues(<String, Object>{
        favoritesKey: jsonEncode([oldTrack.toJson()]),
      });
      final prefs = await SharedPreferences.getInstance();
      final favorites = <String, Track>{oldTrack.id: oldTrack};
      final remote = _FakeFavoritesRemote();
      final sync = FavoritesSyncController(
        prefs: prefs,
        baseUrl: baseUrl,
        user: user,
        favorites: favorites,
        remote: remote,
        onChanged: () {},
        retryDelay: const Duration(hours: 1),
        migrateLegacy: (local) async => throw Exception('network down'),
      );
      addTearDown(sync.dispose);

      await sync.syncNow();

      expect(favorites.keys.toList(), ['old-id']);
      expect(prefs.getBool(migratedKey), isNull);
      expect(remote.fetchCalls, 0);
      expect(remote.setCalls, isEmpty);
    });

    test('运行期 applyReconciled 对账迁移后删除旧 ID、上传新 ID 并保留服务端结果', () async {
      final oldTrack = _track(
        id: 'old-id',
        title: '晴天',
        artist: '周杰伦',
        ext: 'flac',
        size: 3000,
        mtime: 4000,
      );
      final newTrack = _track(
        id: 'new-id',
        title: '周杰伦 - 晴天',
        artist: '周杰伦',
        ext: 'flac',
        size: 3000,
        mtime: 4000,
      );
      final other = _track(id: 'other', title: '其它', artist: '某人');
      SharedPreferences.setMockInitialValues(<String, Object>{
        favoritesKey: jsonEncode([oldTrack.toJson(), other.toJson()]),
        migratedKey: true,
      });
      final prefs = await SharedPreferences.getInstance();
      final favorites = <String, Track>{
        oldTrack.id: oldTrack,
        other.id: other,
      };
      final remote = _FakeFavoritesRemote(server: {other.id: other});
      final sync = FavoritesSyncController(
        prefs: prefs,
        baseUrl: baseUrl,
        user: user,
        favorites: favorites,
        remote: remote,
        onChanged: () {},
      );
      addTearDown(sync.dispose);

      await sync.applyReconciled({newTrack.id: newTrack, other.id: other});
      await sync.syncNow();

      expect(favorites.keys.toSet(), {'new-id', 'other'});
      expect(remote.setCalls, contains('old-id:false'));
      expect(remote.setCalls, contains('new-id:true'));
      expect(remote.server.keys.toSet(), {'new-id', 'other'});
    });
  });
}
