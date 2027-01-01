// Copyright (c) 2015, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

import 'package:checks/checks.dart';
import 'package:http2/src/flowcontrol/window.dart';
import 'package:http2/src/flowcontrol/window_handler.dart';
import 'package:http2/src/frames/frames.dart';
import 'package:http2/src/sync_errors.dart';
import 'package:mockito/mockito.dart';
import 'package:test/expect.dart' show expectAsync1;
import 'package:test/scaffolding.dart';

void main() {
  group('flowcontrol', () {
    void testAbstractOutgoingWindowHandler(
      AbstractOutgoingWindowHandler handler,
      Window window,
      int initialSize,
    ) {
      var sub = handler.positiveWindow.bufferEmptyEvents.listen(
        expectAsync1((_) {}, count: 0),
      );

      check(handler.peerWindowSize).equals(initialSize);
      check(window.size).equals(initialSize);

      // If we're sending data to the remote end, we need to subtract
      // the number of bytes from the outgoing connection (and stream) windows.
      handler.decreaseWindow(100);
      check(handler.peerWindowSize).equals(initialSize - 100);
      check(window.size).equals(initialSize - 100);

      // If we received a window update frame, the window should be increased
      // again.
      var frameHeader = FrameHeader(4, FrameType.WINDOW_UPDATE, 0, 0);
      handler.processWindowUpdate(WindowUpdateFrame(frameHeader, 100));
      check(handler.peerWindowSize).equals(initialSize);
      check(window.size).equals(initialSize);

      sub.cancel();

      // If we decrease the outgoing window size to 0 or below, and
      // increase it again, we expect to get an update event.
      check(handler.positiveWindow.wouldBuffer).isFalse;
      handler.decreaseWindow(window.size);
      check(handler.positiveWindow.wouldBuffer).isTrue;
      sub = handler.positiveWindow.bufferEmptyEvents.listen(
        expectAsync1((_) {
          check(handler.peerWindowSize).equals(1);
          check(window.size).equals(1);
        }),
      );

      // Now we trigger the 1 byte window increase
      handler.processWindowUpdate(WindowUpdateFrame(frameHeader, 1));
      sub.cancel();

      // If the remote end sends us [WindowUpdateFrame]s which increase it above
      // the maximum size, we throw a [FlowControlException].
      var frame = WindowUpdateFrame(frameHeader, Window.MAX_WINDOW_SIZE);
      check(
        () => handler.processWindowUpdate(frame),
      ).throws<FlowControlException>();
    }

    test('outgoing-connection-window-handler', () {
      var window = Window();
      var initialSize = window.size;
      var handler = OutgoingConnectionWindowHandler(window);

      testAbstractOutgoingWindowHandler(handler, window, initialSize);
    });

    test('outgoing-stream-window-handler', () {
      var window = Window();
      var initialSize = window.size;
      var handler = OutgoingStreamWindowHandler(window);

      testAbstractOutgoingWindowHandler(handler, window, initialSize);

      // Test stream specific functionality: If the connection window
      // gets increased/decreased via a [SettingsFrame], all stream
      // windows need to get updated as well.

      window = Window();
      initialSize = window.size;
      handler = OutgoingStreamWindowHandler(window);

      check(handler.positiveWindow.wouldBuffer).isFalse;
      final bufferEmpty = handler.positiveWindow.bufferEmptyEvents.listen(
        expectAsync1((_) {}, count: 0),
      );
      handler.processInitialWindowSizeSettingChange(-window.size);
      check(handler.positiveWindow.wouldBuffer).isTrue;
      check(handler.peerWindowSize).equals(0);
      check(window.size).equals(0);
      bufferEmpty.onData(expectAsync1((_) {}, count: 1));
      handler.processInitialWindowSizeSettingChange(1);
      check(handler.positiveWindow.wouldBuffer).isFalse;
      check(handler.peerWindowSize).equals(1);
      check(window.size).equals(1);

      check(
        () => handler.processInitialWindowSizeSettingChange(
          Window.MAX_WINDOW_SIZE + 1,
        ),
      ).throws<FlowControlException>();
    });

    test('incoming-window-handler', () {
      const STREAM_ID = 99;

      var fw = FrameWriterMock();
      var window = Window();
      var initialSize = window.size;
      var handler = IncomingWindowHandler.stream(fw, window, STREAM_ID);

      check(handler.localWindowSize).equals(initialSize);
      check(window.size).equals(initialSize);

      // If the remote end sends us now 100 bytes, it reduces the local
      // incoming window by 100 bytes. Once we handled these bytes, it,
      // will send a [WindowUpdateFrame] to the remote peer to ACK it.
      handler.gotData(100);
      check(handler.localWindowSize).equals(initialSize - 100);
      check(window.size).equals(initialSize - 100);

      // The data might sit in a queue. Once the user drains enough data of
      // the queue, we will start ACKing the data and the window becomes
      // positive again.
      handler.dataProcessed(100);
      check(handler.localWindowSize).equals(initialSize);
      check(window.size).equals(initialSize);
      verify(fw.writeWindowUpdate(100, streamId: STREAM_ID)).called(1);
      verifyNoMoreInteractions(fw);
    });

    test('incoming-window-handler-batches-from-twice-the-default', () {
      // Just above the default every frame is still acknowledged: holding
      // back half the window would leave the peer less than the default.
      var fw = FrameWriterMock();
      var handler = IncomingWindowHandler.stream(
        fw,
        Window(initialSize: 2 * 65535 - 1),
        1,
      );
      handler.gotData(100);
      handler.dataProcessed(100);
      verify(fw.writeWindowUpdate(100, streamId: 1)).called(1);

      // From twice the default, updates wait for half the window.
      fw = FrameWriterMock();
      handler = IncomingWindowHandler.stream(
        fw,
        Window(initialSize: 2 * 65535),
        1,
      );
      handler.gotData(65534);
      handler.dataProcessed(65534);
      verifyZeroInteractions(fw);
      handler.gotData(1);
      handler.dataProcessed(1);
      verify(fw.writeWindowUpdate(65535, streamId: 1)).called(1);
    });

    test('incoming-window-handler-empty-data', () {
      var fw = FrameWriterMock();
      var window = Window();
      var handler = IncomingWindowHandler.stream(fw, window, 99);

      // An empty DATA frame (e.g. END_STREAM on a reset stream) frees no
      // window; a WINDOW_UPDATE of 0 would be a PROTOCOL_ERROR.
      handler.dataProcessed(0);

      check(window.size).equals(Window().size);
      verifyZeroInteractions(fw);
    });
  });
}

class FrameWriterMock extends Mock implements FrameWriter {}
