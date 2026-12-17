// Copyright (c) 2015, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

import 'package:checks/checks.dart';
import 'package:http2/src/frames/frame_defragmenter.dart';
import 'package:http2/src/frames/frames.dart';
import 'package:http2/src/sync_errors.dart';
import 'package:test/scaffolding.dart';

void main() {
  group('frames', () {
    group('frame-defragmenter', () {
      UnknownFrame unknownFrame() {
        return UnknownFrame(FrameHeader(0, 0, 0, 1), []);
      }

      HeadersFrame headersFrame(
        List<int> data, {
        bool fragmented = false,
        int streamId = 1,
      }) {
        var flags = fragmented ? 0 : HeadersFrame.FLAG_END_HEADERS;
        var header = FrameHeader(
          data.length,
          FrameType.HEADERS,
          flags,
          streamId,
        );
        return HeadersFrame(header, 0, false, null, null, data);
      }

      PushPromiseFrame pushPromiseFrame(
        List<int> data, {
        bool fragmented = false,
        int streamId = 1,
      }) {
        var flags = fragmented ? 0 : HeadersFrame.FLAG_END_HEADERS;
        var header = FrameHeader(
          data.length,
          FrameType.PUSH_PROMISE,
          flags,
          streamId,
        );
        return PushPromiseFrame(header, 0, 44, data);
      }

      ContinuationFrame continuationFrame(
        List<int> data, {
        bool fragmented = false,
        int streamId = 1,
      }) {
        var flags = fragmented ? 0 : ContinuationFrame.FLAG_END_HEADERS;
        var header = FrameHeader(
          data.length,
          FrameType.CONTINUATION,
          flags,
          streamId,
        );
        return ContinuationFrame(header, data);
      }

      test('unknown-frame', () {
        var defrag = FrameDefragmenter();
        check(defrag.tryDefragmentFrame(unknownFrame())).isA<UnknownFrame>();
      });

      test('fragmented-headers-frame', () {
        var defrag = FrameDefragmenter();

        var f1 = headersFrame([1, 2, 3], fragmented: true);
        var f2 = continuationFrame([4, 5, 6], fragmented: true);
        var f3 = continuationFrame([7, 8, 9], fragmented: false);

        check(defrag.tryDefragmentFrame(f1)).isNull;
        check(defrag.tryDefragmentFrame(f2)).isNull;
        var h = defrag.tryDefragmentFrame(f3) as HeadersFrame;
        check(h.hasEndHeadersFlag).isTrue;
        check(h.hasEndStreamFlag).isFalse;
        check(h.hasPaddedFlag).isFalse;
        check(h.padLength).equals(0);
        check(h.headerBlockFragment).deepEquals([1, 2, 3, 4, 5, 6, 7, 8, 9]);
      });

      test('fragmented-push-promise-frame', () {
        var defrag = FrameDefragmenter();

        var f1 = pushPromiseFrame([1, 2, 3], fragmented: true);
        var f2 = continuationFrame([4, 5, 6], fragmented: true);
        var f3 = continuationFrame([7, 8, 9], fragmented: false);

        check(defrag.tryDefragmentFrame(f1)).isNull;
        check(defrag.tryDefragmentFrame(f2)).isNull;
        var h = defrag.tryDefragmentFrame(f3) as PushPromiseFrame;
        check(h.hasEndHeadersFlag).isTrue;
        check(h.hasPaddedFlag).isFalse;
        check(h.padLength).equals(0);
        check(h.headerBlockFragment).deepEquals([1, 2, 3, 4, 5, 6, 7, 8, 9]);
      });

      test('fragmented-headers-frame--wrong-id', () {
        var defrag = FrameDefragmenter();

        var f1 = headersFrame([1, 2, 3], fragmented: true, streamId: 1);
        var f2 = continuationFrame([4, 5, 6], fragmented: true, streamId: 2);

        check(defrag.tryDefragmentFrame(f1)).isNull;
        check(() => defrag.tryDefragmentFrame(f2)).throws<ProtocolException>();
      });

      test('fragmented-push-promise-frame', () {
        var defrag = FrameDefragmenter();

        var f1 = pushPromiseFrame([1, 2, 3], fragmented: true, streamId: 1);
        var f2 = continuationFrame([4, 5, 6], fragmented: true, streamId: 2);

        check(defrag.tryDefragmentFrame(f1)).isNull;
        check(() => defrag.tryDefragmentFrame(f2)).throws<ProtocolException>();
      });

      test('fragmented-headers-frame--no-continuation-frame', () {
        var defrag = FrameDefragmenter();

        var f1 = headersFrame([1, 2, 3], fragmented: true);
        var f2 = unknownFrame();

        check(defrag.tryDefragmentFrame(f1)).isNull;
        check(() => defrag.tryDefragmentFrame(f2)).throws<ProtocolException>();
      });

      test('fragmented-push-promise-no-continuation-frame', () {
        var defrag = FrameDefragmenter();

        var f1 = pushPromiseFrame([1, 2, 3], fragmented: true);
        var f2 = unknownFrame();

        check(defrag.tryDefragmentFrame(f1)).isNull;
        check(() => defrag.tryDefragmentFrame(f2)).throws<ProtocolException>();
      });

      test('push-without-headres-or-push-promise-frame', () {
        var defrag = FrameDefragmenter();

        var f1 = continuationFrame([4, 5, 6], fragmented: true, streamId: 1);
        check(defrag.tryDefragmentFrame(f1)).equals(f1);
      });

      test('allows a compressed field block at the exact byte limit', () {
        var defrag = FrameDefragmenter(maxHeaderBlockSize: 6);

        check(
          defrag.tryDefragmentFrame(headersFrame([1, 2, 3, 4, 5, 6])),
        ).isA<HeadersFrame>();
      });

      test('rejects a compressed field block one byte over the limit', () {
        var defrag = FrameDefragmenter(maxHeaderBlockSize: 5);

        check(
          () => defrag.tryDefragmentFrame(headersFrame([1, 2, 3, 4, 5, 6])),
        ).throws<HeaderBlockProcessingException>();
      });

      test('enforces the byte limit while receiving continuations', () {
        var defrag = FrameDefragmenter(maxHeaderBlockSize: 6);

        check(
          defrag.tryDefragmentFrame(headersFrame([1, 2, 3], fragmented: true)),
        ).isNull;
        check(
          defrag.tryDefragmentFrame(
            continuationFrame([4, 5, 6], fragmented: true),
          ),
        ).isNull;
        check(
          () => defrag.tryDefragmentFrame(continuationFrame([7])),
        ).throws<HeaderBlockProcessingException>();
        check(defrag.isDefragmenting).isFalse;
      });

      test('enforces the continuation frame count', () {
        var defrag = FrameDefragmenter(maxContinuationFrames: 2);

        check(
          defrag.tryDefragmentFrame(headersFrame([1], fragmented: true)),
        ).isNull;
        check(
          defrag.tryDefragmentFrame(continuationFrame([2], fragmented: true)),
        ).isNull;
        check(
          defrag.tryDefragmentFrame(continuationFrame([3], fragmented: true)),
        ).isNull;
        check(
          () => defrag.tryDefragmentFrame(continuationFrame([4])),
        ).throws<HeaderBlockProcessingException>();
      });

      test('combines many small continuations once at completion', () {
        var defrag = FrameDefragmenter(
          maxHeaderBlockSize: 65,
          maxContinuationFrames: 64,
        );
        check(
          defrag.tryDefragmentFrame(headersFrame([0], fragmented: true)),
        ).isNull;
        for (var i = 1; i < 64; i++) {
          check(
            defrag.tryDefragmentFrame(continuationFrame([i], fragmented: true)),
          ).isNull;
        }
        final result =
            defrag.tryDefragmentFrame(continuationFrame([64])) as HeadersFrame;

        check(
          result.headerBlockFragment,
        ).deepEquals(List<int>.generate(65, (i) => i));
      });
    });
  });
}
