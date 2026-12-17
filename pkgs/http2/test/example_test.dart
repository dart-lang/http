// Copyright (c) 2026, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

import 'package:test/test.dart';

import '../example/client_server.dart' as example;

void main() {
  test('the loopback example prints the server response', () async {
    await expectLater(example.main, prints('Hello, HTTP/2!\n'));
  });
}
