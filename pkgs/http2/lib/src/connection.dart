// Copyright (c) 2015, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

import 'dart:async';
import 'dart:convert' show utf8;

import '../transport.dart';
import 'async_utils/async_utils.dart';
import 'connection_preface.dart';
import 'flowcontrol/connection_queues.dart';
import 'flowcontrol/queue_messages.dart';
import 'flowcontrol/window.dart';
import 'flowcontrol/window_handler.dart';
import 'frames/frame_defragmenter.dart';
import 'frames/frames.dart';
import 'hpack/hpack.dart';
import 'ping/ping_handler.dart';
import 'settings/settings.dart';
import 'streams/stream_handler.dart';
import 'sync_errors.dart';

class ConnectionState {
  /// The connection has been established, we're waiting for the settings frame
  /// of the remote end.
  static const int Initialized = 1;

  /// The connection has been established and is fully operational.
  static const int Operational = 2;

  /// The connection is no longer accepting new streams or creating new streams.
  static const int Finishing = 3;

  /// The connection has been terminated and cannot be used anymore.
  static const int Terminated = 4;

  /// Whether we actively were finishing the connection.
  static const int FinishingActive = 1;

  /// Whether we passively were finishing the connection.
  static const int FinishingPassive = 2;

  int state = Initialized;
  int finishingState = 0;

  ConnectionState();

  bool get isInitialized => state == ConnectionState.Initialized;

  bool get isOperational => state == ConnectionState.Operational;

  bool get isFinishing => state == ConnectionState.Finishing;

  bool get isTerminated => state == ConnectionState.Terminated;

  bool get activeFinishing =>
      state == Finishing && (finishingState & FinishingActive) != 0;

  bool get passiveFinishing =>
      state == Finishing && (finishingState & FinishingPassive) != 0;

  @override
  String toString() {
    var message = '';

    void add(bool condition, String flag) {
      if (condition) {
        if (message.isEmpty) {
          message = flag;
        } else {
          message = '$message/$flag';
        }
      }
    }

    add(isInitialized, 'Initialized');
    add(isOperational, 'IsOperational');
    add(isFinishing, 'IsFinishing');
    add(isTerminated, 'IsTerminated');
    add(activeFinishing, 'ActiveFinishing');
    add(passiveFinishing, 'PassiveFinishing');

    return message;
  }
}

abstract class Connection {
  /// The most control or empty frames (non-ACK or unsolicited-ACK `PING`,
  /// non-ACK `SETTINGS`, `PRIORITY`, unknown extension frames, and unpadded
  /// 0-byte `DATA` without `END_STREAM`) a peer may send at once, and the rate
  /// at which that allowance refills (RFC 9113 section 10.5, CVE-2019-9512,
  /// CVE-2019-9513, CVE-2019-9515, CVE-2019-9518).
  ///
  /// 10,000 burst and 330 per second match [nghttp2's][nghttp2]
  /// `NGHTTP2_DEFAULT_GLITCH_BURST` and `NGHTTP2_DEFAULT_GLITCH_RATE` (10x
  /// [StreamHandler.maxPeerStreamResetBurst] and
  /// [StreamHandler.peerStreamResetsPerSecond]); Envoy
  /// (`DEFAULT_MAX_OUTBOUND_FRAMES`) and Netty
  /// (`DEFAULT_MAX_QUEUED_CONTROL_FRAMES`) also cap frame floods at 10,000.
  ///
  /// [nghttp2]: https://github.com/nghttp2/nghttp2/blob/v1.71.0/lib/nghttp2_session.h#L106-L107
  static const maxControlFrameBurst = 10000;
  static const controlFramesPerSecond = 330;

  /// The settings the other end has acknowledged to use when communicating with
  /// us.
  final ActiveSettings acknowledgedSettings = ActiveSettings();

  /// The settings we have to obey communicating with the other side.
  final ActiveSettings peerSettings = ActiveSettings();

  /// Whether this connection is a client connection.
  final bool isClientConnection;

  /// Active state handler for this connection.
  ActiveStateHandler? onActiveStateChanged;

  final Completer<void> _onInitialPeerSettingsReceived = Completer<void>();

  final StreamController<int> _pingReceived = StreamController<int>();

  final StreamController<void> _frameReceived = StreamController<void>();

  /// Future which completes when the first SETTINGS frame is received from
  /// the peer.
  Future<void> get onInitialPeerSettingsReceived =>
      _onInitialPeerSettingsReceived.future;

  /// The HPack context for this connection.
  final HPackContext _hpackContext = HPackContext();

  /// The flow window for this connection of the peer.
  final Window _peerWindow = Window();

  /// The flow window for this connection of this end.
  final Window _localWindow = Window();

  /// Used for defragmenting PushPromise/Header frames.
  late final FrameDefragmenter _defragmenter;

  late final int? _maxInboundHeaderListSize;
  late final Duration? _inboundHeaderBlockTimeout;
  Timer? _inboundHeaderBlockTimer;

  /// The outgoing frames of this connection;
  late FrameWriter _frameWriter;

  /// A subscription of incoming [Frame]s.
  late StreamSubscription<Frame> _frameReaderSubscription;

  /// The incoming connection-level message queue.
  late ConnectionMessageQueueIn _incomingQueue;

  /// The outgoing connection-level message queue.
  late ConnectionMessageQueueOut _outgoingQueue;

  /// The ping handler used for making pings & handling remote pings.
  late PingHandler _pingHandler;

  /// The settings handler used for changing settings & for handling remote
  /// setting changes.
  late SettingsHandler _settingsHandler;

  /// The set of active streams this connection has.
  late StreamHandler _streams;

  /// The connection-level flow control window handler for outgoing messages.
  late OutgoingConnectionWindowHandler _connectionWindowHandler;

  /// The state of this connection.
  late ConnectionState _state;

  final _peerControlFrames = TokenBucket(
    maxControlFrameBurst,
    controlFramesPerSecond,
  );

  Connection(
    Stream<List<int>> incoming,
    StreamSink<List<int>> outgoing,
    Settings settings, {
    this.isClientConnection = true,
    int? maxStreamWindowSize,
  }) {
    _setupConnection(incoming, outgoing, settings, maxStreamWindowSize);
  }

  /// Runs all setup necessary before new streams can be created with the remote
  /// peer.
  void _setupConnection(
    Stream<List<int>> incoming,
    StreamSink<List<int>> outgoing,
    Settings settingsObject,
    int? maxStreamWindowSize,
  ) {
    _validateSettings(settingsObject);
    _maxInboundHeaderListSize = settingsObject.maxInboundHeaderListSize;
    _inboundHeaderBlockTimeout = settingsObject.inboundHeaderBlockTimeout;
    _defragmenter = FrameDefragmenter(
      maxHeaderBlockSize: settingsObject.maxInboundHeaderBlockSize,
      maxContinuationFrames: settingsObject.maxContinuationFramesPerBlock,
    );

    // Setup frame reading.
    var incomingFrames =
        FrameReader(
          incoming,
          acknowledgedSettings,
          onFieldBlockIncomplete: _startInboundHeaderBlockTimer,
          onFieldBlockEnd: _cancelInboundHeaderBlockTimer,
        ).startDecoding();
    _frameReaderSubscription = incomingFrames.listen(
      (Frame frame) {
        _catchProtocolErrors(() => _handleFrameImpl(frame));
      },
      onError: (error, stack) {
        _terminate(ErrorCode.CONNECT_ERROR, causedByTransportError: true);
      },
      onDone: () {
        // Ensure existing messages from lower levels are sent to the upper
        // levels before we terminate everything.
        _incomingQueue.forceDispatchIncomingMessages();
        _streams.forceDispatchIncomingMessages();

        _terminate(ErrorCode.CONNECT_ERROR, causedByTransportError: true);
      },
    );

    // Setup frame writing.
    _frameWriter = FrameWriter(
      _hpackContext.encoder,
      outgoing,
      peerSettings,
      onWindowUpdateDropped: _terminateForDroppedWindowUpdate,
    );
    _frameWriter.doneFuture.whenComplete(() {
      _terminate(ErrorCode.CONNECT_ERROR, causedByTransportError: true);
    });

    // Setup handlers.
    _settingsHandler = SettingsHandler(
      _hpackContext.encoder,
      _frameWriter,
      acknowledgedSettings,
      peerSettings,
    );
    _pingHandler = PingHandler(_frameWriter, _pingReceived);

    var settings = _decodeSettings(settingsObject);

    // A larger initial stream window and the frame size bound what this end
    // accepts from the moment they are sent, not from the peer's ACK: a peer
    // that has not read them yet sends within the defaults, which both still
    // allow, and one that has may already use them. Waiting for the ACK cost
    // every early response a round trip. A smaller stream window waits for the
    // ACK as before: a client may send on a stream before it has read the
    // server's SETTINGS (RFC 9113 section 3.4), with the default 65535 bytes.
    final streamWindowSize = settingsObject.streamWindowSize;
    if (streamWindowSize != null &&
        streamWindowSize >= acknowledgedSettings.initialWindowSize) {
      acknowledgedSettings.initialWindowSize = streamWindowSize;
    }
    final maxFrameSize = settingsObject.maxFrameSize;
    if (maxFrameSize != null) {
      acknowledgedSettings.maxFrameSize = maxFrameSize;
    }

    // Do the initial settings handshake (possibly with pushes disabled).
    _settingsHandler.changeSettings(settings).catchError((Object error) {
      // TODO: The [error] can contain sensitive information we now expose via
      // a [Goaway] frame. We should somehow ensure we're only sending useful
      // but non-sensitive information.
      _terminate(
        ErrorCode.PROTOCOL_ERROR,
        message: 'Failed to set initial settings (error: $error).',
      );
    });

    _settingsHandler.onInitialWindowSizeChange.listen((int difference) {
      _catchProtocolErrors(() {
        _streams.processInitialWindowSizeSettingChange(difference);
      });
    });

    // Setup the connection window handler, which keeps track of the
    // size of the outgoing connection window.
    _connectionWindowHandler = OutgoingConnectionWindowHandler(_peerWindow);

    var connectionWindowUpdater = IncomingWindowHandler.connection(
      _frameWriter,
      _localWindow,
    );

    // The connection window has no setting: grant a larger one with a
    // WINDOW_UPDATE on stream 0, after the preface and the SETTINGS above.
    final connectionWindowSize = settingsObject.connectionWindowSize;
    if (connectionWindowSize != null &&
        connectionWindowSize > _localWindow.size) {
      connectionWindowUpdater.raise(connectionWindowSize - _localWindow.size);
    }

    // Setup queues for outgoing/incoming messages on the connection level.
    _outgoingQueue = ConnectionMessageQueueOut(
      _connectionWindowHandler,
      _frameWriter,
    );
    _incomingQueue = ConnectionMessageQueueIn(
      connectionWindowUpdater,
      _catchProtocolErrors,
    );

    if (isClientConnection) {
      _streams = StreamHandler.client(
        _frameWriter,
        _incomingQueue,
        _outgoingQueue,
        _settingsHandler.peerSettings,
        _settingsHandler.acknowledgedSettings,
        _activeStateHandler,
        settingsObject.concurrentStreamLimit,
        settingsObject.maxPeerStreamLimitViolations,
        _terminateForPeerStreamLimitAbuse,
        settingsObject is ClientSettings && settingsObject.allowServerPushes,
        maxStreamWindowSize,
      );
    } else {
      _streams = StreamHandler.server(
        _frameWriter,
        _incomingQueue,
        _outgoingQueue,
        _settingsHandler.peerSettings,
        _settingsHandler.acknowledgedSettings,
        _activeStateHandler,
        settingsObject.concurrentStreamLimit,
        settingsObject.maxPeerStreamLimitViolations,
        _terminateForPeerStreamLimitAbuse,
        false,
      );
    }

    // NOTE: We're not waiting until initial settings have been exchanged
    // before we start using the connection (i.e. we don't wait for half a
    // round-trip-time).
    _state = ConnectionState();
  }

  List<Setting> _decodeSettings(Settings settings) {
    var settingsList = <Setting>[];

    // By default a endpoint can make an unlimited number of concurrent streams.
    var concurrentStreamLimit = settings.concurrentStreamLimit;
    if (concurrentStreamLimit != null) {
      settingsList.add(
        Setting(Setting.SETTINGS_MAX_CONCURRENT_STREAMS, concurrentStreamLimit),
      );
    }

    // By default the stream level flow control window is 64 KiB.
    var streamWindowSize = settings.streamWindowSize;
    if (streamWindowSize != null) {
      settingsList.add(
        Setting(Setting.SETTINGS_INITIAL_WINDOW_SIZE, streamWindowSize),
      );
    }

    // By default the largest frame payload is 16 KiB.
    var maxFrameSize = settings.maxFrameSize;
    if (maxFrameSize != null) {
      settingsList.add(Setting(Setting.SETTINGS_MAX_FRAME_SIZE, maxFrameSize));
    }

    final maxInboundHeaderListSize = settings.maxInboundHeaderListSize;
    if (maxInboundHeaderListSize != null) {
      settingsList.add(
        Setting(
          Setting.SETTINGS_MAX_HEADER_LIST_SIZE,
          maxInboundHeaderListSize,
        ),
      );
    }

    if (settings is ClientSettings) {
      // By default the server is allowed to do server pushes.
      if (!settings.allowServerPushes) {
        settingsList.add(Setting(Setting.SETTINGS_ENABLE_PUSH, 0));
      }
    } else if (settings is ServerSettings) {
      // No special server settings at the moment.
    } else {
      assert(false);
    }

    return settingsList;
  }

  /// Pings the remote peer (can e.g. be used for measuring latency).
  Future<void> ping() {
    return _pingHandler.ping().catchError((e, s) {
      return Future<void>.error(
        TransportException('The connection has been terminated.'),
      );
    }, test: (e) => e is TerminatedException);
  }

  /// Finishes this connection.
  Future<void> finish() {
    _finishing(active: true);

    // TODO: There is probably more we need to wait for.
    return _streams.done.whenComplete(
      () => Future.wait([
        _frameWriter.close(),
        _frameReaderSubscription.cancel(),
      ]),
    );
  }

  /// Terminates this connection forcefully.
  Future<void> terminate([int? errorCode, String? message]) {
    return _terminate(errorCode ?? ErrorCode.NO_ERROR, message: message);
  }

  void _activeStateHandler(bool isActive) =>
      onActiveStateChanged?.call(isActive);

  /// Invokes the passed in closure and catches any exceptions.
  void _catchProtocolErrors(void Function() fn) {
    try {
      fn();
    } on ProtocolException catch (error) {
      _terminate(ErrorCode.PROTOCOL_ERROR, message: '$error');
    } on ConnectionStreamClosedException catch (error) {
      _terminate(ErrorCode.STREAM_CLOSED, message: '$error');
    } on FlowControlException catch (error) {
      _terminate(ErrorCode.FLOW_CONTROL_ERROR, message: '$error');
    } on FrameSizeException catch (error) {
      _terminate(ErrorCode.FRAME_SIZE_ERROR, message: '$error');
    } on HeaderBlockProcessingException catch (error) {
      _terminate(ErrorCode.ENHANCE_YOUR_CALM, message: '$error');
    } on EnhanceYourCalmException catch (error) {
      _terminate(ErrorCode.ENHANCE_YOUR_CALM, message: '$error');
    } on HPackDecodingException catch (error) {
      _terminate(ErrorCode.COMPRESSION_ERROR, message: '$error');
    } on TerminatedException {
      // We tried to perform an action even though the connection was already
      // terminated.
      // TODO: Can this even happen and if so, how should we propagate this
      // error?
    } catch (error) {
      _terminate(ErrorCode.INTERNAL_ERROR, message: '$error');
    }
  }

  void _handleFrameImpl(Frame? frame) {
    // The first frame from the other side must be a [SettingsFrame], otherwise
    // we terminate the connection.
    final isInitialSettings = _state.isInitialized;
    if (isInitialSettings) {
      if (frame is! SettingsFrame) {
        _terminate(
          ErrorCode.PROTOCOL_ERROR,
          message: 'Expected to first receive a settings frame.',
        );
        return;
      }
      _state.state = ConnectionState.Operational;
      _onInitialPeerSettingsReceived.complete();
    }

    // RFC 9113 section 8.4: a client cannot push; servers must treat receipt
    // of a PUSH_PROMISE frame as a connection error of type PROTOCOL_ERROR
    // immediately, without buffering incomplete header fragments.
    if (!isClientConnection && frame is PushPromiseFrame) {
      throw ProtocolException(
        'Server received a PUSH_PROMISE frame from a client.',
      );
    }

    // Try to defragment [frame] if it is a Headers/PushPromise frame.
    frame = _defragmenter.tryDefragmentFrame(frame);
    if (frame == null) return;

    if (!isInitialSettings && _isRateLimitedControlOrEmptyFrame(frame)) {
      _takeControlFrameBudget();
    }

    // Try to decode headers if it's a Headers/PushPromise frame.
    // [This needs to be done even if the frames get ignored, since the entire
    //  connection shares one HPack compression context.]
    if (frame is HeadersFrame) {
      final result = _hpackContext.decoder.decodeWithLimit(
        frame.headerBlockFragment,
        maxHeaderListSize: _maxInboundHeaderListSize,
      );
      frame.decodedHeaders = result.headers;
      frame.decodedHeaderListSize = result.headerListSize;
      frame.headerListSizeExceeded = result.headerListSizeExceeded;
    } else if (frame is PushPromiseFrame) {
      final result = _hpackContext.decoder.decodeWithLimit(
        frame.headerBlockFragment,
        maxHeaderListSize: _maxInboundHeaderListSize,
      );
      frame.decodedHeaders = result.headers;
      frame.decodedHeaderListSize = result.headerListSize;
      frame.headerListSizeExceeded = result.headerListSizeExceeded;
    }
    if (_frameReceived.hasListener) {
      _frameReceived.add(null);
    }

    // Handle the frame as either a connection or a stream frame.
    if (frame.header.streamId == 0) {
      if (frame is SettingsFrame) {
        _settingsHandler.handleSettingsFrame(frame);
      } else if (frame is PingFrame) {
        if (!_pingHandler.processPingFrame(frame)) {
          _takeControlFrameBudget();
        }
      } else if (frame is WindowUpdateFrame) {
        _connectionWindowHandler.processWindowUpdate(frame);
      } else if (frame is GoawayFrame) {
        _streams.processGoawayFrame(frame);
        _finishing(active: false);
      } else if (frame is UnknownFrame) {
        // We can safely ignore these.
      } else {
        throw ProtocolException(
          'Cannot handle frame type ${frame.runtimeType} with stream-id 0.',
        );
      }
    } else if (frame is SettingsFrame ||
        frame is PingFrame ||
        frame is GoawayFrame) {
      // RFC 9113 sections 6.5, 6.7, and 6.8: SETTINGS, PING, and GOAWAY frames
      // always apply to the connection as a whole; a non-zero stream identifier
      // must be treated as a connection error of type PROTOCOL_ERROR.
      throw ProtocolException(
        'Cannot handle frame type ${frame.runtimeType} with non-zero '
        'stream-id ${frame.header.streamId}.',
      );
    } else {
      _streams.processStreamFrame(_state, frame);
    }
  }

  void _takeControlFrameBudget() {
    if (!_peerControlFrames.tryTake()) {
      // RFC 9113 section 10.5: "An endpoint MAY treat activity that is
      // suspicious as a connection error (Section 5.4.1) of type
      // ENHANCE_YOUR_CALM."
      throw EnhanceYourCalmException(
        'The peer sent more than $maxControlFrameBurst control or empty '
        'frames at once, or more than $controlFramesPerSecond per second.',
      );
    }
  }

  static bool _isRateLimitedControlOrEmptyFrame(Frame frame) =>
      (frame is PingFrame && !frame.hasAckFlag) ||
      (frame is SettingsFrame && !frame.hasAckFlag) ||
      frame is PriorityFrame ||
      frame is UnknownFrame ||
      (frame is DataFrame &&
          !frame.hasEndStreamFlag &&
          frame.flowControlledLength == 0);

  /// Starts the [Settings.inboundHeaderBlockTimeout] timer for the inbound
  /// field block the frame reader is waiting to complete, unless it is
  /// already running: reading more of the block does not extend it.
  ///
  /// The frame reader calls this only when its input ends inside a field
  /// block, so a field block that arrives in one chunk, the common case,
  /// never creates (and cancels) a [Timer].
  void _startInboundHeaderBlockTimer() {
    final timeout = _inboundHeaderBlockTimeout;
    if (timeout == null || _inboundHeaderBlockTimer != null) return;
    _inboundHeaderBlockTimer = Timer(timeout, () {
      _terminate(
        ErrorCode.ENHANCE_YOUR_CALM,
        message: 'Inbound field block was not completed within $timeout.',
      );
    });
  }

  void _cancelInboundHeaderBlockTimer() {
    _inboundHeaderBlockTimer?.cancel();
    _inboundHeaderBlockTimer = null;
  }

  void _terminateForPeerStreamLimitAbuse(String message) {
    _terminate(ErrorCode.ENHANCE_YOUR_CALM, message: message);
  }

  /// Terminates the connection because a WINDOW_UPDATE could not be queued:
  /// the peer does not read the replies to its frames (see
  /// [FrameWriter.writeWindowUpdate]).
  ///
  /// The frame writer calls this from wherever the WINDOW_UPDATE was due, also
  /// from the middle of handling a frame or of the application terminating a
  /// stream. So the connection is not terminated here but right after, in a
  /// microtask.
  void _terminateForDroppedWindowUpdate(EnhanceYourCalmException error) {
    scheduleMicrotask(() {
      _terminate(ErrorCode.ENHANCE_YOUR_CALM, message: '$error');
    });
  }

  static void _validateSettings(Settings settings) {
    void nonNegative(int? value, String name) {
      if (value != null && value < 0) {
        throw ArgumentError.value(value, name, 'must be >= 0');
      }
    }

    nonNegative(settings.concurrentStreamLimit, 'concurrentStreamLimit');
    nonNegative(
      settings.maxInboundHeaderBlockSize,
      'maxInboundHeaderBlockSize',
    );
    nonNegative(settings.maxInboundHeaderListSize, 'maxInboundHeaderListSize');
    nonNegative(
      settings.maxContinuationFramesPerBlock,
      'maxContinuationFramesPerBlock',
    );
    final timeout = settings.inboundHeaderBlockTimeout;
    if (timeout != null && timeout.isNegative) {
      throw ArgumentError.value(
        timeout,
        'inboundHeaderBlockTimeout',
        'must not be negative',
      );
    }
    final maxFrameSize = settings.maxFrameSize;
    if (maxFrameSize != null &&
        (maxFrameSize < (1 << 14) || maxFrameSize >= (1 << 24))) {
      throw ArgumentError.value(
        maxFrameSize,
        'maxFrameSize',
        'must be between 16384 and 16777215',
      );
    }
    final streamWindowSize = settings.streamWindowSize;
    if (streamWindowSize != null &&
        (streamWindowSize < 0 || streamWindowSize >= (1 << 31))) {
      throw ArgumentError.value(
        streamWindowSize,
        'streamWindowSize',
        'must be between 0 and 2147483647',
      );
    }
    final connectionWindowSize = settings.connectionWindowSize;
    if (connectionWindowSize != null &&
        (connectionWindowSize < 65535 || connectionWindowSize >= (1 << 31))) {
      throw ArgumentError.value(
        connectionWindowSize,
        'connectionWindowSize',
        'must be between 65535 and 2147483647',
      );
    }
    final violations = settings.maxPeerStreamLimitViolations;
    if (violations != null && violations < 1) {
      throw ArgumentError.value(
        violations,
        'maxPeerStreamLimitViolations',
        'must be >= 1',
      );
    }
  }

  void _finishing({bool active = true, String? message}) {
    // If this connection is already dead, we return.
    if (_state.isTerminated) return;

    // If this connection is already finishing, we make sure to store the
    // passive bit, since this information is used by [StreamHandler].
    //
    // Vice versa should not matter: If we started passively finishing, an
    // active finish should be a NOP.
    if (_state.isFinishing) {
      if (!active) _state.finishingState |= ConnectionState.FinishingPassive;
      return;
    }

    assert(_state.isInitialized || _state.isOperational);

    // If we are actively finishing this connection, we'll send a
    // GoawayFrame otherwise we'll just propagate the message.
    if (active) {
      _state.state = ConnectionState.Finishing;
      _state.finishingState |= ConnectionState.FinishingActive;

      _outgoingQueue.enqueueMessage(
        GoawayMessage(
          _streams.highestPeerInitiatedStream,
          ErrorCode.NO_ERROR,
          message != null ? utf8.encode(message) : [],
        ),
      );
    } else {
      _state.state = ConnectionState.Finishing;
      _state.finishingState |= ConnectionState.FinishingPassive;
    }

    _streams.startClosing();
  }

  /// Terminates this connection (if it is not already terminated).
  ///
  /// The returned future will never complete with an error.
  Future _terminate(
    int errorCode, {
    bool causedByTransportError = false,
    String? message,
  }) {
    // TODO: When do we complete here?
    if (_state.state != ConnectionState.Terminated) {
      _state.state = ConnectionState.Terminated;
      _cancelInboundHeaderBlockTimer();

      var cancelFuture = Future.sync(_frameReaderSubscription.cancel);
      if (!causedByTransportError) {
        _outgoingQueue.enqueueMessage(
          GoawayMessage(
            _streams.highestPeerInitiatedStream,
            errorCode,
            message != null ? utf8.encode(message) : [],
          ),
        );
      }
      var closeFuture = _frameWriter.close().catchError((e, s) {
        // We ignore any errors after writing to [GoawayFrame]
      });

      // Close all lower level handlers with an error message.
      // (e.g. if there is a pending connection.ping(), it's returned
      //  Future will complete with this error).
      var exception = TransportConnectionException(
        errorCode,
        'Connection is being forcefully terminated.',
      );

      // Close all streams & stream queues
      _streams.terminate(exception);

      // Close the connection queues
      _incomingQueue.terminate(exception);
      _outgoingQueue.terminate(exception);

      _pingHandler.terminate(exception);
      _settingsHandler.terminate(exception);

      return Future.wait([
        cancelFuture,
        closeFuture,
      ]).catchError((_) => const <void>[]);
    }
    return Future<void>.value();
  }
}

class ClientConnection extends Connection implements ClientTransportConnection {
  ClientConnection._(
    super.incoming,
    super.outgoing,
    super.settings, {
    super.maxStreamWindowSize,
  }) : super(isClientConnection: true);

  /// A client connection.
  ///
  /// If [maxStreamWindowSize] is larger than the settings' `streamWindowSize`,
  /// each stream's receive window starts at `streamWindowSize` and doubles
  /// whenever half of it has been consumed, up to [maxStreamWindowSize].
  factory ClientConnection(
    Stream<List<int>> incoming,
    StreamSink<List<int>> outgoing,
    ClientSettings clientSettings, {
    int? maxStreamWindowSize,
  }) {
    assert(
      maxStreamWindowSize == null ||
          maxStreamWindowSize <= Window.MAX_WINDOW_SIZE,
    );
    outgoing.add(CONNECTION_PREFACE);
    return ClientConnection._(
      incoming,
      outgoing,
      clientSettings,
      maxStreamWindowSize: maxStreamWindowSize,
    );
  }

  @override
  bool get isOpen =>
      !_state.isFinishing && !_state.isTerminated && _streams.canOpenStream;

  /// Whether this connection itself is still open (as opposed to merely at its
  /// concurrent stream limit).
  bool get isAlive =>
      !_state.isFinishing &&
      !_state.isTerminated &&
      !_streams.ranOutOfStreamIds;

  @override
  int? get peerMaxConcurrentStreams =>
      _settingsHandler.peerSettings.maxConcurrentStreams;

  @override
  ClientTransportStream makeRequest(
    List<Header> headers, {
    bool endStream = false,
  }) {
    if (_state.isFinishing) {
      throw StateError(
        'The http/2 connection is finishing and can therefore not be used to '
        'make new streams.',
      );
    } else if (_state.isTerminated) {
      throw StateError(
        'The http/2 connection is no longer active and can therefore not be '
        'used to make new streams.',
      );
    }
    var hStream = _streams.newStream(headers, endStream: endStream);
    if (_streams.ranOutOfStreamIds) {
      _finishing(active: true, message: 'Ran out of stream ids');
    }
    return hStream;
  }

  @override
  Stream<int> get onPingReceived => _pingReceived.stream;

  @override
  Stream<void> get onFrameReceived => _frameReceived.stream;
}

class ServerConnection extends Connection implements ServerTransportConnection {
  ServerConnection._(super.incoming, super.outgoing, super.settings)
    : super(isClientConnection: false);

  factory ServerConnection(
    Stream<List<int>> incoming,
    StreamSink<List<int>> outgoing,
    ServerSettings serverSettings,
  ) {
    var frameBytes = readConnectionPreface(incoming);
    return ServerConnection._(frameBytes, outgoing, serverSettings);
  }

  @override
  Stream<ServerTransportStream> get incomingStreams =>
      _streams.incomingStreams.cast<ServerTransportStream>();

  @override
  Stream<int> get onPingReceived => _pingReceived.stream;

  @override
  Stream<void> get onFrameReceived => _frameReceived.stream;
}
