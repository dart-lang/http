// Copyright (c) 2026, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

import 'dart:io';

import 'package:cupertino_http/cupertino_http.dart';
import 'package:test/test.dart';

import 'tls_helpers.dart';

Map<String, List<String>> _requestHeaders(HttpRequest request) {
  final headers = <String, List<String>>{};
  request.headers.forEach((name, values) => headers[name] = values);
  return headers;
}

void main() {
  group('redirect cookies', () {
    test('cross-scheme redirect drops user Cookie header', () async {
      final receivedHeaders = <Map<String, List<String>>>[];

      final httpsServer = await startSecureServer(
        onRequest: (request) async {
          receivedHeaders.add(_requestHeaders(request));
          await request.response.close();
        },
      );
      addTearDown(() => httpsServer.close(force: true));

      final httpServer = await HttpServer.bind('localhost', 0)
        ..listen((request) async {
          receivedHeaders.add(_requestHeaders(request));
          await request.response.redirect(
            Uri.https('localhost:${httpsServer.port}', '/'),
          );
        });
      addTearDown(() => httpServer.close(force: true));

      final client = CupertinoClient.fromSessionConfiguration(
        // `ephemeralSessionConfiguration` does not share cookies with other
        // sessions.
        URLSessionConfiguration.ephemeralSessionConfiguration(),
        onChallenge: (session, task, challenge) => (
          NSURLSessionAuthChallengeDisposition
              .NSURLSessionAuthChallengeUseCredential,
          URLCredential.forTrust(challenge.protectionSpace.serverTrust!),
        ),
      );
      addTearDown(client.close);

      final response = await client.get(
        Uri.http('localhost:${httpServer.port}', '/redirect'),
        headers: {'Cookie': 'foo=bar'},
      );
      expect(response.statusCode, 200);
      expect(receivedHeaders, hasLength(2));
      expect(receivedHeaders[0]['cookie'], ['foo=bar']);
      expect(receivedHeaders[1], isNot(contains('cookie')));
    });

    test(
      'cross-port redirect drops user Cookie but preserves stored cookies',
      () async {
        final receivedHeaders = <Map<String, List<String>>>[];

        final server2 = await HttpServer.bind(InternetAddress.loopbackIPv4, 0)
          ..listen((request) async {
            receivedHeaders.add(_requestHeaders(request));
            await request.response.close();
          });
        addTearDown(() => server2.close(force: true));

        final server1 = await HttpServer.bind(InternetAddress.loopbackIPv4, 0)
          ..listen((request) async {
            if (request.uri.path == '/set-cookie') {
              request.response.headers.add('set-cookie', 'stored=localhost');
              await request.response.close();
            } else {
              receivedHeaders.add(_requestHeaders(request));
              await request.response.redirect(
                Uri.http('localhost:${server2.port}', '/'),
              );
            }
          });
        addTearDown(() => server1.close(force: true));

        final client = CupertinoClient.fromSessionConfiguration(
          URLSessionConfiguration.ephemeralSessionConfiguration(),
        );
        addTearDown(client.close);

        // Populate a stored cookie for localhost in the session cookie jar.
        await client.get(Uri.http('localhost:${server1.port}', '/set-cookie'));

        final response = await client.get(
          Uri.http('localhost:${server1.port}', '/redirect'),
          headers: {'Cookie': 'user=secret', 'Cookie2': r'$Version="1"'},
        );
        expect(response.statusCode, 200);
        expect(receivedHeaders, hasLength(2));
        expect(receivedHeaders[0]['cookie'], ['user=secret']);
        expect(receivedHeaders[0]['cookie2'], [r'$Version="1"']);
        // User cookies dropped on cross-port hop; stored cookie for localhost
        // is still attached by NSURLSession (RFC 6265, 8.5).
        expect(receivedHeaders[1]['cookie'], ['stored=localhost']);
        expect(receivedHeaders[1], isNot(contains('cookie2')));
      },
    );

    test(
      'cross-host redirect drops user Cookie but preserves stored cookies',
      () async {
        final receivedCookies = <List<String>?>[];
        late final HttpServer server;
        server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0)
          ..listen((request) async {
            switch (request.uri.path) {
              case '/set-loopback-cookie':
                request.response.headers.add('set-cookie', 'stored=loopback');
                await request.response.close();
              case '/ping':
                receivedCookies.add(request.headers['cookie']);
                request.response.headers.add('set-cookie', 'stored=localhost');
                await request.response.redirect(
                  Uri.http('127.0.0.1:${server.port}', '/pong'),
                );
              case '/pong':
                receivedCookies.add(request.headers['cookie']);
                await request.response.redirect(
                  Uri.http('localhost:${server.port}', '/'),
                );
              default:
                receivedCookies.add(request.headers['cookie']);
                await request.response.close();
            }
          });
        addTearDown(() => server.close(force: true));

        final client = CupertinoClient.fromSessionConfiguration(
          // `ephemeralSessionConfiguration` does not share cookies with other
          // sessions.
          URLSessionConfiguration.ephemeralSessionConfiguration(),
        );
        addTearDown(client.close);

        // Populate a stored cookie for 127.0.0.1 in the session cookie jar.
        await client.get(
          Uri.http('127.0.0.1:${server.port}', '/set-loopback-cookie'),
        );

        // Redirect localhost -> 127.0.0.1 -> localhost with a user Cookie.
        final response = await client.get(
          Uri.http('localhost:${server.port}', '/ping'),
          headers: {'Cookie': 'user=secret'},
        );
        expect(response.statusCode, 200);
        expect(receivedCookies, hasLength(3));
        expect(receivedCookies[0], ['user=secret']);
        // User cookie dropped on cross-host hop; stored cookie for 127.0.0.1
        // is still attached by NSURLSession.
        expect(receivedCookies[1], ['stored=loopback']);
        // Returning to localhost sends its stored cookie, not the dropped user
        // cookie or 127.0.0.1's cookie.
        expect(receivedCookies[2], ['stored=localhost']);
      },
    );
  });

  group('redirect host header', () {
    test('cross-scheme redirect updates explicit Host header', () async {
      final receivedHeaders = <Map<String, List<String>>>[];

      final httpSecureServer = await startSecureServer(
        onRequest: (request) async {
          receivedHeaders.add(_requestHeaders(request));
          await request.response.close();
        },
      );
      addTearDown(() => httpSecureServer.close(force: true));

      final httpServer = await HttpServer.bind('localhost', 0)
        ..listen((request) async {
          receivedHeaders.add(_requestHeaders(request));
          await request.response.redirect(
            Uri.https('localhost:${httpSecureServer.port}', '/'),
          );
        });
      addTearDown(() => httpServer.close(force: true));

      final client = CupertinoClient.fromSessionConfiguration(
        URLSessionConfiguration.ephemeralSessionConfiguration(),
        onChallenge: (session, task, challenge) => (
          NSURLSessionAuthChallengeDisposition
              .NSURLSessionAuthChallengeUseCredential,
          URLCredential.forTrust(challenge.protectionSpace.serverTrust!),
        ),
      );
      addTearDown(client.close);

      final response = await client.get(
        Uri.http('localhost:${httpServer.port}', '/redirect'),
        headers: {'Host': 'localhost:${httpServer.port}'},
      );
      expect(response.statusCode, 200);
      expect(receivedHeaders, hasLength(2));
      expect(receivedHeaders[0]['host'], ['localhost:${httpServer.port}']);
      expect(receivedHeaders[1]['host'], [
        'localhost:${httpSecureServer.port}',
      ]);
    });

    test('same-origin redirect preserves explicit Host header', () async {
      final receivedHeaders = <Map<String, List<String>>>[];

      late final HttpServer server;
      server = await HttpServer.bind('localhost', 0)
        ..listen((request) async {
          receivedHeaders.add(_requestHeaders(request));
          if (request.uri.path == '/redirect') {
            await request.response.redirect(
              Uri.http('localhost:${server.port}', '/target'),
            );
          } else {
            await request.response.close();
          }
        });
      addTearDown(() => server.close(force: true));

      final client = CupertinoClient.fromSessionConfiguration(
        URLSessionConfiguration.ephemeralSessionConfiguration(),
      );
      addTearDown(client.close);

      final response = await client.get(
        Uri.http('localhost:${server.port}', '/redirect'),
        headers: {'Host': 'virtual.example.com'},
      );
      expect(response.statusCode, 200);
      expect(receivedHeaders, hasLength(2));
      expect(receivedHeaders[0]['host'], ['virtual.example.com']);
      expect(receivedHeaders[1]['host'], ['virtual.example.com']);
    });
  });
}
