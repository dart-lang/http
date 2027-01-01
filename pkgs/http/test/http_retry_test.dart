// Copyright (c) 2017, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:http/http.dart';
import 'package:http/retry.dart';
import 'package:http/testing.dart';
import 'package:test/test.dart';

void main() {
  group("doesn't retry when", () {
    test('a request has a non-503 error code', () async {
      final client = RetryClient(
          MockClient(expectAsync1((_) async => Response('', 502), count: 1)));
      final response = await client.get(Uri.http('example.org', ''));
      expect(response.statusCode, equals(502));
    });

    test("a request doesn't match when()", () async {
      final client = RetryClient(
          MockClient(expectAsync1((_) async => Response('', 503), count: 1)),
          when: (_) => false);
      final response = await client.get(Uri.http('example.org', ''));
      expect(response.statusCode, equals(503));
    });

    test('retries is 0', () async {
      final client = RetryClient(
          MockClient(expectAsync1((_) async => Response('', 503), count: 1)),
          retries: 0);
      final response = await client.get(Uri.http('example.org', ''));
      expect(response.statusCode, equals(503));
    });
  });

  test('retries on a 503 by default', () async {
    var count = 0;
    final client = RetryClient(
        MockClient(expectAsync1((request) async {
          count++;
          return count < 2 ? Response('', 503) : Response('', 200);
        }, count: 2)),
        delay: (_) => Duration.zero);

    final response = await client.get(Uri.http('example.org', ''));
    expect(response.statusCode, equals(200));
  });

  test('retries on any request where when() returns true', () async {
    var count = 0;
    final client = RetryClient(
        MockClient(expectAsync1((request) async {
          count++;
          return Response('', 503,
              headers: {'retry': count < 2 ? 'true' : 'false'});
        }, count: 2)),
        when: (response) => response.headers['retry'] == 'true',
        delay: (_) => Duration.zero);

    final response = await client.get(Uri.http('example.org', ''));
    expect(response.headers, containsPair('retry', 'false'));
    expect(response.statusCode, equals(503));
  });

  test('retries when when() reads the response stream', () async {
    var count = 0;
    final client = RetryClient(
        MockClient(expectAsync1((request) async {
          count++;
          return count < 2 ? Response('retry', 503) : Response('', 200);
        }, count: 2)),
        when: (response) async =>
            response.statusCode == 503 &&
            await (response as StreamedResponse).stream.bytesToString() ==
                'retry',
        delay: (_) => Duration.zero);

    final response = await client.get(Uri.http('example.org', ''));
    expect(response.statusCode, equals(200));
  });

  test('retries on any request where whenError() returns true', () async {
    var count = 0;
    final client = RetryClient(
        MockClient(expectAsync1((request) async {
          count++;
          if (count < 2) throw StateError('oh no');
          return Response('', 200);
        }, count: 2)),
        whenError: (error, _) =>
            error is StateError && error.message == 'oh no',
        delay: (_) => Duration.zero);

    final response = await client.get(Uri.http('example.org', ''));
    expect(response.statusCode, equals(200));
  });

  test("doesn't retry a request where whenError() returns false", () async {
    final client = RetryClient(
        MockClient(expectAsync1((request) async => throw StateError('oh no'))),
        whenError: (error, _) => error == 'oh yeah',
        delay: (_) => Duration.zero);

    expect(client.get(Uri.http('example.org', '')),
        throwsA(isStateError.having((e) => e.message, 'message', 'oh no')));
  });

  test('retries three times by default', () async {
    final client = RetryClient(
        MockClient(expectAsync1((_) async => Response('', 503), count: 4)),
        delay: (_) => Duration.zero);
    final response = await client.get(Uri.http('example.org', ''));
    expect(response.statusCode, equals(503));
  });

  test('retries the given number of times', () async {
    final client = RetryClient(
        MockClient(expectAsync1((_) async => Response('', 503), count: 13)),
        retries: 12,
        delay: (_) => Duration.zero);
    final response = await client.get(Uri.http('example.org', ''));
    expect(response.statusCode, equals(503));
  });

  test('waits 1.5x as long each time by default', () {
    FakeAsync().run((fake) {
      var count = 0;
      final client = RetryClient(MockClient(expectAsync1((_) async {
        count++;
        if (count == 1) {
          expect(fake.elapsed, equals(Duration.zero));
        } else if (count == 2) {
          expect(fake.elapsed, equals(const Duration(milliseconds: 500)));
        } else if (count == 3) {
          expect(fake.elapsed, equals(const Duration(milliseconds: 1250)));
        } else if (count == 4) {
          expect(fake.elapsed, equals(const Duration(milliseconds: 2375)));
        }

        return Response('', 503);
      }, count: 4)));

      expect(client.get(Uri.http('example.org', '')), completes);
      fake.elapse(const Duration(minutes: 10));
    });
  });

  test('waits according to the delay parameter', () {
    FakeAsync().run((fake) {
      var count = 0;
      final client = RetryClient(
          MockClient(expectAsync1((_) async {
            count++;
            if (count == 1) {
              expect(fake.elapsed, equals(Duration.zero));
            } else if (count == 2) {
              expect(fake.elapsed, equals(Duration.zero));
            } else if (count == 3) {
              expect(fake.elapsed, equals(const Duration(seconds: 1)));
            } else if (count == 4) {
              expect(fake.elapsed, equals(const Duration(seconds: 3)));
            }

            return Response('', 503);
          }, count: 4)),
          delay: (requestCount) => Duration(seconds: requestCount));

      expect(client.get(Uri.http('example.org', '')), completes);
      fake.elapse(const Duration(minutes: 10));
    });
  });

  test('waits according to the delay list', () {
    FakeAsync().run((fake) {
      var count = 0;
      final client = RetryClient.withDelays(
          MockClient(expectAsync1((_) async {
            count++;
            if (count == 1) {
              expect(fake.elapsed, equals(Duration.zero));
            } else if (count == 2) {
              expect(fake.elapsed, equals(const Duration(seconds: 1)));
            } else if (count == 3) {
              expect(fake.elapsed, equals(const Duration(seconds: 61)));
            } else if (count == 4) {
              expect(fake.elapsed, equals(const Duration(seconds: 73)));
            }

            return Response('', 503);
          }, count: 4)),
          const [
            Duration(seconds: 1),
            Duration(minutes: 1),
            Duration(seconds: 12)
          ]);

      expect(client.get(Uri.http('example.org', '')), completes);
      fake.elapse(const Duration(minutes: 10));
    });
  });

  test('calls onRetry for each retry', () async {
    var count = 0;
    final client = RetryClient(
        MockClient(expectAsync1((_) async => Response('', 503), count: 3)),
        retries: 2,
        delay: (_) => Duration.zero,
        onRetry: expectAsync3((request, response, retryCount) {
          expect(request.url, equals(Uri.http('example.org', '')));
          expect(response?.statusCode, equals(503));
          expect(retryCount, equals(count));
          count++;
        }, count: 2));
    final response = await client.get(Uri.http('example.org', ''));
    expect(response.statusCode, equals(503));
  });

  test('copies all request attributes for each attempt', () async {
    final client = RetryClient.withDelays(
        MockClient(expectAsync1((request) async {
          expect(request.contentLength, equals(5));
          expect(request.followRedirects, isFalse);
          expect(request.headers, containsPair('foo', 'bar'));
          expect(request.maxRedirects, equals(12));
          expect(request.method, equals('POST'));
          expect(request.persistentConnection, isFalse);
          expect(request.url, equals(Uri.http('example.org', '')));
          expect(request.body, equals('hello'));
          return Response('', 503);
        }, count: 2)),
        [Duration.zero]);

    final request = Request('POST', Uri.http('example.org', ''))
      ..body = 'hello'
      ..followRedirects = false
      ..headers['foo'] = 'bar'
      ..maxRedirects = 12
      ..persistentConnection = false;

    final response = await client.send(request);
    expect(response.statusCode, equals(503));
  });

  test('async when, whenError and onRetry', () async {
    final client = RetryClient(
      MockClient(expectAsync1(
          (request) async => request.headers['Authorization'] != null
              ? Response('', 200)
              : Response('', 401),
          count: 2)),
      retries: 1,
      delay: (_) => Duration.zero,
      when: (response) async {
        await Future<void>.delayed(const Duration(milliseconds: 500));
        return response.statusCode == 401;
      },
      whenError: (error, stackTrace) async {
        await Future<void>.delayed(const Duration(milliseconds: 500));
        return false;
      },
      onRetry: (request, response, retryCount) async {
        expect(response?.statusCode, equals(401));
        await Future<void>.delayed(const Duration(milliseconds: 500));
        request.headers['Authorization'] = 'Bearer TOKEN';
      },
    );

    final response = await client.get(Uri.http('example.org', ''));
    expect(response.statusCode, equals(200));
  });

  test('abort in first response', () async {
    final client = RetryClient(
      MockClient(expectAsync1((_) async => throw RequestAbortedException())),
      delay: (_) => Duration.zero,
    );

    expect(
      client.get(Uri.http('example.org', '')),
      throwsA(isA<RequestAbortedException>()),
    );
  });

  test('abort in second response', () async {
    var count = 0;
    final client = RetryClient(
      MockClient(
        expectAsync1(
          (_) async {
            if (++count == 1) return Response('', 503);
            throw RequestAbortedException();
          },
          count: 2,
        ),
      ),
      delay: (_) => Duration.zero,
    );

    expect(
      client.get(Uri.http('example.org', '')),
      throwsA(isA<RequestAbortedException>()),
    );
  });

  test('abort in second response stream', () async {
    var count = 0;
    final client = RetryClient(
      MockClient.streaming(
        expectAsync2(
          (_, __) async {
            if (++count == 1) {
              return StreamedResponse(const Stream.empty(), 503);
            }
            return StreamedResponse(
              Stream.error(RequestAbortedException()),
              200,
            );
          },
          count: 2,
        ),
      ),
      delay: (_) => Duration.zero,
    );

    expect(
      (await client.send(StreamedRequest('GET', Uri.http('example.org', ''))))
          .stream
          .single,
      throwsA(isA<RequestAbortedException>()),
    );
  });

  test('abort without abortable inner client', () async {
    final abortCompleter = Completer<void>();

    var count = 0;
    final client = RetryClient(
      MockClient(
        expectAsync1(
          (_) async {
            if (++count == 2) abortCompleter.complete();
            return Response('', 503);
          },
          count: 2,
        ),
      ),
      delay: (_) => Duration.zero,
    );

    expect(
      client.send(
        AbortableRequest(
          'GET',
          Uri.http('example.org', ''),
          abortTrigger: abortCompleter.future,
        ),
      ),
      throwsA(isA<RequestAbortedException>()),
    );
  });

  group('abort before a retry', () {
    late Completer<void> abortTrigger;
    late int sendCount;
    late int onRetryCount;
    Object? result;

    void send({
      Response Function()? respond,
      FutureOr<bool> Function(BaseResponse)? when,
      FutureOr<bool> Function(Object, StackTrace)? whenError,
      Duration delay = const Duration(seconds: 5),
      void Function()? onRetry,
    }) {
      abortTrigger = Completer<void>();
      sendCount = 0;
      onRetryCount = 0;
      result = null;

      final client = RetryClient(
        MockClient((_) async {
          sendCount++;
          return respond?.call() ?? Response('', 503);
        }),
        retries: 1,
        when: when ?? (response) => response.statusCode == 503,
        whenError: whenError ?? (_, __) => true,
        delay: (_) => delay,
        onRetry: (_, __, ___) {
          onRetryCount++;
          onRetry?.call();
        },
      );
      final request = AbortableRequest(
        'GET',
        Uri.http('example.org', ''),
        abortTrigger: abortTrigger.future,
      );
      client.send(request).then<void>(
            (response) => result = response.statusCode,
            onError: (Object error) => result = error,
          );
    }

    void expectAbortedWithoutRetry(FakeAsync fake) {
      expect(result, isA<RequestAbortedException>());
      expect(sendCount, equals(1));
      expect(onRetryCount, equals(0));
      expect(fake.pendingTimers, isEmpty);
    }

    test('ends the delay after a retryable response', () {
      FakeAsync().run((fake) {
        send();
        fake.elapse(const Duration(seconds: 1));
        expect(result, isNull);

        abortTrigger.complete();
        fake.flushMicrotasks();

        expectAbortedWithoutRetry(fake);
      });
    });

    test('ends the delay after a thrown error', () {
      FakeAsync().run((fake) {
        send(respond: () => throw StateError('retry'));
        fake.elapse(const Duration(seconds: 1));
        expect(result, isNull);

        abortTrigger.complete();
        fake.flushMicrotasks();

        expectAbortedWithoutRetry(fake);
      });
    });

    test('skips a zero delay when aborted in when()', () {
      FakeAsync().run((fake) {
        send(
          when: (_) {
            abortTrigger.complete();
            return true;
          },
          delay: Duration.zero,
        );
        fake.elapse(Duration.zero);

        expectAbortedWithoutRetry(fake);
      });
    });

    test('skips a zero delay when aborted in whenError()', () {
      FakeAsync().run((fake) {
        send(
          respond: () => throw StateError('retry'),
          whenError: (_, __) {
            abortTrigger.complete();
            return true;
          },
          delay: Duration.zero,
        );
        fake.elapse(Duration.zero);

        expectAbortedWithoutRetry(fake);
      });
    });

    test('prevents the retry when aborted in onRetry()', () {
      FakeAsync().run((fake) {
        send(onRetry: () => abortTrigger.complete());
        fake.elapse(const Duration(seconds: 5));

        expect(result, isA<RequestAbortedException>());
        expect(sendCount, equals(1));
        expect(onRetryCount, equals(1));
      });
    });

    test('does not affect a retry that is not aborted', () {
      FakeAsync().run((fake) {
        send(respond: () => Response('', sendCount == 1 ? 503 : 200));
        fake.elapse(const Duration(seconds: 4));
        expect(sendCount, equals(1));

        fake.elapse(const Duration(seconds: 1));

        expect(result, equals(200));
        expect(onRetryCount, equals(1));
        expect(fake.pendingTimers, isEmpty);
      });
    });
  });

  test('retryDelay callback is used when Retry-After header is present', () {
    FakeAsync().run((fake) {
      var count = 0;
      final client = RetryClient(
        MockClient(
          expectAsync1(
            (_) async {
              count++;
              if (count == 1) {
                return Response('', 503, headers: {'retry-after': '10'});
              }
              expect(fake.elapsed, equals(const Duration(seconds: 10)));
              return Response('', 200);
            },
            count: 2,
          ),
        ),
        retries: 1,
        retryDelay: (response, _) {
          final retryAfter = response.headers['retry-after'];
          if (retryAfter != null) {
            final seconds = int.tryParse(retryAfter);
            if (seconds != null) return Duration(seconds: seconds);
          }
          return null;
        },
      );

      expect(client.get(Uri.http('example.org', '')), completes);
      fake.elapse(const Duration(seconds: 10));
    });
  });

  test('retryDelay returning null falls back to delay callback', () {
    FakeAsync().run((fake) {
      var count = 0;
      final client = RetryClient(
        MockClient(expectAsync1((_) async {
          count++;
          if (count == 1) {
            expect(fake.elapsed, equals(Duration.zero));
          } else if (count == 2) {
            expect(fake.elapsed, equals(const Duration(seconds: 2)));
          }
          return Response('', 503);
        }, count: 2)),
        retries: 1,
        delay: (_) => const Duration(seconds: 2),
        retryDelay: (_, __) => null,
      );

      expect(client.get(Uri.http('example.org', '')), completes);
      fake.elapse(const Duration(minutes: 1));
    });
  });

  test('retryDelay is not called when retrying after an error', () async {
    var count = 0;
    var retryDelayCalled = false;
    final client = RetryClient(
      MockClient(expectAsync1((_) async {
        if (count++ == 0) throw StateError('retry');
        return Response('', 200);
      }, count: 2)),
      retries: 1,
      whenError: (_, __) => true,
      delay: (_) => Duration.zero,
      retryDelay: (_, __) {
        retryDelayCalled = true;
        return Duration.zero;
      },
    );

    final response = await client.get(Uri.http('example.org', ''));

    expect(response.statusCode, equals(200));
    expect(retryDelayCalled, isFalse);
  });

  test('retryDelay receives a zero-based retry count', () async {
    var requestCount = 0;
    final retryCounts = <int>[];
    final client = RetryClient(
      MockClient(expectAsync1((_) async {
        requestCount++;
        return Response('', requestCount < 3 ? 503 : 200);
      }, count: 3)),
      retries: 2,
      delay: (_) => Duration.zero,
      retryDelay: (_, retryCount) {
        retryCounts.add(retryCount);
        return Duration.zero;
      },
    );

    final response = await client.get(Uri.http('example.org', ''));

    expect(response.statusCode, equals(200));
    expect(retryCounts, equals([0, 1]));
  });
}
