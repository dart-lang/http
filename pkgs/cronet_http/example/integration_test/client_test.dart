// Copyright (c) 2022, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

import 'dart:async';
import 'dart:io';

import 'package:cronet_http/cronet_http.dart';
import 'package:http/http.dart';
import 'package:http_client_conformance_tests/http_client_conformance_tests.dart';
import 'package:http_profile/http_profile.dart';
import 'package:integration_test/integration_test.dart';
import 'package:test/test.dart';

Future<void> testConformance() async {
  group('default cronet engine', () {
    group('profile enabled', () {
      final profile = HttpClientRequestProfile.profilingEnabled;
      HttpClientRequestProfile.profilingEnabled = true;
      try {
        testAll(
          CronetClient.defaultCronetEngine,
          canStreamRequestBody: false,
          canReceiveSetCookieHeaders: true,
          canSendCookieHeaders: true,
          correctCrossHostRedirect: true,
          supportsAbort: true,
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
          CronetClient.defaultCronetEngine,
          canStreamRequestBody: false,
          canReceiveSetCookieHeaders: true,
          canSendCookieHeaders: true,
          correctCrossHostRedirect: true,
          supportsAbort: true,
        );
      } finally {
        HttpClientRequestProfile.profilingEnabled = profile;
      }
    });
  });

  group('from cronet engine', () {
    testAll(
      () {
        final engine = CronetEngine.build(
          cacheMode: CacheMode.disabled,
          userAgent: 'Test Agent (Future)',
        );
        return CronetClient.fromCronetEngine(engine);
      },
      canStreamRequestBody: false,
      canReceiveSetCookieHeaders: true,
      canSendCookieHeaders: true,
      correctCrossHostRedirect: true,
      supportsAbort: true,
    );
  });

  testLeaks(CronetClient.defaultCronetEngine, supportsAbort: true);
}

Future<void> testCronetStreamedResponse() async {
  group('CronetStreamedResponse', () {
    late HttpServer server;
    late Uri serverUri;

    setUp(() async {
      server = (await HttpServer.bind('localhost', 0))
        ..listen((request) async {
          await request.drain<void>();
          request.response.headers.set('Content-Type', 'text/plain');
          request.response.headers.set(
            'Cache-Control',
            'public, max-age=30, immutable',
          );
          request.response.headers.set('etag', '12345');
          await request.response.close();
        });
      serverUri = Uri.http('localhost:${server.port}');
    });
    tearDown(() {
      server.close();
    });

    test('negotiatedProtocol', () async {
      final client = CronetClient.defaultCronetEngine();

      final response = await client.send(Request('GET', serverUri));
      await response.stream.drain<void>();

      expect(response.negotiatedProtocol, 'unknown');
    });

    test('receivedByteCount', () async {
      final client = CronetClient.defaultCronetEngine();

      final response = await client.send(Request('GET', serverUri));
      await response.stream.drain<void>();

      expect(response.receivedByteCount, greaterThan(0));
    });

    test('wasCached', () async {
      final engine = CronetEngine.build(
        cacheMode: CacheMode.memory,
        cacheMaxSize: 1024 * 1024,
      );
      final client = CronetClient.fromCronetEngine(engine);

      final response1 = await client.send(Request('GET', serverUri));
      await response1.stream.drain<void>();
      final response2 = await client.send(Request('GET', serverUri));
      await response2.stream.drain<void>();

      expect(response1.wasCached, isFalse);
      expect(response2.wasCached, isTrue);
    });
  });
}

Future<void> testCronetExceptions() async {
  test('NetworkClientException', () async {
    final server = (await ServerSocket.bind('localhost', 0))
      ..listen((socket) async {
        socket.write('Gibberish');
        await socket.close();
      });
    addTearDown(server.close);
    final client = CronetClient.defaultCronetEngine();
    expect(
      client.send(Request('GET', Uri.http('localhost:${server.port}'))),
      throwsA(
        isA<NetworkException>()
            .having(
              (e) => e.errorCode,
              'errorCode',
              11, // ERROR_OTHER
            )
            .having(
              (e) => e.cronetInternalErrorCode,
              'cronetInternalErrorCode',
              -370, // INVALID_HTTP_RESPONSE
            )
            .having(
              (e) => e.toString(),
              'toString',
              startsWith('NetworkClientException:'),
            ),
      ),
    );
  });

  test('QuicException', () async {
    final udpSocket = await RawDatagramSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    addTearDown(udpSocket.close);

    udpSocket.listen((event) {
      if (event == RawSocketEvent.read) {
        final datagram = udpSocket.receive();
        if (datagram != null) {
          udpSocket.send(
            [0x01, 0x02, 0x03, 0x04],
            datagram.address,
            datagram.port,
          );
        }
      }
    });

    final port = udpSocket.port;

    final engine = CronetEngine.build(
      enableQuic: true,
      quicHints: [('127.0.0.1', port, port)],
    );
    final client = CronetClient.fromCronetEngine(engine);

    expect(
      client.send(Request('GET', Uri.parse('https://127.0.0.1:$port'))),
      throwsA(
        isA<QuicException>()
            .having(
              (e) => e.errorCode,
              'errorCode',
              10, // ERROR_QUIC_PROTOCOL_FAILED
            )
            .having(
              (e) => e.quicDetailedErrorCode,
              'quicDetailedErrorCode',
              isNot(0),
            )
            .having(
              (e) => e.toString(),
              'toString',
              startsWith('QuicException:'),
            ),
      ),
    );
  });

  test('overflowing content-length header throws ClientException', () async {
    final server = (await HttpServer.bind('localhost', 0))
      ..listen((request) async {
        await request.drain<void>();
        final socket = await request.response.detachSocket(writeHeaders: false);
        socket.write(
          'HTTP/1.1 200 OK\r\n'
          'Content-Type: text/plain\r\n'
          'Content-Length: 99999999999999999999\r\n'
          'Connection: close\r\n\r\n',
        );
        await socket.close();
      });
    addTearDown(server.close);
    final client = CronetClient.defaultCronetEngine();
    addTearDown(client.close);

    await expectLater(
      client
          .send(Request('GET', Uri.http('localhost:${server.port}')))
          .timeout(const Duration(seconds: 5)),
      throwsA(
        isA<ClientException>().having(
          (e) => e.message,
          'message',
          'Invalid content-length header [99999999999999999999].',
        ),
      ),
    );
  });
}

Future<void> testCrossOriginRedirects() async {
  group('cross-origin redirects', () {
    test('strips proxy-authorization and cookie2 headers', () async {
      late Map<String, List<String>> sourceHeaders;
      late Map<String, List<String>> targetHeaders;
      final server2 = (await HttpServer.bind(InternetAddress.loopbackIPv4, 0))
        ..listen((request) async {
          await request.drain<void>();
          targetHeaders = {};
          request.headers.forEach((k, v) => targetHeaders[k] = v);
          await request.response.close();
        });
      addTearDown(server2.close);

      final server1 = (await HttpServer.bind(InternetAddress.loopbackIPv4, 0))
        ..listen((request) async {
          await request.drain<void>();
          sourceHeaders = {};
          request.headers.forEach((k, v) => sourceHeaders[k] = v);
          await request.response.redirect(
            Uri.http('127.0.0.1:${server2.port}', '/'),
          );
        });
      addTearDown(server1.close);

      final client = CronetClient.defaultCronetEngine();
      addTearDown(client.close);

      final request = Request('GET', Uri.http('localhost:${server1.port}', '/'))
        ..headers['hello'] = 'world'
        ..headers['proxy-authorization'] = 'secret'
        ..headers['cookie2'] = 'foo=bar';
      final response = await client.send(request);
      await response.stream.drain<void>();

      expect(response.statusCode, 200);
      expect(sourceHeaders, containsPair('hello', ['world']));
      expect(sourceHeaders, containsPair('proxy-authorization', ['secret']));
      expect(sourceHeaders, containsPair('cookie2', ['foo=bar']));
      expect(targetHeaders, containsPair('hello', ['world']));
      expect(targetHeaders, isNot(contains('proxy-authorization')));
      expect(targetHeaders, isNot(contains('cookie2')));
    });

    test(
      'same-origin POST 302 then cross-origin 307 drops body and auth',
      () async {
        late String step2Method;
        late String? step2Auth;
        late String targetMethod;
        late List<int> targetBody;
        late Map<String, List<String>> targetHeaders;

        final server2 = (await HttpServer.bind(InternetAddress.loopbackIPv4, 0))
          ..listen((request) async {
            targetMethod = request.method;
            targetBody = await request.expand((chunk) => chunk).toList();
            targetHeaders = {};
            request.headers.forEach((k, v) => targetHeaders[k] = v);
            await request.response.close();
          });
        addTearDown(server2.close);

        final server1 = (await HttpServer.bind(InternetAddress.loopbackIPv4, 0))
          ..listen((request) async {
            await request.drain<void>();
            if (request.uri.path == '/step1') {
              await request.response.redirect(Uri(path: '/step2'));
            } else {
              step2Method = request.method;
              step2Auth = request.headers.value('authorization');
              await request.response.redirect(
                Uri.http('127.0.0.1:${server2.port}', '/'),
                status: HttpStatus.temporaryRedirect,
              );
            }
          });
        addTearDown(server1.close);

        final client = CronetClient.defaultCronetEngine();
        addTearDown(client.close);

        final request =
            Request('POST', Uri.http('localhost:${server1.port}', '/step1'))
              ..body = 'Hello World!'
              ..headers['authorization'] = 'secret'
              ..headers['hello'] = 'world';
        final response = await client.send(request);
        await response.stream.drain<void>();

        expect(response.statusCode, 200);
        expect(step2Method, 'GET');
        expect(step2Auth, 'secret');
        expect(targetMethod, 'GET');
        expect(targetBody, isEmpty);
        expect(targetHeaders, containsPair('hello', ['world']));
        expect(targetHeaders, isNot(contains('authorization')));
        expect(targetHeaders, isNot(contains('content-type')));
        expect(targetHeaders, isNot(contains('content-length')));
      },
    );

    test('enforces maxRedirects across cross-origin redirect', () async {
      var doneCalled = false;
      late final HttpServer server1;
      final server2 = (await HttpServer.bind(InternetAddress.loopbackIPv4, 0))
        ..listen((request) async {
          await request.drain<void>();
          await request.response.redirect(
            Uri.http('localhost:${server1.port}', '/done'),
          );
        });
      addTearDown(server2.close);

      server1 = (await HttpServer.bind(InternetAddress.loopbackIPv4, 0))
        ..listen((request) async {
          await request.drain<void>();
          if (request.uri.path == '/done') {
            doneCalled = true;
            await request.response.close();
          } else {
            await request.response.redirect(
              Uri.http('127.0.0.1:${server2.port}', '/'),
            );
          }
        });
      addTearDown(server1.close);

      final client = CronetClient.defaultCronetEngine();
      addTearDown(client.close);

      final request = Request('GET', Uri.http('localhost:${server1.port}', '/'))
        ..followRedirects = true
        ..maxRedirects = 1
        ..headers['authorization'] = 'secret';

      await expectLater(
        client.send(request),
        throwsA(
          isA<ClientException>().having(
            (e) => e.message,
            'message',
            'Redirect limit exceeded',
          ),
        ),
      );
      expect(doneCalled, isFalse);
    });

    test('abort after cross-origin redirect', () async {
      final server2Received = Completer<void>();
      final releaseServer2 = Completer<void>();
      addTearDown(() {
        if (!releaseServer2.isCompleted) releaseServer2.complete();
      });

      final server2 = (await HttpServer.bind(InternetAddress.loopbackIPv4, 0))
        ..listen((request) async {
          await request.drain<void>();
          if (!server2Received.isCompleted) server2Received.complete();
          await releaseServer2.future;
          await request.response.close();
        });
      addTearDown(server2.close);

      final server1 = (await HttpServer.bind(InternetAddress.loopbackIPv4, 0))
        ..listen((request) async {
          await request.drain<void>();
          await request.response.redirect(
            Uri.http('127.0.0.1:${server2.port}', '/'),
          );
        });
      addTearDown(server1.close);

      final client = CronetClient.defaultCronetEngine();
      addTearDown(client.close);

      final abortCompleter = Completer<void>();
      final request = AbortableRequest(
        'GET',
        Uri.http('localhost:${server1.port}', '/'),
        abortTrigger: abortCompleter.future,
      )..headers['authorization'] = 'secret';

      final responseFuture = client.send(request);
      await server2Received.future;
      abortCompleter.complete();

      await expectLater(
        responseFuture,
        throwsA(isA<RequestAbortedException>()),
      );
    });

    test('abort before queued cross-origin redirect callback', () async {
      var server2Called = false;
      final server2 = (await HttpServer.bind(InternetAddress.loopbackIPv4, 0))
        ..listen((request) async {
          server2Called = true;
          await request.drain<void>();
          await request.response.close();
        });
      addTearDown(server2.close);

      final abortCompleter = Completer<void>();
      final sockets = <RawSocket>[];
      addTearDown(() => Future.wait(sockets.map((s) => s.close())));

      final server1 = await RawServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(server1.close);
      server1.listen((socket) {
        sockets.add(socket);
        final received = StringBuffer();
        var responded = false;
        socket.listen((event) {
          if (event == RawSocketEvent.read) {
            final data = socket.read();
            if (data == null || responded) return;
            received.write(String.fromCharCodes(data));
            if (!received.toString().contains('\r\n\r\n')) return;
            responded = true;
            final responseBytes =
                'HTTP/1.1 302 Found\r\n'
                        'Location: http://127.0.0.1:${server2.port}/\r\n'
                        'Content-Length: 0\r\n'
                        'Connection: close\r\n'
                        '\r\n'
                    .codeUnits;
            final written = socket.write(responseBytes);
            expect(written, responseBytes.length);
            socket.shutdown(SocketDirection.send);
            // Block the Dart isolate before yielding to the event loop so
            // Cronet queues `onRedirectReceived` before the abort microtask
            // runs.
            sleep(const Duration(milliseconds: 100));
            if (!abortCompleter.isCompleted) abortCompleter.complete();
          } else if (event == RawSocketEvent.readClosed) {
            unawaited(socket.close());
          }
        });
      });

      final client = CronetClient.defaultCronetEngine();
      addTearDown(client.close);

      final request = AbortableRequest(
        'GET',
        Uri.http('localhost:${server1.port}', '/'),
        abortTrigger: abortCompleter.future,
      )..headers['authorization'] = 'secret';

      await expectLater(
        client.send(request),
        throwsA(isA<RequestAbortedException>()),
      );
      expect(server2Called, isFalse);
    });
  });
}

void main() async {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  await testConformance();
  await testCronetStreamedResponse();
  await testCronetExceptions();
  await testCrossOriginRedirects();
}
