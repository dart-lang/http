// Copyright (c) 2024, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

// To cause a request failure [with a suitable message] due to too many redirects,
// we need to throw an IOException. This cannot be done using Dart JNI bindings,
// which lead to a deadlock and eventually a `java.net.SocketTimeoutException`.
// https://github.com/dart-lang/native/issues/561

package com.example.ok_http

import okhttp3.Interceptor
import okhttp3.OkHttpClient
import okhttp3.Response
import java.io.IOException

/**
 * Callback interface utilized by the [RedirectInterceptor].
 *
 * Allows Dart code to operate upon the intermediate redirect responses.
 */
interface RedirectReceivedCallback {
    /**
     * Called once for each redirect hop that is about to be followed.
     *
     * Not called for the final non-redirect response, when `followRedirects`
     * is `false`, when the `Location` header is missing or unresolvable, or
     * when `maxRedirects` is exceeded.
     *
     * @param response The 3xx redirect response just received. Closed
     *   immediately after this callback returns.
     * @param location The resolved target URL for the next request.
     * @param method The HTTP method for the next request, after any RFC 9110
     *   method rewrite (for example, `"GET"` when a `302` redirects a `POST`).
     */
    fun onRedirectReceived(response: Response, location: String, method: String)
}


class RedirectInterceptor {
    companion object {

        /**
         * Adds a redirect interceptor to the OkHttpClient.Builder
         *
         * @param clientBuilder The `OkHttpClient.Builder` to add the interceptor to
         * @param maxRedirects The maximum number of redirects to follow
         * @param followRedirects Whether to follow redirects
         *
         * @return OkHttpClient.Builder
         */
        fun addRedirectInterceptor(
            clientBuilder: OkHttpClient.Builder,
            maxRedirects: Int,
            followRedirects: Boolean,
            redirectCallback: RedirectReceivedCallback,
        ): OkHttpClient.Builder {
            return clientBuilder.addInterceptor(Interceptor { chain ->
                var req = chain.request()
                var response = chain.proceed(req)
                var redirectCount = 0

                while (response.isRedirect && followRedirects) {
                    val location = response.header("Location") ?: break
                    // Don't follow redirects to unsupported or invalid URLs.
                    val newUrl = req.url.resolve(location) ?: break

                    if (redirectCount >= maxRedirects) {
                        response.close()
                        throw IOException("Redirect limit exceeded")
                    }

                    val builder = req.newBuilder().url(newUrl)
                    val code = response.code
                    val method = req.method
                    // 303 redirects non-GET/HEAD requests to GET; 301 and 302
                    // redirect POST to GET.
                    // See RFC 9110, 15.4.2-15.4.4:
                    // https://www.rfc-editor.org/rfc/rfc9110.html#section-15.4.2
                    if ((code == 303 && method != "GET" && method != "HEAD") ||
                        ((code == 301 || code == 302) && method == "POST")
                    ) {
                        builder.method("GET", null)
                        // Remove request body headers when dropping the request
                        // body.
                        // See RFC 9110, 15.4:
                        // https://www.rfc-editor.org/rfc/rfc9110.html#section-15.4-6.5
                        builder.removeHeader("Transfer-Encoding")
                        builder.removeHeader("Content-Length")
                        builder.removeHeader("Content-Type")
                        builder.removeHeader("Content-Encoding")
                        builder.removeHeader("Content-Language")
                        builder.removeHeader("Content-Location")
                    }

                    // Strip sensitive headers and Host when redirecting across
                    // origins.
                    // See RFC 9110, 4.3.1:
                    // https://www.rfc-editor.org/rfc/rfc9110.html#section-4.3.1
                    // See RFC 9110, 15.4:
                    // https://www.rfc-editor.org/rfc/rfc9110.html#section-15.4-6.3
                    // See RFC 6454, 4-5:
                    // https://www.rfc-editor.org/rfc/rfc6454.html#section-4
                    if (newUrl.scheme != req.url.scheme ||
                        newUrl.host != req.url.host ||
                        newUrl.port != req.url.port
                    ) {
                        builder.removeHeader("Authorization")
                        builder.removeHeader("Proxy-Authorization")
                        builder.removeHeader("Cookie")
                        builder.removeHeader("Cookie2")
                        builder.removeHeader("Host")
                    }

                    try {
                        req = builder.build()
                        redirectCallback.onRedirectReceived(
                            response,
                            newUrl.toString(),
                            req.method,
                        )
                    } finally {
                        response.close()
                    }

                    response = chain.proceed(req)
                    redirectCount++
                }

                response
            })
        }
    }
}
