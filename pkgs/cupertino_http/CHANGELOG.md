## 3.4.0-wip

* Add `onRequest` to `CupertinoClient.fromSessionConfiguration`. It is called
  once per request with the `MutableURLRequest` before the request starts, so
  per-request properties such as `MutableURLRequest.assumesHTTP3Capable` can be
  set.

## 3.3.0

* Add `URLRequest.mutableCopy`.
* Allow `MutableURLRequest.setValueForHttpHeaderField` to take a `null` value
  indicating that the field should be removed.
* Fix a bug where user-provided `Cookie`, `Cookie2`, and `Host` headers were
  preserved on cross-origin redirects (when the scheme, host, or port changes).

## 3.2.0

* Add support for handling authentication challenges, such as TLS server
  trust evaluation:
  * Add an `onChallenge` callback to `URLSession.sessionWithConfiguration`,
    `URLSession.delegate` and `URLSessionTask.delegate`.
  * Add `URLAuthenticationChallenge`, `URLProtectionSpace`, `URLCredential`,
    `SecTrust`, `SecCertificate` and the `NSURLAuthenticationMethod...`
    constants (e.g. `NSURLAuthenticationMethodServerTrust`).
* Add an `onChallenge` parameter to `CupertinoClient.fromSessionConfiguration`,
  which makes it possible to trust servers using self-signed certificates or
  certificates issued by a private certificate authority, or to implement
  certificate pinning.
* Add `URLRequest.assumesHTTP3Capable` and
  `MutableURLRequest.assumesHTTP3Capable`.
* Add `OnMetrics`, the `onMetrics` argument of
  `URLSession.sessionWithConfiguration`, and `URLSessionTaskMetrics` /
  `URLSessionTaskTransactionMetrics`, so the protocol negotiated for a request
  (`h2`, `h3`, `http/1.1`) can be read with
  `URLSessionTaskTransactionMetrics.networkProtocolName`.
* Add an `onMetrics` parameter to `CupertinoClient.fromSessionConfiguration`,
  which makes the `URLSessionTaskMetrics` of each request available together
  with the request, e.g. the negotiated protocol (`h2`, `h3`, `http/1.1`) and
  whether the connection was reused.
* Update package description and declare supported platforms (`ios`, `macos`).
* Fix a memory leak when the `abortTrigger` for an `Abortable` is retained
  past the completion of the response. For example:

  ```dart
  final abortTrigger = Completer<void>();
  // The timer will keep `abortTrigger` alive until it fires in 60 seconds,
  // even if the response completes before then.
  Timer(const Duration(seconds: 60), abortTrigger.complete);
  final request = http.AbortableRequest(
    'GET',
    Uri.https('example.com'),
    abortTrigger: abortTrigger.future,
  );
  final response = await client.send(request);
  await response.stream.drain<void>();
  ```

## 3.1.1

* Update example to fetch and display scores of `package:cupertino_http` from
  pub.dev.
* Update to `package:ffigen` `22.0.0`.
* Fix potential memory leaks when calling the following methods because the
  created objects were added to the autorelease pool:
    * `URLRequest.fromUrl`
    * `MutableURLRequest.fromUrl`
* Eagerly release request body data in `CupertinoClient`.
* Mitigate a memory leak when WebSocket connections are created.
* Fix a [bug](https://github.com/dart-lang/http/issues/1791) where native
  memory was not being deallocated when `CupertinoClient` was used in a
  background isolate.
* Regenerate FFI bindings with macOS 26.5 SDK.

## 3.1.0

* Switch to `package:objective_c` `9.5.0` and `package:ffigen` `21.0.0`, fixing
  a [bug](https://github.com/dart-lang/http/issues/1894) where a request that
  was still in flight when its isolate shut down could crash the process.

## 3.0.2

* Fix a [bug](https://github.com/dart-lang/http/issues/1929) where code
  assets were built on non-code-assets hook invocations.

## 3.0.1

* Fix a [bug](https://github.com/dart-lang/http/issues/1925) where native
  assets were built on non-Apple platforms.
* Support the latest semver-major versions of the native assets packages.
* Fix some code examples.
* Remove `README.md` text saying that the package is a Flutter plugin.

## 3.0.0

* **BREAKING CHANGE:** Remove `shouldUseExtendedBackgroundIdleMode` from
  `URLSessionConfiguration`.
* Support usage in Dart SDK projects.
* Fix a bug where close reasons not containing valid UTF-8 would cause an
  uncatchable exception to be thrown.
* Exclude unnecessary generated code. Slightly reduces disk space requirements.
* Add `URLSessionTask.taskDelegate` setter and `URLSessionTask.delegate`
  builder to enable use of task-level delegates.
* **BREAKING:** Update minimum supported versions to iOS 15
  (released on September 20, 2022) and macOS 12 (released October 25, 2021).
* Updated the example to not require Flutter.
* Make `close` throw if there are pending requests when called.

## 2.4.0

* Switch to `package:objective_c` `9.1.0` and `package:ffigen` `20.1.0`.
* Add URL to thrown `RequestAbortedException`.
 
## 2.3.0

* Add the ability to abort requests.
* Make `ConnectionException.toString` more helpful.

## 2.2.0

* Cancel requests when the response stream is cancelled.
* Add a new exception type `NSErrorClientException` that contains the
  `NSError` associated with the failure.

## 2.1.1

* Support `package:web_socket` 1.0.0.

## 2.1.0

* Remove some unnecessary native code.
* Upgrade to `package:objective_c` 7.0.
* Upgrade to `package:ffigen` 18.0.
* Fix a [bug](https://github.com/dart-lang/http/issues/1702) where
  `package:cupertino_http` did not work with `package:firebase_performance`
  enabled.

## 2.0.2

* Upgrade to `package:objective_c` 4.1.
* Upgrade to `package:ffigen` 16.1.
* Fixes a bug where responses were not processed correctly:
  * [#1413](https://github.com/dart-lang/http/issues/1413)
  * [#1446](https://github.com/dart-lang/http/issues/1446)

## 2.0.1

* Fix a [bug](https://github.com/dart-lang/http/issues/1398) where
  `package:cupertino_http` only worked with iOS 17+. 

## 2.0.0

* The behavior of `CupertinoClient` and `CupertinoWebSocket` has not changed.
* **Breaking:** `MutableURLRequest.httpBodyStream` now takes a `NSInputStream`
  instead of a `Stream<List<int>>`.
* **Breaking:** The following enums/classes previous defined by
  `package:cupertino_http` are now imported from `package:objective_c`:
    * `NSData`
    * `NSError`
    * `NSHTTPCookieAcceptPolicy`
    * `NSMutableData`
    * `NSURLRequestCachePolicy`
    * `NSURLRequestNetworkServiceType`
    * `NSURLSessionMultipathServiceType`
    * `NSURLSessionResponseDisposition`
    * `NSURLSessionTaskState`
    * `NSURLSessionWebSocketCloseCode`
    * `NSURLSessionWebSocketMessageType`
* **Breaking:** `URLSession.dataTaskWithCompletionHandler` is no longer
  supported for background sessions.

## 1.5.1

* Allow `1000` as a `code` argument in `CupertinoWebSocket.close`.
* Fix a bug where the `Content-Length` header would not be set under certain
  circumstances.

## 1.5.0

* Add integration to the
  [DevTools Network View](https://docs.flutter.dev/tools/devtools/network).
* Upgrade to `package:ffigen` 11.0.0.
* Bring `WebSocket` behavior in line with the documentation by throwing
  `WebSocketConnectionClosed` rather than `StateError` when attempting to send
  data to or close an already closed `CupertinoWebSocket`.
* Update minimum supported iOS/macOS versions to be in sync with the minimum
  (best effort) supported for Flutter: iOS 12, macOS 10.14.
* Eagerly free resources on `CupertinoClient.close()`.

## 1.4.0

* **Experimental** support for the `package:web_socket` `WebSocket` interface.

## 1.3.0

* Use `package:http_image_provider` in the example application.
* Support `BaseResponseWithUrl`.

## 1.2.0

* Add support for setting additional http headers in
  `URLSessionConfiguration`.

## 1.1.0

* Add websocket support to `cupertino_api`.
* Add streaming upload support, i.e., if `CupertinoClient.send()` is called
  with a `StreamedRequest` then the data will be sent to the server
  incrementally.
* Deprecate `Data.fromUint8List` in favor of `Data.fromList`, which accepts
  any `List<int>`.
* Disable additional analyses for generated Objective-C bindings to prevent
  errors from `dart analyze`.
* Throw `ClientException` when the `'Content-Length'` header is invalid.
* Add support for configurable caching through
  `URLSessionConfiguration.cache`.

## 1.0.1

* Remove experimental status from "Readme"

## 1.0.0

* Require Dart 3.0
* Require Flutter 3.10.0

## 0.1.2

* Require Dart 2.19
* Fix a [reference count race with forwarded delegates](https://github.com/dart-lang/http/issues/887).

## 0.1.1

* Add a `URLSession.sessionDescription` field.

## 0.1.0

* Restructure `package:cupertino_http` to offer a single `import`.

## 0.0.11

* Fix a bug where the images in the example would be loaded using `dart:io`
  `HttpClient`.
* `CupertinoClient` throws an exception if `send` is called after `close`.

## 0.0.10

* Fix [Use of multiple CupertinoClients can result in cancelled requests](https://github.com/dart-lang/http/issues/826)

## 0.0.9

* Add a more complete implementation for `URLSessionTask`:
  * `priority` property - hint for host prioritization.
  * `currentRequest` property - the current request for the task (will be
    different than `originalRequest` in the face of redirects).
  * `originalRequest` property - the original request for the task. 
  * `error` property - an `Error` object if the request failed.
  * `taskDescription` property - a developer-set description of the task.
  * `countOfBytesExpectedToSend` property - the size of the body bytes that
    will be sent.
  * `countOfBytesSent` property - the number of body bytes sent in the request.
  * `prefersIncrementalDelivery` property - whether to deliver the response
    body in one chunk (if possible) or many.
* Upgrade to ffigen ^7.2.0 and remove unnecessary casts.

## 0.0.8

* Make timeout and caching policy configurable on a per-request basis.

## 0.0.7

* Upgrade `ffi` dependency.

## 0.0.6

* Make the number of simultaneous connections allowed to the same host
  configurable.
* Fixes
  [cupertino_http: Failure calling Dart_PostCObject_DL](https://github.com/dart-lang/http/issues/785).

## 0.0.5

* Add the ability to set network service type.
* Add the ability to control multipath TCP connections.
* Set `StreamedResponse.reasonPhrase` and `StreamedResponse.request`. 
  Fixes
  [cupertino_http: BaseResponse.request is null](https://github.com/dart-lang/http/issues/782).

## 0.0.4

* Add the ability to control caching policy.

## 0.0.3

* Follow the project style in the example app.
* Use `runWithClient` in the example app.
* Add another README example
 
## 0.0.2

* A single comment adjustment.

## 0.0.1

* Initial development release.
