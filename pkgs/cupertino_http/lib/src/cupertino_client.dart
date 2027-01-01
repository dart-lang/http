// Copyright (c) 2022, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:async/async.dart';
import 'package:http/http.dart';
import 'package:http_profile/http_profile.dart';
import 'package:objective_c/objective_c.dart';

import 'cupertino_api.dart';

final _digitRegex = RegExp(r'^\d+$');

/// A [ClientException] generated from an [NSError].
class NSErrorClientException extends ClientException {
  final NSError error;

  NSErrorClientException(this.error, [Uri? uri])
    : super(error.localizedDescription.toDartString(), uri);

  @override
  String toString() {
    final b = StringBuffer(
      'NSErrorClientException: ${error.localizedDescription.toDartString()} '
      '[domain=${error.domain.toDartString()}, code=${error.code}]',
    );

    if (uri != null) {
      b.write(', uri=$uri');
    }
    return b.toString();
  }
}

/// This class can be removed when `package:http` v2 is released.
class _StreamedResponseWithUrl extends StreamedResponse
    implements BaseResponseWithUrl {
  @override
  final Uri url;

  _StreamedResponseWithUrl(
    super.stream,
    super.statusCode, {
    required this.url,
    super.contentLength,
    super.request,
    super.headers,
    super.isRedirect,
    super.reasonPhrase,
  });
}

/// A HTTP [Client] based on the
/// [Foundation URL Loading System](https://developer.apple.com/documentation/foundation/url_loading_system).
///
/// For example:
/// ```
/// import 'dart:convert';
/// import 'dart:io';
/// import 'dart:math';
///
/// import 'package:cupertino_http/cupertino_http.dart';
///
/// void main() async {
///   var client = CupertinoClient.defaultSessionConfiguration();
///   final response = await client.get(
///       Uri.https('www.googleapis.com', '/books/v1/volumes', {'q': '{http}'}));
///   if (response.statusCode != 200) {
///     throw HttpException('bad response: ${response.statusCode}');
///   }
///
///   final decodedResponse =
///       jsonDecode(utf8.decode(response.bodyBytes)) as Map;
///
///   final itemCount = decodedResponse['totalItems'];
///   print('Number of books about http: $itemCount.');
///   for (var i = 0; i < min(itemCount, 10); ++i) {
///     print(decodedResponse['items'][i]['volumeInfo']['title']);
///   }
///   client.close();
/// }
/// ```
class CupertinoClient extends BaseClient {
  /// A map of [URLSessionTask.taskIdentifier] to a [Completer] that will be
  /// completed when the task's `onComplete` callback is invoked (i.e. the task
  /// is complete and will no longer invoke callbacks).
  ///
  /// The [Completer.future] is `await`ed to ensure that there is no possibility
  /// of further callbacks being invoked after:
  /// - [send] throws (e.g. too many redirects).
  /// - the response stream subscription is cancelled.
  final _tasks = <int, Completer<void>>{};

  URLSession? _urlSession;

  final OnChallenge? _onChallenge;

  final void Function(
    BaseRequest request,
    URLSessionTask task,
    URLSessionTaskMetrics metrics,
  )?
  _onMetrics;

  final void Function(BaseRequest request, MutableURLRequest urlRequest)?
  _onRequest;

  CupertinoClient._(
    this._urlSession, {
    OnChallenge? onChallenge,
    void Function(
      BaseRequest request,
      URLSessionTask task,
      URLSessionTaskMetrics metrics,
    )?
    onMetrics,
    void Function(BaseRequest request, MutableURLRequest urlRequest)? onRequest,
  }) : _onChallenge = onChallenge,
       _onMetrics = onMetrics,
       _onRequest = onRequest;

  String? _findReasonPhrase(int statusCode) {
    switch (statusCode) {
      case HttpStatus.continue_:
        return 'Continue';
      case HttpStatus.switchingProtocols:
        return 'Switching Protocols';
      case HttpStatus.ok:
        return 'OK';
      case HttpStatus.created:
        return 'Created';
      case HttpStatus.accepted:
        return 'Accepted';
      case HttpStatus.nonAuthoritativeInformation:
        return 'Non-Authoritative Information';
      case HttpStatus.noContent:
        return 'No Content';
      case HttpStatus.resetContent:
        return 'Reset Content';
      case HttpStatus.partialContent:
        return 'Partial Content';
      case HttpStatus.multipleChoices:
        return 'Multiple Choices';
      case HttpStatus.movedPermanently:
        return 'Moved Permanently';
      case HttpStatus.found:
        return 'Found';
      case HttpStatus.seeOther:
        return 'See Other';
      case HttpStatus.notModified:
        return 'Not Modified';
      case HttpStatus.useProxy:
        return 'Use Proxy';
      case HttpStatus.temporaryRedirect:
        return 'Temporary Redirect';
      case HttpStatus.badRequest:
        return 'Bad Request';
      case HttpStatus.unauthorized:
        return 'Unauthorized';
      case HttpStatus.paymentRequired:
        return 'Payment Required';
      case HttpStatus.forbidden:
        return 'Forbidden';
      case HttpStatus.notFound:
        return 'Not Found';
      case HttpStatus.methodNotAllowed:
        return 'Method Not Allowed';
      case HttpStatus.notAcceptable:
        return 'Not Acceptable';
      case HttpStatus.proxyAuthenticationRequired:
        return 'Proxy Authentication Required';
      case HttpStatus.requestTimeout:
        return 'Request Time-out';
      case HttpStatus.conflict:
        return 'Conflict';
      case HttpStatus.gone:
        return 'Gone';
      case HttpStatus.lengthRequired:
        return 'Length Required';
      case HttpStatus.preconditionFailed:
        return 'Precondition Failed';
      case HttpStatus.requestEntityTooLarge:
        return 'Request Entity Too Large';
      case HttpStatus.requestUriTooLong:
        return 'Request-URI Too Long';
      case HttpStatus.unsupportedMediaType:
        return 'Unsupported Media Type';
      case HttpStatus.requestedRangeNotSatisfiable:
        return 'Requested range not satisfiable';
      case HttpStatus.expectationFailed:
        return 'Expectation Failed';
      case HttpStatus.internalServerError:
        return 'Internal Server Error';
      case HttpStatus.notImplemented:
        return 'Not Implemented';
      case HttpStatus.badGateway:
        return 'Bad Gateway';
      case HttpStatus.serviceUnavailable:
        return 'Service Unavailable';
      case HttpStatus.gatewayTimeout:
        return 'Gateway Time-out';
      case HttpStatus.httpVersionNotSupported:
        return 'Http Version not supported';
      default:
        return null;
    }
  }

  /// A [Client] with the default configuration.
  factory CupertinoClient.defaultSessionConfiguration() {
    final config = URLSessionConfiguration.defaultSessionConfiguration();
    return CupertinoClient.fromSessionConfiguration(config);
  }

  /// A [Client] configured with a [URLSessionConfiguration].
  ///
  /// If [onChallenge] is set then it will be called when a request receives an
  /// authentication challenge, such as a server trust challenge (see
  /// [NSURLAuthenticationMethodServerTrust]). Handling server trust challenges
  /// makes it possible to connect to servers using certificates that are not
  /// trusted by the system (e.g. self-signed certificates or certificates
  /// issued by a private certificate authority) or to restrict the servers
  /// that are trusted (e.g. certificate pinning). See [OnChallenge].
  ///
  /// If [onChallenge] cancels a challenge then the request fails with a
  /// [ClientException]. If [onChallenge] throws then the challenge is
  /// cancelled and the request fails with the thrown error.
  ///
  /// For example, to trust servers whose certificates were issued by a
  /// particular certificate authority:
  ///
  /// ```dart
  /// final ca = SecCertificate.fromDer(caCertificateBytes);
  /// final client = CupertinoClient.fromSessionConfiguration(
  ///   URLSessionConfiguration.ephemeralSessionConfiguration(),
  ///   onChallenge: (session, task, challenge) {
  ///     final trust = challenge.protectionSpace.serverTrust;
  ///     if (trust == null) {
  ///       return (
  ///         NSURLSessionAuthChallengeDisposition
  ///             .NSURLSessionAuthChallengePerformDefaultHandling,
  ///         null,
  ///       );
  ///     }
  ///     trust.setAnchorCertificates([ca]);
  ///     return trust.evaluate().trusted
  ///         ? (
  ///             NSURLSessionAuthChallengeDisposition
  ///                 .NSURLSessionAuthChallengeUseCredential,
  ///             URLCredential.forTrust(trust),
  ///           )
  ///         : (
  ///             NSURLSessionAuthChallengeDisposition
  ///                 .NSURLSessionAuthChallengeCancelAuthenticationChallenge,
  ///             null,
  ///           );
  ///   },
  /// );
  /// ```
  ///
  /// If [onMetrics] is set then it will be called once per request with the
  /// `request` passed to [send], the `task` that executed it, and the
  /// `metrics` collected for it, e.g. to read the protocol that was negotiated
  /// (`h2`, `h3`, `http/1.1`) or whether the connection was reused.
  ///
  /// The `task` is provided because it includes potentially helpful
  /// information such as [URLSessionTask.countOfBytesSent] and
  /// [URLSessionTask.countOfBytesReceived]. Mutating the `task`, for example
  /// by calling [URLSessionTask.cancel], can lead to undefined behavior.
  ///
  /// On a successful request, [onMetrics] is called after the response body
  /// has been received and before [StreamedResponse.stream] closes (so it has
  /// already run when methods like [get] or [post] complete). If a request
  /// fails or is cancelled after starting, [onMetrics] may be called before
  /// [send] completes.
  ///
  /// For example, to log the negotiated protocol of each request:
  ///
  /// ```dart
  /// final client = CupertinoClient.fromSessionConfiguration(
  ///   URLSessionConfiguration.ephemeralSessionConfiguration(),
  ///   onMetrics: (request, task, metrics) {
  ///     final transaction = metrics.transactionMetrics.lastOrNull;
  ///     print('${request.url} ${transaction?.networkProtocolName}');
  ///   },
  /// );
  /// ```
  ///
  /// If [onRequest] is set then it will be called once per request, with the
  /// `request` passed to [send] and the `urlRequest` that is about to be
  /// started, before the request's headers and body are applied. It can set
  /// properties that exist only on a per-request basis in `NSURLSession`, such
  /// as [MutableURLRequest.assumesHTTP3Capable]:
  ///
  /// ```dart
  /// final client = CupertinoClient.fromSessionConfiguration(
  ///   URLSessionConfiguration.ephemeralSessionConfiguration(),
  ///   onRequest: (request, urlRequest) {
  ///     urlRequest.assumesHTTP3Capable = true;
  ///   },
  /// );
  /// ```
  ///
  /// [onRequest] is not called for the requests that `NSURLSession` creates
  /// to follow a redirect. If [onRequest] throws, the request fails with that
  /// error.
  factory CupertinoClient.fromSessionConfiguration(
    URLSessionConfiguration config, {
    OnChallenge? onChallenge,
    void Function(
      BaseRequest request,
      URLSessionTask task,
      URLSessionTaskMetrics metrics,
    )?
    onMetrics,
    void Function(BaseRequest request, MutableURLRequest urlRequest)? onRequest,
  }) {
    final session = URLSession.sessionWithConfiguration(config);
    return CupertinoClient._(
      session,
      onChallenge: onChallenge,
      onMetrics: onMetrics,
      onRequest: onRequest,
    );
  }

  @override
  void close() {
    if (_tasks.isNotEmpty) {
      throw StateError('cannot close with running requests');
    }
    _urlSession?.finishTasksAndInvalidate();
    _urlSession = null;
  }

  /// Returns true if [stream] includes at least one list with an element.
  ///
  /// Since [_hasData] consumes [stream], returns a new stream containing the
  /// equivalent data.
  static Future<(bool, Stream<List<int>>)> _hasData(
    Stream<List<int>> stream,
  ) async {
    final queue = StreamQueue(stream);
    while (await queue.hasNext && (await queue.peek).isEmpty) {
      await queue.next;
    }

    return (await queue.hasNext, queue.rest);
  }

  HttpClientRequestProfile? _createProfile(BaseRequest request) =>
      HttpClientRequestProfile.profile(
        requestStartTime: DateTime.now(),
        requestMethod: request.method,
        requestUri: request.url.toString(),
      );

  @override
  Future<StreamedResponse> send(BaseRequest request) async {
    // The expected success case flow (without redirects) is:
    // 1. send is called by BaseClient
    // 2. send starts the request with UrlSession.dataTaskWithRequest and waits
    //    on a Completer
    // 3. onResponse is called with the HTTP headers, status code, etc.
    // 4. onResponse calls complete on the Completer that send is waiting on.
    // 5. send continues executing and returns a StreamedResponse.
    //    StreamedResponse contains a Stream<UInt8List>.
    // 6. onData is called one or more times and adds that to the
    //    StreamController that controls the Stream<UInt8List>
    // 7. onComplete is called after all the data is read and closes the
    //    StreamController
    if (_urlSession == null) {
      throw ClientException(
        'HTTP request failed. Client is already closed.',
        request.url,
      );
    }
    final urlSession = _urlSession!;

    final stream = request.finalize();

    final profile = _createProfile(request);
    profile?.connectionInfo = {
      'package': 'package:cupertino_http',
      'client': 'CupertinoClient',
      'configuration': _urlSession!.configuration.toString(),
    };
    profile?.requestData
      ?..contentLength = request.contentLength
      ..followRedirects = request.followRedirects
      ..headersCommaValues = request.headers
      ..maxRedirects = request.maxRedirects;

    // Consume the first event of the request body stream here, outside of the
    // `autoReleasePool` below, because an autorelease pool cannot contain
    // asynchronous gaps. The profile must already exist because consuming the
    // stream runs user code that can observe it.
    final bool hasBody;
    final Stream<List<int>> bodyStream;
    if (request is Request) {
      (hasBody, bodyStream) = (false, stream);
    } else {
      (hasBody, bodyStream) = await _hasData(stream);
    }

    final maxRedirects = request.followRedirects ? request.maxRedirects : 0;
    final responseCompleter = Completer<URLResponse>();
    var cancelled = false;
    var numRedirects = 0;
    Uri? lastRedirectUrl;

    // `NSURLSession` does not automatically drop explicitly set `Cookie`,
    // `Cookie2`, or `Host` headers across redirects. It may also add its own
    // cookies, depending on the values of
    // `NSURLSessionConfiguration.HTTPCookieStorage` and
    // `NSURLSessionConfiguration.HTTPShouldSetCookies`.
    //
    // On a cross-origin redirect (scheme, host, or port change), we rewrite
    // the redirect request to remove user-set `Cookie`, `Cookie2`, and `Host`
    // headers so cookies are not leaked and `NSURLSession` regenerates `Host`
    // from the redirect URL.
    //
    // This flag tracks whether any of these headers are still present (in a
    // redirect chain, an earlier redirect may have already dropped them).
    var hasSensitiveHeader = request.headers.keys.any(
      _isUnstrippedSensitiveHeader,
    );
    // Set if `_onChallenge` cancels a challenge or throws.
    Object? challengeError;
    StackTrace? challengeErrorStackTrace;

    final requestUrl = request.url;
    _AbortHandler? abortHandler;
    if (request case Abortable(:final abortTrigger?)) {
      abortHandler = _AbortHandler();
      unawaited(abortTrigger.whenComplete(abortHandler.abort));
    }

    // Encompass as much logic as possible in an autorelease pool, considering
    // that [autoReleasePool] cannot contain asynchronous gaps.
    //
    // [URLSession.dataTaskWithRequest] adds several objects (including the
    // returned [URLSessionTask]) to the autorelease pool. Putting that call
    // (and others but it is the most significant) inside an [autoReleasePool]
    // closure ensures that the only remaining references are live references.
    final (nsStream, task, dataController) = autoReleasePool(() {
      final urlRequest = MutableURLRequest.fromUrl(requestUrl)
        ..httpMethod = request.method;

      _onRequest?.call(request, urlRequest);

      if (request.contentLength != null) {
        profile?.requestData.headersListValues = {
          'Content-Length': ['${request.contentLength}'],
          ...profile.requestData.headers!,
        };
        urlRequest.setValueForHttpHeaderField(
          'Content-Length',
          '${request.contentLength}',
        );
      }

      NSInputStream? nsStream;
      if (request is Request) {
        // Optimize the (typical) `Request` case since assigning to
        // `httpBodyStream` requires a lot of expensive setup and data passing.
        final nsData = request.bodyBytes.toNSData();
        urlRequest.httpBody = nsData;
        nsData.ref.release();
        profile?.requestData.bodySink.add(request.bodyBytes);
      } else if (hasBody) {
        // If the request is supposed to be bodyless (e.g. GET requests)
        // then setting `httpBodyStream` will cause the request to fail -
        // even if the stream is empty.
        if (profile == null) {
          nsStream = bodyStream.toNSInputStream();
          urlRequest.httpBodyStream = nsStream;
        } else {
          final splitter = StreamSplitter(bodyStream);
          nsStream = splitter.split().toNSInputStream();
          urlRequest.httpBodyStream = nsStream;
          unawaited(profile.requestData.bodySink.addStream(splitter.split()));
        }
      }

      // This will preserve Apple default headers - is that what we want?
      request.headers.forEach(urlRequest.setValueForHttpHeaderField);

      final task = urlSession.dataTaskWithRequest(urlRequest);
      final dataController = StreamController<Uint8List>(
        onCancel: () async {
          cancelled = true;
          task.cancel();
          await _tasks[task.taskIdentifier]?.future;
        },
      );

      final onChallenge = _onChallenge;
      final onMetrics = _onMetrics;
      task.taskDelegate = URLSessionTask.delegate(
        onChallenge: onChallenge == null
            ? null
            : (session, task, challenge) async {
                try {
                  final result = await onChallenge(session, task, challenge);
                  if (result.$1 ==
                      NSURLSessionAuthChallengeDisposition
                          // ignore: lines_longer_than_80_chars
                          .NSURLSessionAuthChallengeCancelAuthenticationChallenge) {
                    final space = challenge.protectionSpace;
                    challengeError = ClientException(
                      'onChallenge cancelled the '
                      '${space.authenticationMethod} challenge for '
                      '${space.host}:${space.port}',
                      requestUrl,
                    );
                  }
                  return result;
                } catch (e, s) {
                  challengeError = e;
                  challengeErrorStackTrace = s;
                  return (
                    NSURLSessionAuthChallengeDisposition
                        // ignore: lines_longer_than_80_chars
                        .NSURLSessionAuthChallengeCancelAuthenticationChallenge,
                    null,
                  );
                }
              },
        onMetrics: onMetrics == null
            ? null
            : (session, task, metrics) => onMetrics(request, task, metrics),
        onResponse: (session, task, response) {
          responseCompleter.complete(response);
          return NSURLSessionResponseDisposition.NSURLSessionResponseAllow;
        },
        onData: (session, task, data) {
          if (!cancelled) {
            dataController.add(data.toList());
            profile?.responseData.bodySink.add(data.toList());
          }
        },
        onComplete: (session, task, error) {
          abortHandler?.clear();
          if (error != null) {
            // Cancelling a challenge cancels the task, so check for a
            // challenge failure before treating a cancellation as an abort.
            final challengeFailure = challengeError;
            final Object mappedError;
            StackTrace? stackTrace;
            if (challengeFailure != null && !cancelled) {
              mappedError = challengeFailure;
              stackTrace = challengeErrorStackTrace;
            } else if (error.isCancelled) {
              mappedError = RequestAbortedException(requestUrl);
            } else {
              mappedError = NSErrorClientException(error, requestUrl);
            }
            if (!responseCompleter.isCompleted) {
              responseCompleter.completeError(mappedError, stackTrace);
            }
            dataController.addError(mappedError, stackTrace);
            if (profile != null) {
              profile.requestData.endTime == null
                  ? profile.requestData.closeWithError(mappedError.toString())
                  : profile.responseData.closeWithError(mappedError.toString());
            }
          } else {
            unawaited(profile?.responseData.close());
          }
          dataController.close();
          _tasks.remove(task.taskIdentifier)!.complete();
        },
        onRedirect: (session, task, response, newRequest) {
          numRedirects += 1;
          if (numRedirects > maxRedirects) {
            return null;
          }
          final previousUrl = lastRedirectUrl ?? requestUrl;
          final redirectUrl = newRequest.url!;
          lastRedirectUrl = redirectUrl;
          if (profile != null) {
            profile.responseData.addRedirect(
              HttpProfileRedirectData(
                statusCode: response.statusCode,
                method: newRequest.httpMethod,
                location: redirectUrl.toString(),
              ),
            );
          }
          final isCrossOrigin =
              redirectUrl.host != previousUrl.host ||
              redirectUrl.scheme != previousUrl.scheme ||
              redirectUrl.port != previousUrl.port;
          if (isCrossOrigin && hasSensitiveHeader) {
            hasSensitiveHeader = false;
            // `NSURLSession` inserts its own cookies and regenerates `Host`
            // from the redirect URL after `onRedirect` returns, so
            // unconditionally removing these headers is safe.
            return newRequest.mutableCopy()
              ..setValueForHttpHeaderField('Cookie', null)
              ..setValueForHttpHeaderField('Cookie2', null)
              ..setValueForHttpHeaderField('Host', null);
          }
          return newRequest;
        },
      );
      abortHandler?.setHandler(() {
        cancelled = true;
        task.cancel();
      });
      task.resume();
      _tasks[task.taskIdentifier] = Completer<void>();
      return (nsStream, task, dataController);
    });

    try {
      final URLResponse urlResponse;
      try {
        urlResponse = await responseCompleter.future;
      } finally {
        // If the request is aborted before the `NSUrlSessionTask` opens the
        // `NSInputStream` attached to `NSMutableURLRequest.HTTPBodyStream`,
        // then the task will not close the `NSInputStream`.
        //
        // This will cause the Dart portion of the `NSInputStream`
        // implementation to hang waiting for a close message.
        //
        // See https://github.com/dart-lang/native/issues/2333
        if (nsStream?.streamStatus != NSStreamStatus.NSStreamStatusClosed) {
          nsStream?.close();
        }
      }
      unawaited(profile?.requestData.close());

      final response = urlResponse as HTTPURLResponse;
      if (request.followRedirects && numRedirects > request.maxRedirects) {
        throw ClientException('Redirect limit exceeded', requestUrl);
      }

      final (responseHeaders, contentLength, statusCode) = autoReleasePool(
        () => (
          _responseHeaders(response, request),
          response.expectedContentLength == -1
              ? null
              : response.expectedContentLength,
          response.statusCode,
        ),
      );
      final isRedirect = !request.followRedirects && numRedirects > 0;
      final reasonPhrase = _findReasonPhrase(statusCode);

      profile?.responseData
        ?..contentLength = contentLength
        ..headersCommaValues = responseHeaders
        ..isRedirect = isRedirect
        ..reasonPhrase = reasonPhrase
        ..startTime = DateTime.now()
        ..statusCode = statusCode;

      return _StreamedResponseWithUrl(
        dataController.stream,
        statusCode,
        url: lastRedirectUrl ?? requestUrl,
        contentLength: contentLength,
        reasonPhrase: reasonPhrase,
        request: request,
        isRedirect: isRedirect,
        headers: responseHeaders,
      );
    } catch (e) {
      await _tasks[task.taskIdentifier]?.future;
      rethrow;
    }
  }

  Map<String, String> _responseHeaders(
    HTTPURLResponse response,
    BaseRequest request,
  ) {
    final headers = response.allHeaderFields.map(
      (key, value) => MapEntry(key.toLowerCase(), value),
    );
    final contentLength = headers['content-length'];
    if (contentLength != null && !_digitRegex.hasMatch(contentLength)) {
      throw ClientException(
        'Invalid content-length header [$contentLength].',
        request.url,
      );
    }
    return headers;
  }

  /// Whether [name] is a sensitive header that is not stripped by
  /// `NSURLSession` on cross-origin redirects.
  static bool _isUnstrippedSensitiveHeader(String name) =>
      switch (name.toLowerCase()) {
        'cookie' || 'cookie2' || 'host' => true,
        _ => false,
      };
}

/// A test-only class that makes the [HttpClientRequestProfile] data available.
class CupertinoClientWithProfile extends CupertinoClient {
  HttpClientRequestProfile? profile;

  @override
  HttpClientRequestProfile? _createProfile(BaseRequest request) =>
      profile = super._createProfile(request);

  CupertinoClientWithProfile._(super._urlSession) : super._();

  factory CupertinoClientWithProfile.defaultSessionConfiguration() {
    final config = URLSessionConfiguration.defaultSessionConfiguration();
    final session = URLSession.sessionWithConfiguration(config);
    return CupertinoClientWithProfile._(session);
  }
}

/// Holds the abort callback for an in-flight [URLSessionTask] so
/// `abortTrigger.whenComplete` retains only this small object.
final class _AbortHandler {
  bool _isAborted = false;
  void Function()? _onAbort;

  /// Sets the callback to run on [abort], or runs it immediately if [abort]
  /// has already been called.
  void setHandler(void Function() handler) {
    if (_isAborted) {
      handler();
    } else {
      _onAbort = handler;
    }
  }

  void abort() {
    _isAborted = true;
    final handler = _onAbort;
    _onAbort = null;
    handler?.call();
  }

  void clear() {
    _onAbort = null;
  }
}
