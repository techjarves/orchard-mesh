import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import 'runtime.dart';

String formatBytes(int bytes) => bytes >= 1 << 30
    ? '${(bytes / (1 << 30)).toStringAsFixed(2)} GiB'
    : '${(bytes / (1 << 20)).toStringAsFixed(1)} MiB';

class CatalogModel {
  const CatalogModel(
    this.name,
    this.filename,
    this.bytes,
    this.sha256,
    this.url,
  );
  final String name;
  final String filename;
  final int bytes;
  final String sha256;
  final String url;
}

const modelCatalog = [
  CatalogModel(
    'Qwen3 1.7B',
    'Qwen3-1.7B-Q4_K_M.gguf',
    1282439264,
    'd2387ca2dbfee2ffabce7120d3770dadca0b293052bc2f0e138fdc940d9bc7b5',
    'https://huggingface.co/ggml-org/Qwen3-1.7B-GGUF/resolve/daeb8e2d528a760970442092f6bf1e55c3b659eb/Qwen3-1.7B-Q4_K_M.gguf',
  ),
  CatalogModel(
    'Qwen3 30B-A3B',
    'Qwen3-30B-A3B-Q4_K_M.gguf',
    18556685824,
    '0d003f6662faee786ed5da3e31b29c978de5ae5d275c8794c606a7f3c01aa8f5',
    'https://huggingface.co/Qwen/Qwen3-30B-A3B-GGUF/resolve/e4d4bafdfb96a411a163846265362aceb0b9c63a/Qwen3-30B-A3B-Q4_K_M.gguf',
  ),
];

enum DownloadPhase { available, downloading, paused, verifying, ready, failed }

class ModelDownload {
  ModelDownload(this.model);
  final CatalogModel model;
  DownloadPhase phase = DownloadPhase.available;
  int received = 0;
  int bytesPerSecond = 0;
  String? error;
  String? path;
  HttpClient? _client;
  bool _pauseRequested = false;
}

class ModelLibrary extends ChangeNotifier {
  ModelLibrary({
    List<CatalogModel> catalog = modelCatalog,
    Directory? directory,
  }) : entries = catalog.map(ModelDownload.new).toList(),
       _configuredDirectory = directory;

  final List<ModelDownload> entries;
  final Directory? _configuredDirectory;
  late final Future<Directory> _directory = _getDirectory();
  bool _disposed = false;
  bool initialized = false;
  String? error;

  Future<Directory> _getDirectory() async {
    final path =
        _configuredDirectory ??
        Directory('${(await getApplicationSupportDirectory()).path}/models');
    return path.create(recursive: true);
  }

  File _file(Directory dir, ModelDownload entry, {String extension = ''}) =>
      File('${dir.path}/${entry.model.filename}$extension');

  Future<void> initialize() async {
    try {
      final directory = await _directory;
      for (final entry in entries) {
        final ready = _file(directory, entry);
        final part = _file(directory, entry, extension: '.partial');
        if (await ready.exists() && await ready.length() == entry.model.bytes) {
          entry.path = ready.path;
          entry.received = entry.model.bytes;
          entry.phase = DownloadPhase.ready;
        } else if (await part.exists()) {
          entry.received = min(await part.length(), entry.model.bytes);
          entry.phase = DownloadPhase.paused;
        }
      }
    } catch (problem) {
      error = problem.toString();
    } finally {
      initialized = true;
      _changed();
    }
  }

  Future<void> download(ModelDownload entry) async {
    if (!initialized ||
        _disposed ||
        entry._client != null ||
        entry.phase == DownloadPhase.ready ||
        entry.phase == DownloadPhase.verifying) {
      return;
    }
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15);
    entry._client = client;
    entry.phase = DownloadPhase.downloading;
    entry._pauseRequested = false;
    entry.error = null;
    entry.bytesPerSecond = 0;
    _changed();
    RandomAccessFile? lock;
    RandomAccessFile? output;
    try {
      final directory = await _directory;
      lock = await _file(
        directory,
        entry,
        extension: '.lock',
      ).open(mode: FileMode.append);
      await lock.lock(FileLock.exclusive);
      final ready = _file(directory, entry);
      if (await ready.exists() && await ready.length() == entry.model.bytes) {
        entry.path = ready.path;
        entry.received = entry.model.bytes;
        entry.phase = DownloadPhase.ready;
        return;
      }
      final partial = _file(directory, entry, extension: '.partial');
      var offset = await partial.exists() ? await partial.length() : 0;
      if (offset > entry.model.bytes) offset = 0;
      final free = freeDiskBytes(directory.path);
      if (free >= 0 && free < entry.model.bytes - offset) {
        throw const FileSystemException(
          'There is not enough space for this model.',
        );
      }
      if (offset < entry.model.bytes) {
        final request = await client.getUrl(Uri.parse(entry.model.url));
        request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
        if (offset > 0) {
          request.headers.set(HttpHeaders.rangeHeader, 'bytes=$offset-');
        }
        final response = await request.close().timeout(
          const Duration(seconds: 45),
        );
        if (response.statusCode == HttpStatus.ok) {
          offset = 0;
        } else if (response.statusCode == HttpStatus.partialContent) {
          final range = response.headers.value(HttpHeaders.contentRangeHeader);
          if (range !=
              'bytes $offset-${entry.model.bytes - 1}/${entry.model.bytes}') {
            throw const HttpException(
              'The server returned an unexpected byte range.',
            );
          }
        } else {
          throw HttpException(
            'Model download failed (HTTP ${response.statusCode}).',
          );
        }
        if (response.contentLength >= 0 &&
            response.contentLength != entry.model.bytes - offset) {
          throw const HttpException(
            'The server reported an unexpected file size.',
          );
        }
        output = await partial.open(
          mode: offset == 0 ? FileMode.write : FileMode.append,
        );
        entry.received = offset;
        final clock = Stopwatch()..start();
        var lastUpdate = 0;
        var lastBytes = offset;
        await for (final chunk in response.timeout(
          const Duration(seconds: 45),
        )) {
          if (entry.received + chunk.length > entry.model.bytes) {
            throw const HttpException(
              'The server sent more data than expected.',
            );
          }
          await output.writeFrom(chunk);
          entry.received += chunk.length;
          final now = clock.elapsedMilliseconds;
          if (now - lastUpdate >= 350) {
            entry.bytesPerSecond =
                (entry.received - lastBytes) * 1000 ~/ (now - lastUpdate);
            lastUpdate = now;
            lastBytes = entry.received;
            _changed();
          }
        }
        await output.close();
        output = null;
      }

      if (entry._pauseRequested) {
        entry.phase = DownloadPhase.paused;
        return;
      }
      if (!await partial.exists() ||
          await partial.length() != entry.model.bytes) {
        throw const HttpException(
          'The download ended early. Resume to finish.',
        );
      }
      entry.received = entry.model.bytes;
      entry.phase = DownloadPhase.verifying;
      entry.bytesPerSecond = 0;
      _changed();
      final digest = await _checksum(partial.path);
      if (digest != entry.model.sha256) {
        await partial.delete();
        entry.received = 0;
        throw const FormatException(
          'The checksum did not match. Download the model again.',
        );
      }
      await partial.rename(ready.path);
      entry.path = ready.path;
      entry.phase = DownloadPhase.ready;
    } catch (problem) {
      if (entry._pauseRequested) {
        entry.phase = DownloadPhase.paused;
      } else {
        entry.phase = DownloadPhase.failed;
        entry.error = problem.toString();
      }
    } finally {
      try {
        await output?.close();
      } finally {
        try {
          await lock?.close();
        } finally {
          client.close(force: true);
          entry._client = null;
          entry.bytesPerSecond = 0;
          _changed();
        }
      }
    }
  }

  void pause(ModelDownload entry) {
    if (entry.phase != DownloadPhase.downloading) return;
    entry._pauseRequested = true;
    entry._client?.close(force: true);
  }

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    for (final entry in entries) {
      pause(entry);
    }
    super.dispose();
  }
}

Future<String> _checksum(String path) => Isolate.run(
  () async => (await sha256.bind(File(path).openRead()).first).toString(),
);
