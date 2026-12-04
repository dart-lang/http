// Copyright (c) 2026, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

import 'dart:io';

import 'package:cupertino_http/cupertino_http.dart';
import 'package:test/test.dart';

import 'tls_helpers.dart';

void main() {
  group('redirect cookies', () {
    test('cross-scheme redirect drops user Cookie header', () async {
      final receivedHeaders = <Map<String, List<String>>>[];
      late final HttpServer httpServer;
      late final HttpServer httpsServer;

      Future<void> handleRequest(
        HttpRequest request,
        Uri redirectTarget,
      ) async {
        final headers = <String, List<String>>{};
        request.headers.forEach((name, values) => headers[name] = values);
        receivedHeaders.add(headers);
        if (request.uri.path == '/redirect') {
          await request.response.redirect(redirectTarget);
        } else {
          await request.response.close();
        }
      }

      httpServer = await HttpServer.bind('localhost', 0);
      addTearDown(() => httpServer.close(force: true));
      httpsServer = await startSecureServer(
        onRequest: (request) => handleRequest(
          request,
          Uri.http('localhost:${httpServer.port}', '/'),
        ),
      );
      addTearDown(() => httpsServer.close(force: true));
      httpServer.listen(
        (request) => handleRequest(
          request,
          Uri.https('localhost:${httpsServer.port}', '/'),
        ),
      );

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

      var response = await client.get(
        Uri.http('localhost:${httpServer.port}', '/redirect'),
        headers: {'Cookie': 'foo=bar'},
      );
      expect(response.statusCode, 200);
      expect(receivedHeaders, hasLength(2));
      expect(receivedHeaders[0]['cookie'], ['foo=bar']);
      expect(receivedHeaders[1], isNot(contains('cookie')));
    });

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
}
