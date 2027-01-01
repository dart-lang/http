// Copyright (c) 2015, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

import 'package:checks/checks.dart';
import 'package:http2/src/async_utils/async_utils.dart';
import 'package:http2/src/flowcontrol/queue_messages.dart';
import 'package:http2/src/flowcontrol/stream_queues.dart';
import 'package:http2/transport.dart';
import 'package:mockito/mockito.dart';
import 'package:test/expect.dart' show expectAsync0, expectAsync1, greaterThan;
import 'package:test/scaffolding.dart';

import 'mocks.mocks.dart';

void main() {
  group('flowcontrol', () {
    const STREAM_ID = 99;
    const BYTES = [1, 2, 3];

    group('stream-message-queue-out', () {
      test('window-big-enough', () {
        var connectionQueueMock = MockConnectionMessageQueueOut();
        when(connectionQueueMock.enqueueMessage(any)).thenReturn(null);
        var windowMock = MockOutgoingStreamWindowHandler();
        when(windowMock.positiveWindow).thenReturn(BufferIndicator());
        when(windowMock.decreaseWindow(any)).thenReturn(null);

        windowMock.positiveWindow.markUnBuffered();
        var queue = StreamMessageQueueOut(
          STREAM_ID,
          windowMock,
          connectionQueueMock,
        );

        check(queue.bufferIndicator.wouldBuffer).isFalse;
        check(queue.pendingMessages).equals(0);
        when(windowMock.peerWindowSize).thenReturn(BYTES.length);

        queue.enqueueMessage(DataMessage(STREAM_ID, BYTES, true));
        verify(windowMock.decreaseWindow(BYTES.length)).called(1);
        final capturedMessage = verify(
          connectionQueueMock.enqueueMessage(captureAny),
        ).captured.single;
        check(capturedMessage).isA<DataMessage>();
        var capturedDataMessage = capturedMessage as DataMessage;
        check(capturedDataMessage.bytes).deepEquals(BYTES);
        check(capturedDataMessage.endStream).isTrue;
      });

      test('window-smaller-than-necessary', () {
        var connectionQueueMock = MockConnectionMessageQueueOut();
        when(connectionQueueMock.enqueueMessage(any)).thenReturn(null);
        var windowMock = MockOutgoingStreamWindowHandler();
        when(windowMock.positiveWindow).thenReturn(BufferIndicator());
        when(windowMock.decreaseWindow(any)).thenReturn(null);
        windowMock.positiveWindow.markUnBuffered();
        var queue = StreamMessageQueueOut(
          STREAM_ID,
          windowMock,
          connectionQueueMock,
        );

        check(queue.bufferIndicator.wouldBuffer).isFalse;
        check(queue.pendingMessages).equals(0);

        // We set the window size fixed to 1, which means all the data messages
        // will get fragmented to 1 byte.
        when(windowMock.peerWindowSize).thenReturn(1);
        queue.enqueueMessage(DataMessage(STREAM_ID, BYTES, true));

        check(queue.pendingMessages).equals(0);
        verify(windowMock.decreaseWindow(1)).called(BYTES.length);
        final messages = verify(
          connectionQueueMock.enqueueMessage(captureAny),
        ).captured;
        check(messages).length.equals(BYTES.length);
        for (var counter = 0; counter < messages.length; counter++) {
          check(messages[counter]).isA<DataMessage>();
          var dataMessage = messages[counter] as DataMessage;
          check(
            dataMessage.bytes,
          ).deepEquals(BYTES.sublist(counter, counter + 1));
          check(dataMessage.endStream).equals(counter == BYTES.length - 1);
        }
        verify(windowMock.positiveWindow).called(greaterThan(0));
        verify(windowMock.peerWindowSize).called(greaterThan(0));
        verifyNoMoreInteractions(windowMock);
      });

      test('window-empty', () {
        var connectionQueueMock = MockConnectionMessageQueueOut();
        var windowMock = MockOutgoingStreamWindowHandler();
        when(windowMock.positiveWindow).thenReturn(BufferIndicator());
        windowMock.positiveWindow.markUnBuffered();
        var queue = StreamMessageQueueOut(
          STREAM_ID,
          windowMock,
          connectionQueueMock,
        );

        check(queue.bufferIndicator.wouldBuffer).isFalse;
        check(queue.pendingMessages).equals(0);

        when(windowMock.peerWindowSize).thenReturn(0);
        queue.enqueueMessage(DataMessage(STREAM_ID, BYTES, true));
        check(queue.bufferIndicator.wouldBuffer).isTrue;
        check(queue.pendingMessages).equals(1);
        verify(windowMock.positiveWindow).called(greaterThan(0));
        verify(windowMock.peerWindowSize).called(greaterThan(0));
        verifyNoMoreInteractions(windowMock);
        verifyZeroInteractions(connectionQueueMock);
      });
    });

    group('stream-message-queue-in', () {
      test('data-end-of-stream', () {
        var windowMock = MockIncomingWindowHandler();
        when(windowMock.dataProcessed(any)).thenReturn(null);
        var queue = StreamMessageQueueIn(windowMock);

        check(queue.pendingMessages).equals(0);
        queue.messages.listen(
          expectAsync1((StreamMessage message) {
            check(message).isA<DataStreamMessage>();

            var dataMessage = message as DataStreamMessage;
            check(dataMessage.bytes).deepEquals(BYTES);
          }),
          onDone: expectAsync0(() {}),
        );
        queue.enqueueMessage(DataMessage(STREAM_ID, BYTES, true));
        check(queue.bufferIndicator.wouldBuffer).isFalse;
        verify(windowMock.dataProcessed(BYTES.length)).called(1);
        verifyNoMoreInteractions(windowMock);
      });
    });

    test('data-end-of-stream--paused', () {
      const STREAM_ID = 99;
      final bytes = [1, 2, 3];

      var windowMock = MockIncomingWindowHandler();
      var queue = StreamMessageQueueIn(windowMock);

      var sub = queue.messages.listen(
        expectAsync1((_) {}, count: 0),
        onDone: expectAsync0(() {}, count: 0),
      );
      sub.pause();

      check(queue.pendingMessages).equals(0);
      queue.enqueueMessage(DataMessage(STREAM_ID, bytes, true));
      check(queue.pendingMessages).equals(1);
      check(queue.bufferIndicator.wouldBuffer).isTrue;
      verifyZeroInteractions(windowMock);
    });

    // TODO: Add tests for Headers/HeadersPush messages.
  });
}
