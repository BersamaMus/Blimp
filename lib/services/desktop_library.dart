import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:audio_metadata_reader/audio_metadata_reader.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'media_library.dart';
import 'safe_write.dart';

/// Whether this is the desktop app, which finds songs by scanning a music
/// folder instead of asking Android for them.
final isDesktop = Platform.isWindows || Platform.isLinux || Platform.isMacOS;

/// One frame of an ID3 tag.
typedef Id3Frame = ({String id, Uint8List flags, Uint8List data});

/// The desktop app's library: the audio files in one folder and those under
/// it, read from their tags. What Android's media index and Blimp's Kotlin
/// code tell the phone app, this works out from the files themselves.
abstract final class DesktopLibrary {
  static const _folderKey = 'desktopMusicFolder';

  static const _extensions = {'mp3', 'flac', 'm4a', 'aac', 'alac', 'ogg', 'oga', 'opus', 'wav', 'wma', 'aiff', 'aif'};

  /// What each scanned song's file says beyond what [Song] holds (format,
  /// ReplayGain, release type), by song id; see [_read].
  static Map<int, Map<String, Object?>> _details = {};

  /// [_details] of songs opened from outside the music folder, kept across
  /// scans so their covers and details still work.
  static final Map<int, Map<String, Object?>> _opened = {};

  /// The user's Music folder, e.g. C:/Users/Ana/Music.
  static String get defaultFolder =>
      '${Platform.environment['USERPROFILE'] ?? Platform.environment['HOME'] ?? ''}/Music'.replaceAll(r'\', '/');

  /// The folder scanned for songs: the one picked in Settings, or Music.
  static Future<String> musicFolder() async =>
      (await SharedPreferences.getInstance()).getString(_folderKey) ?? defaultFolder;

  static Future<void> setMusicFolder(String path) async =>
      (await SharedPreferences.getInstance()).setString(_folderKey, path.replaceAll(r'\', '/'));

  /// Where the scan and shrunk covers are kept: the local cache folder, as
  /// both can be made again (on Windows, AppData\Local, not the Roaming
  /// folder that follows the user between PCs). Tests point it elsewhere.
  @visibleForTesting
  static String? cachePathOverride;

  static Future<String> _cachePath() async => cachePathOverride ?? (await getApplicationCacheDirectory()).path;

  /// Every song in [musicFolder]. Tags are read off the UI thread, and only
  /// for files that changed since the last scan, which is saved.
  static Future<List<Song>> getSongs() async {
    final folder = await musicFolder();
    final cache = '${await _cachePath()}/desktop_library.json';
    final maps = await Isolate.run(() => _scan(folder, cache));
    _details = {..._opened, for (final map in maps) map['id'] as int: map};
    return maps.map(Song.fromMap).toList();
  }

  /// The song id for the file at [path], as a scan gives it.
  static int idOf(String path) => stableId(path.replaceAll(r'\', '/').toLowerCase());

  /// The songs at [paths], opened with Blimp or dragged onto it: audio files,
  /// and those in folders among them, sorted by path. Songs [known] has
  /// (the library's) are taken from it; others are read from their files.
  static Future<List<Song>> songsAt(List<String> paths, {required Song? Function(int id) known}) async {
    final files = await Isolate.run(() => _audioFilesAt(paths));
    final unread = [for (final file in files) if (known(idOf(file.path)) == null) file];
    final read = await Isolate.run(() => [for (final f in unread) _read(f.path, f.modified, f.size)]);
    for (final map in read) {
      final id = map['id'] as int;
      _opened[id] = map;
      _details[id] = map;
    }
    final readById = {for (final map in read) map['id'] as int: Song.fromMap(map)};
    return [for (final file in files) ?(known(idOf(file.path)) ?? readById[idOf(file.path)])];
  }

  static List<({String path, int modified, int size})> _audioFilesAt(List<String> paths) {
    final found = <({String path, int modified, int size})>[];
    void add(FileSystemEntity entry) {
      final path = entry.path.replaceAll(r'\', '/');
      if (entry is Directory) {
        final List<FileSystemEntity> entries;
        try {
          entries = entry.listSync(followLinks: false)..sort((a, b) => a.path.toLowerCase().compareTo(b.path.toLowerCase()));
        } on FileSystemException {
          return;
        }
        for (final child in entries) {
          if (!child.path.replaceAll(r'\', '/').split('/').last.startsWith('.')) add(child);
        }
      } else if (entry is File && _extensions.contains(_extension(path))) {
        try {
          final stat = entry.statSync();
          found.add((path: path, modified: stat.modified.millisecondsSinceEpoch, size: stat.size));
        } on FileSystemException {
          return;
        }
      }
    }

    for (final path in paths) {
      add(FileSystemEntity.isDirectorySync(path) ? Directory(path) : File(path));
    }
    return found;
  }

  // ---------------------------------------------------------------------
  // What MediaLibrary asks of Android, answered from the scan.

  /// The song's format, as read in the scan; null if it wasn't.
  static AudioFormat? audioFormat(Song song) => switch (_details[song.id]) {
    final map? when map['mime'] != null => AudioFormat.fromMap(map, song),
    _ => null,
  };

  /// ReplayGain's track gain, in dB, when tagged.
  static double? gain(Song song) => _details[song.id]?['gain'] as double?;

  /// The release type ("album", "ep" or "single") of each of [ids] tagged
  /// with one.
  static Map<int, String> releaseTypes(List<int> ids) => {
    for (final id in ids)
      if (_details[id]?['releaseType'] case final String type) id: type,
  };

  /// The ids of [songs] that are hi-res (lossless, better than CD quality).
  static Set<int> hiRes(List<Song> songs) => {
    for (final song in songs)
      if (audioFormat(song)?.isHiRes ?? false) song.id,
  };

  /// The song's lyrics, from its tags or a .lrc file beside it.
  static Future<String?> lyrics(Song song) async {
    final path = song.path;
    if (path == null) return null;
    return Isolate.run(() => _readLyrics(path));
  }

  /// Just the lyrics saved inside the song's file, not a .lrc file beside
  /// it; null if it has none. Throws if the file can't be read.
  static Future<String?> embeddedLyrics(Song song) async {
    final path = song.path;
    if (path == null) throw const FileSystemException("Couldn't find the song's file.");
    return Isolate.run(() => _embeddedLyrics(path));
  }

  /// Where taggers put lyrics other than a tag's own lyrics field, as the
  /// phone app reads them (EmbeddedLyrics.kt).
  static const lyricsKeys = ['LYRICS', 'UNSYNCEDLYRICS', 'UNSYNCED LYRICS', 'SYNCEDLYRICS'];

  /// The lyrics in [path]'s own tags, tidied. Null if it has none. The tag
  /// editor replaces what it's told is there, so this throws if the tags
  /// are damaged or their lyrics can't be read, where saying there are none
  /// would have saving lose them.
  static String? _embeddedLyrics(String path) {
    final file = File(path);
    if (_id3Tag(file) case (:final version, :final frames)) return _id3Lyrics(frames, version);
    if (_cleanLyrics(readMetadata(file).lyrics) case final text?) return text;
    final tags = _customTags(file);
    return lyricsKeys.map((key) => _cleanLyrics(tags[key])).nonNulls.firstOrNull;
  }

  /// [text] with even line endings and no space around it; null if that
  /// leaves nothing.
  static String? _cleanLyrics(String? text) {
    final cleaned = text?.replaceAll('\r\n', '\n').replaceAll('\r', '\n').trim();
    return cleaned == null || cleaned.isEmpty ? null : cleaned;
  }

  /// The lyrics of each of [songs] as written, by id, null for those with
  /// none, read together in one isolate. Songs whose files aren't there
  /// (on a drive that's unplugged, say) are left out, to try again later.
  static Future<Map<int, String?>> lyricsOf(List<Song> songs) {
    final paths = {for (final s in songs) s.id: ?s.path};
    return Isolate.run(() => {
      for (final MapEntry(:key, :value) in paths.entries)
        if (File(value).existsSync()) key: _readLyrics(value),
    });
  }

  /// A stamp for each of [songs] that changes when its file or the .lrc
  /// file beside it does, by id; songs whose files aren't there are left
  /// out.
  static Future<Map<int, String>> lyricsStamps(List<Song> songs) {
    final paths = {for (final s in songs) s.id: ?s.path};
    return Isolate.run(() => {
      for (final MapEntry(:key, :value) in paths.entries) key: ?_lyricsStamp(value),
    });
  }

  static String? _lyricsStamp(String path) {
    if (!path.contains('.')) return null;
    final song = File(path).statSync();
    if (song.type == FileSystemEntityType.notFound) return null;
    final lrc = File(_lrcPath(path)).statSync();
    final lrcModified = lrc.type == FileSystemEntityType.notFound ? 0 : lrc.modified.millisecondsSinceEpoch;
    return '${song.size}.${song.modified.millisecondsSinceEpoch}.$lrcModified';
  }

  static String _lrcPath(String path) => '${path.substring(0, path.lastIndexOf('.'))}.lrc';

  static String? _readLyrics(String path) {
    try {
      if (_embeddedLyrics(path) case final text?) return text;
    } catch (_) {
      // Too unusual to edit safely, but the tag reader may still manage to
      // show them. If not, try for a .lrc file instead.
      try {
        if (_cleanLyrics(readMetadata(File(path)).lyrics) case final text?) return text;
      } catch (_) {}
    }
    try {
      final lrc = File(_lrcPath(path));
      return lrc.existsSync() ? _cleanLyrics(_readText(lrc)) : null;
    } on Object {
      return null;
    }
  }

  /// A text file's contents: UTF-8, or else as Windows' older "ANSI" text,
  /// which many .lrc files are saved as.
  static String _readText(File file) {
    final bytes = file.readAsBytesSync();
    try {
      return utf8.decode(bytes);
    } on FormatException {
      return latin1.decode(bytes);
    }
  }

  /// Covers kept beside the songs, used when a file has none of its own.
  static const _folderCovers = ['cover', 'folder', 'front', 'album', 'albumart'];
  static const _imageExtensions = ['jpg', 'jpeg', 'png'];

  /// The song's cover at most [size] pixels across, as PNG; null if it has
  /// none. Covers are read from the file (or one beside it) and shrunk once,
  /// then kept on disk, as reading and shrinking them takes a moment.
  static Future<Uint8List?> artwork(int songId, int size) async => (await _artworkFile(songId, size))?.readAsBytes();

  /// Where the song's cover at [size] is saved, for Windows' media controls,
  /// which take a file; null if it has none.
  static Future<String?> artworkPath(int songId, int size) async => (await _artworkFile(songId, size))?.path;

  static const _waveformChannel = MethodChannel('blimp/waveform');

  /// How loud the song is across [points] equal slices of it, each 0..255
  /// (255 the loudest slice), for the waveform seek bar; null if the file
  /// can't be decoded. Windows decodes it (windows/runner/waveform.cpp),
  /// once per song: it's then kept on disk.
  static Future<Uint8List?> waveform(int songId, int points) async {
    final details = _details[songId];
    final path = details?['path'] as String?;
    if (path == null) return null;
    // Named by when the song's file changed. Saving tags that keep the date
    // doesn't touch the sound.
    final cached = File('${await _cachePath()}/waveforms/${songId}_${points}_${details!['dateAdded']}');
    if (await cached.exists()) return cached.readAsBytes();
    final levels = await _waveformChannel.invokeMethod<Float64List>('levels', {'path': path, 'points': points});
    if (levels == null || levels.isEmpty) return null;
    final loudest = levels.reduce(max);
    if (loudest <= 0) return null;
    final bytes = Uint8List.fromList([for (final level in levels) (level / loudest * 255).round().clamp(0, 255)]);
    await cached.parent.create(recursive: true);
    // A half-saved one would be trusted from then on.
    await writeSafely(cached, bytes);
    return bytes;
  }

  /// Decodes pieces of the file at [path]; see [MediaLibrary.readAudio].
  static Future<Map<Object?, Object?>?> readAudio(String path, Float64List starts, double seconds, int every) =>
      _waveformChannel.invokeMapMethod<Object?, Object?>('samples', {
        'path': path,
        'starts': starts,
        'seconds': seconds,
        'every': every,
      });

  /// The saved PNG of the song's cover at [size], made if it isn't yet;
  /// null if the song has no cover.
  static Future<File?> _artworkFile(int songId, int size) async {
    final details = _details[songId];
    final path = details?['path'] as String?;
    if (path == null) return null;
    // Named by the file's date and length, so a new cover is picked up even
    // when saving it kept the date.
    final cached = File('${await _cachePath()}/artwork/${songId}_${size}_${details!['dateAdded']}_${details['size']}.png');
    if (!await cached.exists()) {
      final original = await Isolate.run(() => _readCover(path));
      final shrunk = original == null ? null : await _shrink(original, size);
      await cached.parent.create(recursive: true);
      // A half-saved one would be trusted from then on, as a broken cover or none.
      await writeSafely(cached, shrunk ?? Uint8List(0));
    }
    // Empty means it was looked for before and has none.
    return await cached.length() == 0 ? null : cached;
  }

  /// Those of the files at [paths] with no cover, in their tags or beside them.
  static Future<Set<String>> withoutCovers(List<String> paths) =>
      Isolate.run(() => {for (final path in paths) if (_readCover(path) == null) path});

  static Uint8List? _readCover(String path) {
    try {
      final pictures = readMetadata(File(path), getImage: true).pictures;
      final front = pictures.where((p) => p.pictureType == PictureType.coverFront).firstOrNull ?? pictures.firstOrNull;
      if (front != null && front.bytes.isNotEmpty) return front.bytes;
    } catch (_) {
      // Unreadable tags: look beside the file instead.
    }
    final folder = path.substring(0, path.lastIndexOf('/'));
    final List<FileSystemEntity> entries;
    try {
      entries = Directory(folder).listSync(followLinks: false);
    } on FileSystemException {
      return null;
    }
    // Windows names ignore case: Folder.jpg is folder.jpg.
    final byName = {
      for (final entry in entries)
        if (entry is File) entry.path.replaceAll(r'\', '/').split('/').last.toLowerCase(): entry,
    };
    for (final name in _folderCovers) {
      for (final ext in _imageExtensions) {
        if (byName['$name.$ext'] case final file?) return file.readAsBytesSync();
      }
    }
    return null;
  }

  /// [bytes] decoded and, if bigger, shrunk to [size] across; null if they
  /// aren't an image Flutter can read.
  static Future<Uint8List?> _shrink(Uint8List bytes, int size) async {
    try {
      final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
      final descriptor = await ui.ImageDescriptor.encoded(buffer);
      final wide = descriptor.width >= descriptor.height;
      final big = (wide ? descriptor.width : descriptor.height) > size;
      final codec = await descriptor.instantiateCodec(
        targetWidth: big && wide ? size : null,
        targetHeight: big && !wide ? size : null,
      );
      final image = (await codec.getNextFrame()).image;
      final png = await image.toByteData(format: ui.ImageByteFormat.png);
      image.dispose();
      codec.dispose();
      descriptor.dispose();
      buffer.dispose();
      return png?.buffer.asUint8List();
    } on Exception {
      return null;
    }
  }

  // ---------------------------------------------------------------------
  // Scanning, in background isolates.

  /// Bump when [_read] learns something new, so files are read afresh.
  static const _cacheVersion = 3;

  /// Added to a song's name for the edited copy [TagEditor] makes beside it,
  /// before it takes the song's place.
  static const editSuffix = '.blimp-edit';

  /// Removes an edited copy left beside a song when Blimp was closed or the
  /// PC lost power mid-save (the song itself is as it was). Only old ones,
  /// so a save still going on isn't disturbed.
  static void _removeLeftoverEdit(File file) {
    try {
      if (DateTime.now().difference(file.statSync().modified) > const Duration(hours: 1)) file.deleteSync();
    } on FileSystemException {
      // In use or already gone: the next scan tries again.
    }
  }

  static Future<List<Map<String, Object?>>> _scan(String root, String cachePath) async {
    final cacheFile = File(cachePath);
    // path -> {modified, size, song}; files unchanged since are not re-read.
    var cached = <String, Object?>{};
    try {
      final json = jsonDecode(cacheFile.readAsStringSync()) as Map<String, Object?>;
      if (json['version'] == _cacheVersion) cached = json['files'] as Map<String, Object?>;
    } catch (_) {
      // No cache yet, or an unreadable one: everything is read.
    }

    // Find the files first; that's quick. Reading their tags isn't.
    final found = <({String path, int modified, int size})>[];
    final pending = [Directory(root)];
    while (pending.isNotEmpty) {
      final List<FileSystemEntity> entries;
      try {
        entries = pending.removeLast().listSync(followLinks: false);
      } on FileSystemException {
        // A folder Windows won't let us into: skip it, keep the rest.
        continue;
      }
      for (final entry in entries) {
        final path = entry.path.replaceAll(r'\', '/');
        final name = path.substring(path.lastIndexOf('/') + 1);
        // Hidden folders, and what macOS leaves in zips (__MACOSX, and ._
        // files that only look like songs).
        if (name.startsWith('.') || name == '__MACOSX') continue;
        if (entry is Directory) {
          pending.add(entry);
        } else if (entry is File && name.endsWith(editSuffix)) {
          _removeLeftoverEdit(entry);
        } else if (entry is File && _extensions.contains(_extension(name))) {
          try {
            final stat = entry.statSync();
            found.add((path: path, modified: stat.modified.millisecondsSinceEpoch, size: stat.size));
          } on FileSystemException {
            continue;
          }
        }
      }
    }

    final songs = <String, Map<String, Object?>>{
      for (final file in found)
        if (cached[file.path] case {'modified': final m, 'size': final s, 'song': final Map<String, Object?> old}
            when m == file.modified && s == file.size)
          file.path: old,
    };
    // New and changed files, read a share per core: on a first scan, this
    // is most of the wait.
    final unread = [
      for (final file in found)
        if (!songs.containsKey(file.path)) file,
    ];
    final workers = Platform.numberOfProcessors.clamp(1, 8);
    final batches = await Future.wait([
      for (var w = 0; w < workers && w < unread.length; w++)
        Isolate.run(
          () => [
            for (var i = w; i < unread.length; i += workers) _read(unread[i].path, unread[i].modified, unread[i].size),
          ],
        ),
    ]);
    for (final song in batches.expand((batch) => batch)) {
      songs[song['path'] as String] = song;
    }

    try {
      cacheFile.parent.createSync(recursive: true);
      writeStringSafelySync(
        cacheFile,
        jsonEncode({
          'version': _cacheVersion,
          'files': {
            for (final file in found)
              file.path: {'modified': file.modified, 'size': file.size, 'song': songs[file.path]},
          },
        }),
      );
    } on FileSystemException {
      // Not saved: the next scan reads everything again, that's all.
    }
    return [for (final file in found) songs[file.path]!];
  }

  /// The file at [path] as the map [Song.fromMap] takes, as Android sends songs, plus
  /// its format, ReplayGain and release type.
  static Map<String, Object?> _read(String path, int modified, int size) {
    final file = File(path);
    AudioMetadata? tags;
    try {
      tags = readMetadata(file);
    } catch (_) {
      // Untagged or a format the reader doesn't know: still listed, by name.
    }
    final custom = _customTags(file);
    final header = _header(file);
    final ext = _extension(path);
    final name = path.substring(path.lastIndexOf('/') + 1);
    final folder = path.substring(0, path.lastIndexOf('/'));
    final album = _text(tags?.album);
    final albumArtist = _text(tags?.albumArtist);
    // M4A can be either, so only the file itself can say.
    final alac = ext == 'm4a' && isAlac(file);
    final lossless = alac || const {'flac', 'wav', 'aiff', 'aif', 'alac'}.contains(ext);
    return {
      // Windows paths ignore case, so the same file keeps its id however
      // it's spelled.
      'id': stableId(path.toLowerCase()),
      'title': _text(tags?.title) ?? name.substring(0, name.lastIndexOf('.')),
      'uri': file.uri.toString(),
      'artist': _text(tags?.artist),
      'album': album,
      // An album is its name and who it's by, or else its folder, so two
      // albums both called "Greatest Hits" stay apart.
      'albumId': album == null ? null : stableId('${(albumArtist ?? folder).toLowerCase()}\n${album.toLowerCase()}'),
      'albumArtist': albumArtist,
      'duration': tags?.duration?.inMilliseconds,
      'track': tags?.trackNumber,
      'disc': tags?.discNumber,
      'year': tags?.year?.year,
      'genre': tags?.genres.map(_text).nonNulls.firstOrNull,
      'dateAdded': modified ~/ 1000,
      'size': size,
      'path': path,
      // As AudioFormat.fromMap reads them.
      'mime': alac ? 'audio/alac' : _mimes[ext],
      'sampleRate': header?.sampleRate ?? tags?.sampleRate,
      // Lossless files show bit depth instead, and the reader's figure for
      // them isn't a bitrate; left out, it's worked out from size and length.
      'bitrate': lossless ? null : _bitsPerSecond(tags?.bitrate),
      'bitsPerSample': header?.bitsPerSample,
      'channels': header?.channels,
      'gain': _parseGain(custom['REPLAYGAIN_TRACK_GAIN']),
      'releaseType': parseReleaseType(_releaseTypeKeys.map((k) => custom[k]).nonNulls.firstOrNull),
    };
  }

  static const _mimes = {
    'mp3': 'audio/mpeg',
    'flac': 'audio/flac',
    'm4a': 'audio/mp4a-latm',
    'aac': 'audio/aac',
    'alac': 'audio/alac',
    'ogg': 'audio/vorbis',
    'oga': 'audio/vorbis',
    'opus': 'audio/opus',
    'wav': 'audio/wav',
    'wma': 'audio/x-ms-wma',
    'aiff': 'audio/aiff',
    'aif': 'audio/aiff',
  };

  /// Whether the MP4 [file] holds ALAC. False if it can't be read.
  static bool isAlac(File file) {
    final RandomAccessFile reader;
    try {
      reader = file.openSync();
    } on FileSystemException {
      return false;
    }
    try {
      return _holdsAlac(reader, 0, reader.lengthSync());
    } on FileSystemException {
      return false;
    } finally {
      reader.closeSync();
    }
  }

  /// The boxes that lead down to a track's description of its audio.
  static const _mp4Path = {'moov', 'trak', 'mdia', 'minf', 'stbl'};

  /// Whether a track described between [from] and [to] is ALAC. Goes by the
  /// boxes' sizes, as the part that matters can be anywhere in the file.
  static bool _holdsAlac(RandomAccessFile reader, int from, int to) {
    var at = from;
    while (at + 8 <= to) {
      reader.setPositionSync(at);
      final head = reader.readSync(16);
      if (head.length < 8) return false;
      final data = ByteData.sublistView(head);
      final name = ascii.decode(head.sublist(4, 8), allowInvalid: true);
      var size = data.getUint32(0);
      var body = 8;
      if (size == 1) {
        if (head.length < 16) return false;
        size = data.getUint64(8);
        body = 16;
      } else if (size == 0) {
        // Runs to the end of the file.
        size = to - at;
      }
      if (size < body || at + size > to) return false;
      if (name == 'stsd') {
        // A version and count, then the first entry's size and its format.
        reader.setPositionSync(at + body + 12);
        if (ascii.decode(reader.readSync(4), allowInvalid: true) == 'alac') return true;
      } else if (_mp4Path.contains(name) && _holdsAlac(reader, at + body, at + size)) {
        return true;
      }
      at += size;
    }
    return false;
  }

  /// The reader gives some formats' bitrates in kbps and others in bps.
  static int? _bitsPerSecond(int? rate) => switch (rate) {
    null || <= 0 => null,
    < 2000 => rate * 1000,
    _ => rate,
  };

  /// Where taggers such as MusicBrainz Picard put the release type, as the
  /// phone app reads it (EmbeddedLyrics.kt).
  static const _releaseTypeKeys = ['RELEASETYPE', 'MUSICBRAINZ_ALBUMTYPE', 'MUSICBRAINZ ALBUM TYPE'];

  /// The free-form tags (ID3 TXXX frames, Vorbis comments), upper-cased.
  static Map<String, String> _customTags(File file) {
    // The tag reader reads all of an MP3 to time it; its ID3 tag is at the
    // start, so read just that.
    if (_extension(file.path) == 'mp3') return id3UserText(file);
    final Object raw;
    try {
      raw = readAllMetadata(file, getImage: false);
    } catch (_) {
      return const {};
    }
    final tags = switch (raw) {
      Mp3Metadata(:final customMetadata) => customMetadata,
      VorbisMetadata(:final unknowns, :final replayGainTrackGain) => {
        ...unknowns,
        'REPLAYGAIN_TRACK_GAIN': ?replayGainTrackGain.firstOrNull,
      },
      ApeMetadata(:final unknowns) => unknowns,
      _ => const <String, String>{},
    };
    return {for (final MapEntry(:key, :value) in tags.entries) key.toUpperCase(): value};
  }

  /// No ID3 tag is read past this, so a damaged size can't take all the memory.
  static const _maxId3 = 16 << 20;

  /// The user text frames (TXXX) of the ID3v2.3 or 2.4 tag at the start of
  /// [file], by upper-cased description; empty if it has none. Tags that
  /// are unsynchronised, compressed or encrypted are skipped, as rare.
  @visibleForTesting
  static Map<String, String> id3UserText(File file) {
    final RandomAccessFile reader;
    try {
      reader = file.openSync();
    } on FileSystemException {
      return const {};
    }
    try {
      final header = reader.readSync(10);
      if (header.length < 10 || ascii.decode(header.sublist(0, 3), allowInvalid: true) != 'ID3') return const {};
      final version = header[3];
      final flags = header[5];
      if ((version != 3 && version != 4) || flags & 0x80 != 0) return const {};
      final size = _syncsafe(header, 6);
      final tag = reader.readSync(min(size, _maxId3));
      final data = ByteData.sublistView(tag);
      var at = 0;
      if (flags & 0x40 != 0 && tag.length >= 4) {
        // An extended header to skip.
        at = version == 4 ? _syncsafe(tag, 0) : data.getUint32(0) + 4;
      }
      final frames = <String, String>{};
      while (at + 10 <= tag.length) {
        final id = ascii.decode(tag.sublist(at, at + 4), allowInvalid: true);
        if (id.codeUnitAt(0) == 0) break; // padding
        final length = version == 4 ? _syncsafe(tag, at + 4) : data.getUint32(at + 4);
        final formatFlags = tag[at + 9];
        final start = at + 10;
        at = start + length;
        if (length <= 0 || at > tag.length) break;
        if (id != 'TXXX') continue;
        // Compressed, encrypted or unsynchronised frames aren't worth it here.
        if (version == 4 ? formatFlags & 0x0E != 0 : formatFlags & 0xC0 != 0) continue;
        final body = tag.sublist(start + (version == 4 && formatFlags & 0x01 != 0 ? 4 : 0), at);
        if (userTextFrame(body) case (final description, final value)) frames[description.toUpperCase()] = value;
      }
      return frames;
    } on FileSystemException {
      return const {};
    } finally {
      reader.closeSync();
    }
  }

  /// The version and frames of the ID3 tag at the start of [file]; null if
  /// it doesn't start with one. Throws if the tag can't be read in full.
  static ({int version, List<Id3Frame> frames})? _id3Tag(File file) {
    final reader = file.openSync();
    try {
      final header = reader.readSync(10);
      if (header.length < 10 || ascii.decode(header.sublist(0, 3), allowInvalid: true) != 'ID3') return null;
      final version = header[3];
      final flags = header[5];
      // As the tag editor refuses them too.
      if ((version != 3 && version != 4) || flags & 0x80 != 0) throw const FormatException('Unusual tag');
      final body = reader.readSync(min(_syncsafe(header, 6), reader.lengthSync() - 10));
      final frames = id3Frames(body, version: version, flags: flags);
      if (frames == null) throw const FormatException('Damaged tag');
      return (version: version, frames: frames);
    } finally {
      reader.closeSync();
    }
  }

  /// The frames of an ID3 tag's [body]; null if they don't fit it, as when
  /// it's damaged.
  static List<Id3Frame>? id3Frames(Uint8List body, {required int version, required int flags}) {
    var first = 0;
    if (flags & 0x40 != 0 && body.length >= 4) {
      // An extended header, to skip.
      first = version == 4 ? _syncsafe(body, 0) : ByteData.sublistView(body).getUint32(0) + 4;
    }
    // Version 2.4 sizes are syncsafe, but iTunes and others write them as
    // plain numbers, so that's tried if they don't add up.
    return _framesFrom(body, first, syncsafe: version == 4) ??
        (version == 4 ? _framesFrom(body, first, syncsafe: false) : null);
  }

  static List<Id3Frame>? _framesFrom(Uint8List body, int at, {required bool syncsafe}) {
    final data = ByteData.sublistView(body);
    final frames = <Id3Frame>[];
    while (at + 10 <= body.length) {
      if (body[at] == 0) break; // Padding.
      final id = ascii.decode(body.sublist(at, at + 4), allowInvalid: true);
      if (!RegExp(r'^[A-Z0-9]{4}$').hasMatch(id)) return null;
      final length = syncsafe ? _syncsafe(body, at + 4) : data.getUint32(at + 4);
      final start = at + 10;
      if (start + length > body.length) return null;
      frames.add((id: id, flags: body.sublist(at + 8, at + 10), data: body.sublist(start, start + length)));
      at = start + length;
    }
    return frames;
  }

  /// [frame]'s contents with any wrapping taken off; null if it's compressed
  /// or encrypted, which can't be read.
  static Uint8List? _frameBody(Id3Frame frame, int version) {
    final format = frame.flags[1];
    if (version == 4 ? format & 0x0C != 0 : format & 0xC0 != 0) return null;
    var body = frame.data;
    if (version != 4) return body;
    if (format & 0x40 != 0) body = body.sublist(min(1, body.length));
    if (format & 0x01 != 0) body = body.sublist(min(4, body.length));
    if (format & 0x02 != 0) {
      // Every 0xFF 0x00 was written for 0xFF.
      body = Uint8List.fromList([
        for (var i = 0; i < body.length; i++)
          if (i == 0 || body[i] != 0 || body[i - 1] != 0xFF) body[i],
      ]);
    }
    return body;
  }

  /// A USLT frame's description and words; null if they can't be read. Its
  /// body is a TXXX frame's with a 3-letter language after the encoding.
  static (String, String)? _usltText(Id3Frame frame, int version) {
    final body = _frameBody(frame, version);
    if (body == null || body.length < 4) return null;
    return userTextFrame(Uint8List.fromList([body[0], ...body.skip(4)]));
  }

  /// Where the words shown as a tag's lyrics are among [frames]: with
  /// several languages, the first with any, as the phone app reads them.
  /// -1 if no USLT frame has any.
  static int shownLyricsFrame(List<Id3Frame> frames, int version) => frames.indexWhere(
    (f) => f.id == 'USLT' && (_usltText(f, version)?.$2.isNotEmpty ?? false),
  );

  /// The language and description of a readable USLT [frame], to save with
  /// new words.
  static (List<int>, String) lyricsLabel(Id3Frame frame, int version) =>
      (_frameBody(frame, version)!.sublist(1, 4), _usltText(frame, version)!.$1);

  static String? _id3Lyrics(List<Id3Frame> frames, int version) {
    final userText = <String, String>{};
    for (final frame in frames) {
      if (frame.id != 'USLT' && frame.id != 'TXXX') continue;
      final body = _frameBody(frame, version);
      // A hidden user text frame may be lyrics too.
      if (body == null) throw const FormatException("Lyrics can't be read");
      if (frame.id == 'TXXX') {
        if (userTextFrame(body) case (final description, final value)) {
          userText.putIfAbsent(description.toUpperCase(), () => value);
        }
      }
    }
    final shown = shownLyricsFrame(frames, version);
    if (shown >= 0) return _cleanLyrics(_usltText(frames[shown], version)?.$2);
    return lyricsKeys.map((key) => _cleanLyrics(userText[key])).nonNulls.firstOrNull;
  }

  static int _syncsafe(List<int> bytes, int at) =>
      (bytes[at] & 0x7F) << 21 | (bytes[at + 1] & 0x7F) << 14 | (bytes[at + 2] & 0x7F) << 7 | bytes[at + 3] & 0x7F;

  /// A TXXX frame's description and value: an encoding byte, then both,
  /// split by a terminator one byte wide, or two for UTF-16.
  static (String, String)? userTextFrame(Uint8List body) {
    if (body.isEmpty) return null;
    final encoding = body[0];
    final wide = encoding == 1 || encoding == 2;
    var end = 1;
    while (wide ? end + 1 < body.length && (body[end] | body[end + 1]) != 0 : end < body.length && body[end] != 0) {
      end += wide ? 2 : 1;
    }
    if (end >= body.length) return null;
    String text(Uint8List bytes) {
      final decoded = switch (encoding) {
        0 => latin1.decode(bytes),
        3 => utf8.decode(bytes, allowMalformed: true),
        _ => _utf16(bytes, bigEndian: encoding == 2),
      };
      return decoded.replaceAll('\u0000', '').trim();
    }

    return (text(body.sublist(1, end)), text(body.sublist(end + (wide ? 2 : 1))));
  }

  /// UTF-16 text, its byte order from a BOM if it starts with one.
  static String _utf16(Uint8List bytes, {required bool bigEndian}) {
    var at = 0;
    if (bytes.length >= 2 && ((bytes[0] == 0xFF && bytes[1] == 0xFE) || (bytes[0] == 0xFE && bytes[1] == 0xFF))) {
      bigEndian = bytes[0] == 0xFE;
      at = 2;
    }
    final units = [
      for (var i = at; i + 1 < bytes.length; i += 2)
        bigEndian ? bytes[i] << 8 | bytes[i + 1] : bytes[i + 1] << 8 | bytes[i],
    ];
    return String.fromCharCodes(units);
  }

  /// "-6.54 dB" as -6.54.
  static double? _parseGain(String? value) => double.tryParse(
    (value ?? '').trim().replaceFirst(RegExp(r'\s*db$', caseSensitive: false), '').replaceAll(',', '.'),
  );

  /// The main type from a release type tag: "album; compilation" or
  /// "Album/Live" is an album. Null for types other than album, EP and single.
  static String? parseReleaseType(String? value) =>
      switch (value?.trim().toLowerCase().split(RegExp(r'[;,/\s]+')).first) {
        final type? when const {'album', 'ep', 'single'}.contains(type) => type,
        _ => null,
      };

  /// Sample rate, bit depth and channels from a FLAC or WAV file's header,
  /// which the tag reader doesn't give.
  static ({int sampleRate, int bitsPerSample, int channels})? _header(File file) {
    final RandomAccessFile reader;
    try {
      reader = file.openSync();
    } on FileSystemException {
      return null;
    }
    try {
      final head = reader.readSync(64);
      if (head.length < 26) return null;
      final data = ByteData.sublistView(head);
      final magic = ascii.decode(head.sublist(0, 4), allowInvalid: true);
      if (magic == 'fLaC' && head[4] & 0x7F == 0) {
        // STREAMINFO, the first block: 20 bits of sample rate, 3 of channels
        // less one, 5 of bits per sample less one, from byte 18.
        final packed = data.getUint32(18);
        return (
          sampleRate: packed >> 12,
          channels: ((packed >> 9) & 0x7) + 1,
          bitsPerSample: ((packed >> 4) & 0x1F) + 1,
        );
      }
      if (magic == 'RIFF' && ascii.decode(head.sublist(8, 12), allowInvalid: true) == 'WAVE') {
        // Chunks follow; "fmt " is almost always first.
        var at = 12;
        while (at + 8 <= head.length) {
          final id = ascii.decode(head.sublist(at, at + 4), allowInvalid: true);
          final length = data.getUint32(at + 4, Endian.little);
          if (id == 'fmt ' && at + 24 <= head.length) {
            return (
              channels: data.getUint16(at + 10, Endian.little),
              sampleRate: data.getUint32(at + 12, Endian.little),
              bitsPerSample: data.getUint16(at + 22, Endian.little),
            );
          }
          at += 8 + length;
        }
      }
      return null;
    } on FileSystemException {
      return null;
    } finally {
      reader.closeSync();
    }
  }

  static String _extension(String path) => path.substring(path.lastIndexOf('.') + 1).toLowerCase();

  static String? _text(String? s) => switch (s?.trim()) {
    final t? when t.isNotEmpty => t,
    _ => null,
  };

  /// A song id from [key] that stays the same between runs, as playlists,
  /// favourites and history are saved by id. FNV-1a, kept to 53 bits so it
  /// survives a round trip through JSON numbers.
  static int stableId(String key) {
    var hash = 0xcbf29ce484222325;
    for (final byte in utf8.encode(key)) {
      hash ^= byte;
      hash *= 0x100000001b3;
    }
    return hash & 0x1FFFFFFFFFFFFF;
  }
}
