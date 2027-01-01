## 0.1.2-wip

- Fix `OkHttpWebSocket` sending compressed messages to servers that did not
  negotiate `permessage-deflate`, which caused them to close the connection.

## 0.1.1

- Update example to fetch and display scores of package:ok_http from pub.dev.
- Migrate to Built-in Kotlin to support AGP 9.
- Resolve Gradle 9 deprecations.
- Fix Android release mode crash due to missing OkHttp classes by explicitly keeping the classes that are consumed.
- `OkHttpClient` now receives an `OkHttpClientConfiguration` to configure the client on a per-call basis.
- `OkHttpClient` supports setting four types of timeouts: [`connectTimeout`](https://square.github.io/okhttp/5.x/okhttp/okhttp3/-ok-http-client/-builder/connect-timeout.html), [`readTimeout`](https://square.github.io/okhttp/5.x/okhttp/okhttp3/-ok-http-client/-builder/read-timeout.html), [`writeTimeout`](https://square.github.io/okhttp/5.x/okhttp/okhttp3/-ok-http-client/-builder/write-timeout.html), and [`callTimeout`](https://square.github.io/okhttp/5.x/okhttp/okhttp3/-ok-http-client/-builder/call-timeout.html), using the `OkHttpClientConfiguration`.
- Upgrade to `jni` 1.0.0
- Upgrade to `jnigen` 0.17.0
- `OKHttpClient` supports client certificates.
- Support `package:web_socket` 1.0.0.
- Set `minSdk=24`.
- Add a missing call to `TrustManagerFactory.init`.
- Fix a `NetworkOnMainThreadException` thrown by `OkHttpClient.close()` after
  making HTTPS requests on some Android versions.
- Send close code `1000` instead of abruptly canceling the connection when
  `OkHttpWebSocket.close()` is called without a close code.
- Report close code `1007` when a received WebSocket close reason contains
  `U+FFFD` (indicating malformed UTF-8).
- Resolve relative and scheme-relative `Location` headers on redirects, update
  the request method and drop body headers on `301`/`302`/`303` redirects per
  RFC 9110, and strip sensitive headers (`Authorization`,
  `Proxy-Authorization`, `Cookie`, `Cookie2`, and `Host`) on cross-origin
  redirects.
- Record the resolved redirect URL and redirected HTTP method in
  `HttpProfileRedirectData`.

## 0.1.0

- Implementation of [`BaseClient`](https://pub.dev/documentation/http/latest/http/BaseClient-class.html) and `send()` method using [`enqueue()` API](https://square.github.io/okhttp/5.x/okhttp/okhttp3/-call/enqueue.html)
- `ok_http` can now send asynchronous requests and stream response bodies.
- Add [DevTools Network View](https://docs.flutter.dev/tools/devtools/network) support.
- WebSockets support is now available in the `ok_http` package. Wraps around the OkHttp [WebSocket API](https://square.github.io/okhttp/5.x/okhttp/okhttp3/-web-socket/index.html).
