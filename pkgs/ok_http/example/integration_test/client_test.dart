// Copyright (c) 2024, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

import 'dart:io';

import 'package:http/http.dart';
import 'package:http_client_conformance_tests/http_client_conformance_tests.dart';
import 'package:http_profile/http_profile.dart';
import 'package:integration_test/integration_test.dart';
import 'package:ok_http/ok_http.dart';
import 'package:test/test.dart';

void main() async {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  await testConformance();
  testRedirectBodyHeaders();
}

Future<void> testConformance() async {
  group('ok_http client', () {
    group('profile enabled', () {
      final profile = HttpClientRequestProfile.profilingEnabled;
      HttpClientRequestProfile.profilingEnabled = true;

      try {
        testAll(
          OkHttpClient.new,
          canStreamRequestBody: false,
          preservesMethodCase: true,
          supportsFoldedHeaders: false,
          canSendCookieHeaders: true,
          canReceiveSetCookieHeaders: true,
          correctCrossHostRedirect: true,
          correctlyHandlesNullHeaderValues: false,
        );
      } finally {
        HttpClientRequestProfile.profilingEnabled = profile;
      }
    });

    group('profile disabled', () {
      final profile = HttpClientRequestProfile.profilingEnabled;
      HttpClientRequestProfile.profilingEnabled = false;

      try {
        testAll(
          OkHttpClient.new,
          canStreamRequestBody: false,
          preservesMethodCase: true,
          supportsFoldedHeaders: false,
          canSendCookieHeaders: true,
          canReceiveSetCookieHeaders: true,
          correctCrossHostRedirect: true,
          correctlyHandlesNullHeaderValues: false,
        );
      } finally {
        HttpClientRequestProfile.profilingEnabled = profile;
      }
    });

    // TODO(https://github.com/dart-lang/http/issues/2130): Enable the leak
    // tests.
    // testLeaks(OkHttpClient.new);
  });
}

void testRedirectBodyHeaders() {
  test('POST to GET redirect strips body headers', () async {
    final receivedHeaders = <Map<String, List<String>>>[];
    final server = (await HttpServer.bind('localhost', 0))
      ..listen((request) async {
        await request.drain<void>();
        final headers = <String, List<String>>{};
        request.headers.forEach((name, values) => headers[name] = values);
        receivedHeaders.add(headers);
        if (request.uri.path == '/redirect') {
          await request.response.redirect(Uri.parse('/target'));
        } else {
          await request.response.close();
        }
      });
    addTearDown(server.close);

    final client = OkHttpClient();
    addTearDown(client.close);

    final request = Request(
      'POST',
      Uri.http('localhost:${server.port}', '/redirect'),
    )
      ..body = 'Hello World!'
      ..headers.addAll({
        'content-type': 'text/plain',
        'content-encoding': 'identity',
        'content-language': 'en',
        'content-location': '/resource',
        'hello': 'world',
      });

    final response = await client.send(request);
    await response.stream.drain<void>();
    expect(response.statusCode, 200);
    expect(receivedHeaders, hasLength(2));

    expect(receivedHeaders[0], containsPair('content-type', ['text/plain']));
    expect(receivedHeaders[0], containsPair('content-encoding', ['identity']));
    expect(receivedHeaders[0], containsPair('content-language', ['en']));
    expect(receivedHeaders[0], containsPair('content-location', ['/resource']));
    expect(receivedHeaders[0], contains('content-length'));
    expect(receivedHeaders[0], containsPair('hello', ['world']));

    expect(receivedHeaders[1], isNot(contains('content-type')));
    expect(receivedHeaders[1], isNot(contains('content-encoding')));
    expect(receivedHeaders[1], isNot(contains('content-language')));
    expect(receivedHeaders[1], isNot(contains('content-location')));
    expect(receivedHeaders[1], isNot(contains('content-length')));
    expect(receivedHeaders[1], containsPair('hello', ['world']));
  });
}
