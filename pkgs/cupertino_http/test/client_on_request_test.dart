// Copyright (c) 2026, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

import 'dart:io';

import 'package:cupertino_http/cupertino_http.dart';
import 'package:http/http.dart';
import 'package:test/test.dart';

void main() {
  group('onRequest', () {
    late HttpServer server;
    late Uri uri;

    setUp(() async {
      server = await HttpServer.bind('localhost', 0)
        ..listen((request) async {
          request.response.write(request.headers.value('x-on-request') ?? '');
          await request.response.close();
        });
      uri = Uri.http('localhost:${server.port}', '/');
    });
    tearDown(() => server.close(force: true));

    CupertinoClient createClient(
      void Function(BaseRequest request, MutableURLRequest urlRequest)?
      onRequest,
    ) {
      final client = CupertinoClient.fromSessionConfiguration(
        URLSessionConfiguration.ephemeralSessionConfiguration(),
        onRequest: onRequest,
      );
      addTearDown(client.close);
      return client;
    }

    test('not set', () async {
      final response = await createClient(null).get(uri);
      expect(response.statusCode, 200);
    });

    test('called once per request with the request', () async {
      final requests = <BaseRequest>[];
      final urlRequests = <MutableURLRequest>[];
      final client = createClient((request, urlRequest) {
        requests.add(request);
        urlRequests.add(urlRequest);
      });

      final request = Request('GET', uri);
      final response = await Response.fromStream(await client.send(request));

      expect(response.statusCode, 200);
      expect(requests, [same(request)]);
      expect(urlRequests.single.url, uri);
      expect(urlRequests.single.httpMethod, 'GET');
    });

    test('changes made to the URL request are sent', () async {
      final client = createClient((request, urlRequest) {
        urlRequest.setValueForHttpHeaderField('x-on-request', 'hello');
      });

      final response = await client.get(uri);

      expect(response.body, 'hello');
    });

    test('can set assumesHTTP3Capable', () async {
      final client = createClient((request, urlRequest) {
        urlRequest.assumesHTTP3Capable = true;
        expect(urlRequest.assumesHTTP3Capable, isTrue);
      });

      final response = await client.get(uri);

      expect(response.statusCode, 200);
    });

    test('works together with onChallenge and onMetrics', () async {
      final calls = <String>[];
      final client = CupertinoClient.fromSessionConfiguration(
        URLSessionConfiguration.ephemeralSessionConfiguration(),
        onChallenge: (session, task, challenge) {
          calls.add('challenge');
          return (
            NSURLSessionAuthChallengeDisposition
                .NSURLSessionAuthChallengePerformDefaultHandling,
            null,
          );
        },
        onMetrics: (request, task, metrics) => calls.add('metrics'),
        onRequest: (request, urlRequest) => calls.add('request'),
      );
      addTearDown(client.close);

      final response = await client.get(uri);

      expect(response.statusCode, 200);
      expect(calls, ['request', 'metrics']);
    });

    test('a throwing callback fails the request', () async {
      final client = createClient((request, urlRequest) {
        throw StateError('no');
      });

      await expectLater(client.get(uri), throwsStateError);
    });
  });
}
