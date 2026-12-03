// Copyright (c) 2022, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

import 'dart:io';
import 'dart:typed_data';

import 'package:cronet_http/cronet_http.dart';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart';
import 'package:integration_test/integration_test.dart';
import 'package:test/test.dart';

void testCache() {
  group('cache', () {
    late HttpServer server;
    var numRequests = 0;

    setUp(() async {
      numRequests = 0;
      server = (await HttpServer.bind('localhost', 0))
        ..listen((request) async {
          await request.drain<void>();
          ++numRequests;
          request.response.headers.set('Content-Type', 'text/plain');
          request.response.headers.set(
            'Cache-Control',
            'public, max-age=30, immutable',
          );
          request.response.headers.set('etag', '12345');
          await request.response.close();
        });
    });
    tearDown(() {
      server.close();
    });

    test('disabled', () async {
      final engine = CronetEngine.build(cacheMode: CacheMode.disabled);
      final client = CronetClient.fromCronetEngine(engine);
      await client.get(Uri.parse('http://localhost:${server.port}'));
      await client.get(Uri.parse('http://localhost:${server.port}'));
      expect(numRequests, 2);
    });

    test('memory', () async {
      final engine = CronetEngine.build(
        cacheMode: CacheMode.memory,
        cacheMaxSize: 1024 * 1024,
      );
      final client = CronetClient.fromCronetEngine(engine);
      await client.get(Uri.parse('http://localhost:${server.port}'));
      await client.get(Uri.parse('http://localhost:${server.port}'));
      expect(numRequests, 1);
    });

    test('disk', () async {
      final engine = CronetEngine.build(
        cacheMode: CacheMode.disk,
        cacheMaxSize: 1024 * 1024,
        storagePath: (await Directory.systemTemp.createTemp()).absolute.path,
      );
      final client = CronetClient.fromCronetEngine(engine);
      await client.get(Uri.parse('http://localhost:${server.port}'));
      await client.get(Uri.parse('http://localhost:${server.port}'));
      expect(numRequests, 1);
    });

    test('diskNoHttp', () async {
      final engine = CronetEngine.build(
        cacheMode: CacheMode.diskNoHttp,
        cacheMaxSize: 1024 * 1024,
        storagePath: (await Directory.systemTemp.createTemp()).absolute.path,
      );

      final client = CronetClient.fromCronetEngine(engine);
      await client.get(Uri.parse('http://localhost:${server.port}'));
      await client.get(Uri.parse('http://localhost:${server.port}'));
      expect(numRequests, 2);
    });
  });
}

void testInvalidConfigurations() {
  group('invalidConfigurations', () {
    test('no storagePath', () async {
      expect(
        () async => CronetEngine.build(
          cacheMode: CacheMode.disk,
          cacheMaxSize: 1024 * 1024,
        ),
        throwsArgumentError,
      );
    });

    test('non-existing storagePath', () async {
      expect(
        () async => CronetEngine.build(
          cacheMode: CacheMode.disk,
          cacheMaxSize: 1024 * 1024,
          storagePath: '/a/b/c/d',
        ),
        throwsArgumentError,
      );
    });
  });
}

void testUserAgent() {
  group('userAgent', () {
    late HttpServer server;
    late HttpHeaders requestHeaders;

    setUp(() async {
      server = (await HttpServer.bind('localhost', 0))
        ..listen((request) async {
          await request.drain<void>();
          requestHeaders = request.headers;
          request.response.headers.set('Content-Type', 'text/plain');
          request.response.write('Hello World');
          await request.response.close();
        });
    });
    tearDown(() {
      server.close();
    });

    test('userAgent', () async {
      final engine = CronetEngine.build(userAgent: 'fake-agent');
      await CronetClient.fromCronetEngine(
        engine,
      ).get(Uri.parse('http://localhost:${server.port}'));
      expect(requestHeaders['user-agent'], ['fake-agent']);
    });
  });
}

void testQuicHints() {
  group('quicHints', () {
    test('quic hints', () async {
      final engine = CronetEngine.build(
        cacheMode: CacheMode.diskNoHttp,
        enableQuic: true,
        enableHttp2: false,
        quicHints: [('www.google.com', 443, 443)],
      );
      final response = await CronetClient.fromCronetEngine(
        engine,
      ).send(Request('GET', Uri.parse('https://www.google.com/')));
      expect(response.negotiatedProtocol, 'h3');
    }, skip: 'requires internet access');

    test('no quic hints', () async {
      final engine = CronetEngine.build(
        cacheMode: CacheMode.diskNoHttp,
        enableQuic: true,
        enableHttp2: false,
      );
      final response = await CronetClient.fromCronetEngine(
        engine,
      ).send(Request('GET', Uri.parse('https://www.google.com/')));
      expect(response.negotiatedProtocol, 'http1.1');
    }, skip: 'requires internet access');
  });
}

void testDnsOptions() {
  group('dnsOptions', () {
    late HttpServer server;

    setUp(() async {
      server = (await HttpServer.bind('localhost', 0))
        ..listen((request) async {
          await request.drain<void>();
          request.response.headers.set('Content-Type', 'text/plain');
          await request.response.close();
        });
    });
    tearDown(() {
      server.close();
    });

    test('system resolver', () async {
      final engine = CronetEngine.build(useBuiltInDnsResolver: false);
      final client = CronetClient.fromCronetEngine(engine, closeEngine: true);
      final response = await client.get(
        Uri.parse('http://localhost:${server.port}'),
      );
      expect(response.statusCode, 200);
      client.close();
    });

    test('persistent host cache', () async {
      final engine = CronetEngine.build(
        cacheMode: CacheMode.disk,
        cacheMaxSize: 1024 * 1024,
        storagePath: (await Directory.systemTemp.createTemp()).absolute.path,
        enableStaleDns: true,
        persistHostCache: true,
        persistHostCachePeriod: const Duration(seconds: 1),
      );
      final client = CronetClient.fromCronetEngine(engine, closeEngine: true);
      final response = await client.get(
        Uri.parse('http://localhost:${server.port}'),
      );
      expect(response.statusCode, 200);
      client.close();
    });
  });
}

/// Returns the length of the DER header and the length of the content of the
/// element at [offset].
(int, int) _derElement(Uint8List der, int offset) {
  final first = der[offset + 1];
  if (first < 0x80) return (2, first);
  final lengthBytes = first & 0x7f;
  var length = 0;
  for (var i = 0; i < lengthBytes; ++i) {
    length = (length << 8) | der[offset + 2 + i];
  }
  return (2 + lengthBytes, length);
}

/// Returns the SHA-256 hash of the Subject Public Key Info of the leaf
/// certificate that [host] presents.
Future<Uint8List> _spkiSha256(String host) async {
  final socket = await SecureSocket.connect(host, 443);
  final Uint8List der;
  try {
    final certificate = socket.peerCertificate;
    if (certificate == null) {
      throw StateError('No peer certificate found for $host');
    }
    der = certificate.der;
  } finally {
    await socket.close();
  }

  // Certificate ::= SEQUENCE { tbsCertificate SEQUENCE { [0] version,
  //   serialNumber, signature, issuer, validity, subject,
  //   subjectPublicKeyInfo, ... } ... }
  var offset = _derElement(der, 0).$1; // Into the certificate.
  offset += _derElement(der, offset).$1; // Into tbsCertificate.
  if (der[offset] == 0xa0) {
    final (header, length) = _derElement(der, offset);
    offset += header + length; // Skip the version.
  }
  for (var i = 0; i < 5; ++i) {
    final (header, length) = _derElement(der, offset);
    offset += header + length; // Skip serialNumber to subject.
  }
  final (header, length) = _derElement(der, offset);
  final spki = der.sublist(offset, offset + header + length);
  return Uint8List.fromList(sha256.convert(spki).bytes);
}

void testPublicKeyPins() {
  group('publicKeyPins', () {
    final wrongPin = Uint8List(32);
    final expirationDate = DateTime.now().add(const Duration(days: 1));

    test('pin of the wrong length', () {
      expect(
        () => CronetEngine.build(
          publicKeyPins: [
            PublicKeyPins(
              host: 'example.com',
              pinsSha256: [Uint8List(31)],
              expirationDate: expirationDate,
            ),
          ],
        ),
        throwsArgumentError,
      );
    });

    test('pins for another host', () async {
      final server = (await HttpServer.bind('localhost', 0))
        ..listen((request) async {
          await request.drain<void>();
          await request.response.close();
        });
      addTearDown(server.close);

      final engine = CronetEngine.build(
        enablePublicKeyPinningBypassForLocalTrustAnchors: false,
        publicKeyPins: [
          PublicKeyPins(
            host: 'example.com',
            pinsSha256: [wrongPin],
            includeSubdomains: true,
            expirationDate: expirationDate,
          ),
        ],
      );
      final client = CronetClient.fromCronetEngine(engine, closeEngine: true);
      addTearDown(client.close);
      final response = await client.get(
        Uri.parse('http://localhost:${server.port}'),
      );
      expect(response.statusCode, 200);
    });

    test('wrong pin', () async {
      final engine = CronetEngine.build(
        enablePublicKeyPinningBypassForLocalTrustAnchors: false,
        publicKeyPins: [
          PublicKeyPins(
            host: 'example.com',
            pinsSha256: [wrongPin],
            expirationDate: expirationDate,
          ),
        ],
      );
      final client = CronetClient.fromCronetEngine(engine, closeEngine: true);
      addTearDown(client.close);
      await expectLater(
        client.get(Uri.https('example.com')),
        throwsA(isA<ClientException>()),
      );
    }, skip: 'requires internet access');

    test('right pin among wrong ones', () async {
      final engine = CronetEngine.build(
        enablePublicKeyPinningBypassForLocalTrustAnchors: false,
        publicKeyPins: [
          PublicKeyPins(
            host: 'example.com',
            pinsSha256: [wrongPin, await _spkiSha256('example.com')],
            expirationDate: expirationDate,
          ),
        ],
      );
      final client = CronetClient.fromCronetEngine(engine, closeEngine: true);
      addTearDown(client.close);
      final response = await client.get(Uri.https('example.com'));
      expect(response.statusCode, 200);
    }, skip: 'requires internet access');
  });
}

void testNetLog() {
  group('net log', () {
    late HttpServer server;

    setUp(() async {
      server = (await HttpServer.bind('localhost', 0))
        ..listen((request) async {
          await request.drain<void>();
          request.response.statusCode = 200;
          await request.response.close();
        });
    });

    tearDown(() {
      server.close();
    });

    test('startNetLogToFile and stopNetLog', () async {
      final engine = CronetEngine.build();
      final client = CronetClient.fromCronetEngine(engine, closeEngine: true);
      addTearDown(client.close);
      final tempDir = await Directory.systemTemp.createTemp('cronet_net_log');
      final logFile = File('${tempDir.path}/netlog.json');

      engine.startNetLogToFile(logFile.path, true);
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      await client.get(Uri.parse('http://localhost:${server.port}'));
      engine.stopNetLog();

      expect(await logFile.exists(), isTrue);
      final content = await logFile.readAsString();
      expect(content, isNotEmpty);
      expect(content.trim(), startsWith('{'));
    });
  });
}

void testEngineClose() {
  group('engine close', () {
    test('multiple close', () {
      CronetEngine.build()
        ..close()
        ..close();
    });

    test('request after close', () async {
      final closedEngine = CronetEngine.build()..close();
      final client = CronetClient.fromCronetEngine(closedEngine);
      await expectLater(
        () => client.get(Uri.https('example.com', '/')),
        throwsA(isA<ClientException>()),
      );
    });

    test('engine owned close', () {
      final engine = CronetEngine.build();
      CronetClient.fromCronetEngine(engine, closeEngine: true).close();
    });

    test('engine not owned close', () {
      final engine = CronetEngine.build();
      CronetClient.fromCronetEngine(engine, closeEngine: false).close();
      engine.close();
    });
  });
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testCache();
  testInvalidConfigurations();
  testUserAgent();
  testQuicHints();
  testDnsOptions();
  testPublicKeyPins();
  testNetLog();
  testEngineClose();
}
