class Track {
  const Track({
    required this.id,
    required this.title,
    required this.artist,
    required this.ext,
    this.rid = '',
    this.album = '',
    this.size = 0,
    this.mtime = 0,
    this.duration = 0,
    this.lang = '',
    this.category = '',
    this.artists = const [],
    this.composer = '',
    this.genre = '',
    this.year = 0,
    this.tags = const [],
    this.userTags = const [],
  });

  final String id;
  final String rid;
  final String title;
  final String artist;
  final String album;
  final String ext;
  final int size;
  final int mtime;
  final double duration;
  final String lang;
  final String category;
  final List<String> artists;
  final String composer;
  final String genre;
  final int year;
  final List<String> tags;
  final List<String> userTags;

  static List<String> _stringList(dynamic raw) {
    if (raw is! List) return const [];
    return raw
        .map((e) => e.toString().trim())
        .where((e) => e.isNotEmpty)
        .toList();
  }

  factory Track.fromJson(Map<String, dynamic> json) {
    return Track(
      id: (json['id'] ?? '').toString(),
      rid: (json['rid'] ?? '').toString(),
      title: (json['title'] ?? '').toString(),
      artist: (json['artist'] ?? '').toString(),
      album: (json['album'] ?? '').toString(),
      ext: (json['ext'] ?? '').toString(),
      size: (json['size'] as num?)?.toInt() ?? 0,
      mtime: (json['mtime'] as num?)?.toInt() ?? 0,
      duration: (json['duration'] as num?)?.toDouble() ?? 0,
      lang: (json['lang'] ?? '').toString(),
      category: (json['category'] ?? '').toString(),
      artists: _stringList(json['artists']),
      composer: (json['composer'] ?? '').toString(),
      genre: (json['genre'] ?? '').toString(),
      year: (json['year'] as num?)?.toInt() ?? 0,
      tags: _stringList(json['tags']),
      userTags: _stringList(json['user_tags']),
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'rid': rid,
        'title': title,
        'artist': artist,
        'album': album,
        'ext': ext,
        'size': size,
        'mtime': mtime,
        'duration': duration,
        'lang': lang,
        'category': category,
        'artists': artists,
        'composer': composer,
        'genre': genre,
        'year': year,
        'tags': tags,
        'user_tags': userTags,
      };

  String get displayTitle => title.isEmpty ? '未知曲目' : title;
  String get displayArtist => artist.isEmpty ? '未知歌手' : artist;
  List<String> get displayArtists =>
      artists.isEmpty ? [displayArtist] : artists;

  String get sizeLabel {
    if (size <= 0) return '';
    final mb = size / (1024 * 1024);
    if (mb >= 1) return '${mb.toStringAsFixed(1)} MB';
    return '${(size / 1024).toStringAsFixed(0)} KB';
  }
}

class ArtistCount {
  const ArtistCount({required this.artist, required this.count, this.initial = ''});

  final String artist;
  final int count;
  final String initial;

  factory ArtistCount.fromJson(Map<String, dynamic> json) => ArtistCount(
        artist: (json['artist'] ?? '').toString(),
        count: (json['count'] as num?)?.toInt() ?? 0,
        initial: (json['initial'] ?? '').toString(),
      );
}

class FacetItem {
  const FacetItem({required this.value, required this.count, this.label = ''});

  final String value;
  final String label;
  final int count;

  String get displayLabel => label.isNotEmpty ? label : value;

  factory FacetItem.fromJson(Map<String, dynamic> json) => FacetItem(
        value: (json['value'] ?? '').toString(),
        label: (json['label'] ?? '').toString(),
        count: (json['count'] as num?)?.toInt() ?? 0,
      );
}

class Facets {
  const Facets({
    this.categories = const [],
    this.langs = const [],
    this.exts = const [],
    this.tags = const [],
    this.userTags = const [],
    this.genres = const [],
    this.decades = const [],
    this.albums = const [],
    this.total = 0,
  });

  final List<FacetItem> categories;
  final List<FacetItem> langs;
  final List<FacetItem> exts;
  final List<FacetItem> tags;
  final List<FacetItem> userTags;
  final List<FacetItem> genres;
  final List<FacetItem> decades;
  final List<FacetItem> albums;
  final int total;

  static List<FacetItem> _items(dynamic raw) {
    if (raw is! List) return const [];
    return raw
        .whereType<Map>()
        .map((e) => FacetItem.fromJson(e.cast<String, dynamic>()))
        .toList();
  }

  factory Facets.fromJson(Map<String, dynamic> json) => Facets(
        categories: _items(json['categories']),
        langs: _items(json['langs']),
        exts: _items(json['exts']),
        tags: _items(json['tags']),
        userTags: _items(json['user_tags']),
        genres: _items(json['genres']),
        decades: _items(json['decades']),
        albums: _items(json['albums']),
        total: (json['total'] as num?)?.toInt() ?? 0,
      );
}

class PeerCandidate {
  const PeerCandidate({
    required this.address,
    required this.family,
    required this.protocol,
    required this.source,
  });

  final String address;
  final String family;
  final String protocol;
  final String source;

  factory PeerCandidate.fromJson(Map<String, dynamic> json) => PeerCandidate(
        address: (json['address'] ?? '').toString(),
        family: (json['family'] ?? '').toString(),
        protocol: (json['protocol'] ?? '').toString(),
        source: (json['source'] ?? '').toString(),
      );
}

class AgentStatus {
  const AgentStatus({
    required this.agentId,
    required this.online,
    this.lastSeen = 0,
    this.libraryVersion = 0,
    this.publicCandidates = const [],
    this.natType = '',
  });

  final String agentId;
  final bool online;
  final int lastSeen;
  final int libraryVersion;
  final List<PeerCandidate> publicCandidates;

  /// Agent 心跳上报的 NAT 类型：cone / symmetric / blocked，旧版为空。
  final String natType;

  factory AgentStatus.fromJson(Map<String, dynamic> json) => AgentStatus(
        agentId: (json['agent_id'] ?? '').toString(),
        online: json['online'] == true,
        lastSeen: (json['last_seen'] as num?)?.toInt() ?? 0,
        libraryVersion: (json['library_version'] as num?)?.toInt() ?? 0,
        publicCandidates: (json['public_candidates'] as List?)
                ?.whereType<Map>()
                .map((e) => PeerCandidate.fromJson(e.cast<String, dynamic>()))
                .toList() ??
            const [],
        natType: (json['nat_type'] ?? '').toString(),
      );
}

class IceServerConfig {
  const IceServerConfig({
    required this.urls,
    this.username = '',
    this.credential = '',
  });

  final List<String> urls;
  final String username;
  final String credential;

  factory IceServerConfig.fromJson(Map<String, dynamic> json) {
    final rawUrls = json['urls'];
    final urls = <String>[];
    if (rawUrls is List) {
      urls.addAll(rawUrls.map((e) => e.toString()));
    } else if (rawUrls != null) {
      urls.add(rawUrls.toString());
    }
    return IceServerConfig(
      urls: urls,
      username: (json['username'] ?? '').toString(),
      credential: (json['credential'] ?? '').toString(),
    );
  }

  Map<String, dynamic> toRtcConfig() => {
        'urls': urls,
        if (username.isNotEmpty) 'username': username,
        if (credential.isNotEmpty) 'credential': credential,
      };
}

class ConnectSession {
  const ConnectSession({
    required this.sessionId,
    required this.sessionToken,
    required this.agentId,
    required this.agentOnline,
    required this.peerCandidates,
    required this.iceServers,
    required this.expiresAt,
    required this.signalPath,
  });

  final String sessionId;
  final String sessionToken;
  final String agentId;
  final bool agentOnline;
  final List<PeerCandidate> peerCandidates;
  final List<IceServerConfig> iceServers;
  final int expiresAt;
  final String signalPath;

  factory ConnectSession.fromJson(Map<String, dynamic> json) => ConnectSession(
        sessionId: (json['session_id'] ?? '').toString(),
        sessionToken: (json['session_token'] ?? '').toString(),
        agentId: (json['agent_id'] ?? '').toString(),
        agentOnline: json['agent_online'] == true,
        peerCandidates: (json['peer_candidates'] as List?)
                ?.whereType<Map>()
                .map((e) => PeerCandidate.fromJson(e.cast<String, dynamic>()))
                .toList() ??
            const [],
        iceServers: (json['ice_servers'] as List?)
                ?.whereType<Map>()
                .map((e) => IceServerConfig.fromJson(e.cast<String, dynamic>()))
                .toList() ??
            const [],
        expiresAt: (json['expires_at'] as num?)?.toInt() ?? 0,
        signalPath: (json['signal_path'] ?? '').toString(),
      );
}

class TrackPage {
  const TrackPage({
    required this.tracks,
    required this.total,
    required this.limit,
    required this.offset,
    required this.agent,
  });

  final List<Track> tracks;
  final int total;
  final int limit;
  final int offset;
  final AgentStatus? agent;
}
