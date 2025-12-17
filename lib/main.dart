import 'package:flutter/material.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:socket_io_client/socket_io_client.dart' as IO;

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const MyApp());
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return const MaterialApp(
      debugShowCheckedModeBanner: false,
      home: CallPage(),
    );
  }
}

enum CallState { idle, calling, incoming, inCall }

class CallPage extends StatefulWidget {
  const CallPage({super.key});

  @override
  State<CallPage> createState() => _CallPageState();
}

class _CallPageState extends State<CallPage> {
  final RTCVideoRenderer _localRenderer = RTCVideoRenderer();
  final RTCVideoRenderer _remoteRenderer = RTCVideoRenderer();

  IO.Socket? socket;
  RTCPeerConnection? _peerConnection;
  MediaStream? _localStream;

  CallState _callState = CallState.idle;
  RTCSessionDescription? _incomingOffer;

  final String roomId = "room-1";

  final Map<String, dynamic> rtcConfig = {
    'iceServers': [
      {'urls': 'stun:stun.l.google.com:19302'},
      {'urls': 'stun:stun1.l.google.com:19302'},
    ],
  };

  final Map<String, dynamic> offerSdpConstraints = {
    'mandatory': {'OfferToReceiveAudio': true, 'OfferToReceiveVideo': true},
  };

  @override
  void initState() {
    super.initState();
    _init();
  }

  Future<void> _init() async {
    await _localRenderer.initialize();
    await _remoteRenderer.initialize();
    await _startLocalMedia();
    _connectSocket();
  }

  // ================= SOCKET =================

  void _connectSocket() {
    socket = IO.io(
      'https://abdul-nondivergent-penny.ngrok-free.dev',
      IO.OptionBuilder().setTransports(['websocket']).build(),
    );

    socket!.connect();

    socket!.onConnect((_) {
      print('[SOCKET] Connected with ID: ${socket!.id}');
      print('[SOCKET] Joining room: $roomId');
      socket!.emit('join', roomId);
    });

    socket!.onDisconnect((_) {
      print('[SOCKET] Disconnected');
    });

    socket!.onConnectError((error) {
      print('[SOCKET] Connection error: $error');
    });

    socket!.onError((error) {
      print('[SOCKET] Error: $error');
    });

    // Listen for ANY event to debug
    socket!.onAny((event, data) {
      print('[SOCKET] Event received: $event, Data: $data');
    });

    socket!.on('incoming-call', (offer) {
      print('[CALL] Incoming call received!');
      print('[CALL] Offer data: $offer');
      _incomingOffer = RTCSessionDescription(offer['sdp'], offer['type']);
      setState(() => _callState = CallState.incoming);
    });

    socket!.on('call-rejected', (_) {
      print('[CALL] Call rejected');
      _endCall();
    });

    socket!.on('answer', (answer) async {
      print('[SIGNAL] Answer received');
      if (_peerConnection != null) {
        await _peerConnection!.setRemoteDescription(
          RTCSessionDescription(answer['sdp'], answer['type']),
        );
        setState(() => _callState = CallState.inCall);
      }
    });

    socket!.on('ice-candidate', (data) async {
      print('[ICE] Received ICE candidate data: $data');
      print('[ICE] Data type: ${data.runtimeType}');

      if (_peerConnection != null) {
        try {
          // Handle case where data might be just the candidate string
          if (data is String) {
            print('[ICE] Data is a string, skipping (malformed candidate)');
            return;
          }

          // Ensure data is a Map
          final candidateData = data is Map ? data : {};

          // Extract and convert sdpMLineIndex
          int? sdpMLineIndex;
          if (candidateData['sdpMLineIndex'] != null) {
            if (candidateData['sdpMLineIndex'] is int) {
              sdpMLineIndex = candidateData['sdpMLineIndex'];
            } else if (candidateData['sdpMLineIndex'] is String) {
              sdpMLineIndex = int.tryParse(candidateData['sdpMLineIndex']);
            }
          }
          sdpMLineIndex ??= 0;

          final candidate = candidateData['candidate']?.toString();
          final sdpMid = candidateData['sdpMid']?.toString();

          if (candidate != null) {
            await _peerConnection!.addCandidate(
              RTCIceCandidate(candidate, sdpMid, sdpMLineIndex),
            );
            print('[WebRTC] ICE candidate added successfully');
          } else {
            print('[ICE] Invalid candidate data - missing candidate field');
          }
        } catch (e) {
          print('[ERROR] Failed to add ICE candidate: $e');
          print('[ERROR] Problematic data: $data');
        }
      }
    });

    socket!.on('call-ended', (_) {
      print('[CALL] Remote user ended the call');
      _endCall();
    });
  }

  // ================= CALL ACTIONS =================

  Future<void> startCall() async {
    print('[CALL] Starting call to room: $roomId');
    print('[SOCKET] Socket connected: ${socket?.connected}');
    await _createPeer();
    final offer = await _peerConnection!.createOffer(offerSdpConstraints);
    await _peerConnection!.setLocalDescription(offer);

    print('[CALL] Emitting call-user event');
    socket!.emit('call-user', {'roomId': roomId, 'offer': offer.toMap()});

    setState(() => _callState = CallState.calling);
  }

  Future<void> acceptCall() async {
    print('[CALL] Accepted');
    await _createPeer();
    await _peerConnection!.setRemoteDescription(_incomingOffer!);

    final answer = await _peerConnection!.createAnswer(offerSdpConstraints);
    await _peerConnection!.setLocalDescription(answer);

    socket!.emit('answer', {'roomId': roomId, 'answer': answer.toMap()});

    _incomingOffer = null;
    setState(() => _callState = CallState.inCall);
  }

  void rejectCall() {
    print('[CALL] Rejected');
    socket!.emit('reject-call', roomId);
    _incomingOffer = null;
    setState(() => _callState = CallState.idle);
  }

  // ================= WEBRTC =================

  Future<void> _startLocalMedia() async {
    final Map<String, dynamic> mediaConstraints = {
      'audio': true,
      'video': {
        'mandatory': {
          'minWidth': '640',
          'minHeight': '480',
          'minFrameRate': '30',
        },
        'facingMode': 'user',
        'optional': [],
      },
    };

    _localStream = await navigator.mediaDevices.getUserMedia(mediaConstraints);
    _localRenderer.srcObject = _localStream;
    print(
      '[Media] Local stream started with ${_localStream!.getTracks().length} tracks',
    );
    setState(() {});
  }

  Future<void> _createPeer() async {
    if (_peerConnection != null) return;

    _peerConnection = await createPeerConnection(rtcConfig);

    // Handle incoming tracks - SET THIS FIRST before adding local tracks
    _peerConnection!.onTrack = (event) {
      print('[WebRTC] ===== Track received =====');
      print('[WebRTC] Track kind: ${event.track.kind}');
      print('[WebRTC] Track enabled: ${event.track.enabled}');
      print('[WebRTC] Track id: ${event.track.id}');
      print('[WebRTC] Streams count: ${event.streams.length}');

      if (event.streams.isNotEmpty) {
        final remoteStream = event.streams.first;
        print('[WebRTC] Stream ID: ${remoteStream.id}');
        print('[WebRTC] Stream tracks count: ${remoteStream.getTracks().length}');

        // Log each track in the remote stream
        remoteStream.getTracks().forEach((track) {
          print('[WebRTC] - Track: ${track.kind}, enabled: ${track.enabled}, id: ${track.id}');
        });

        // Always assign the stream (this ensures both audio and video are captured)
        print('[WebRTC] Assigning remote stream to renderer');
        _remoteRenderer.srcObject = remoteStream;
        print('[WebRTC] Current renderer srcObject: ${_remoteRenderer.srcObject != null}');

        // Force UI update after setting the stream
        if (mounted) {
          setState(() {
            _callState = CallState.inCall;
          });
          print('[WebRTC] UI updated - CallState set to inCall');
        }
      } else {
        print('[WebRTC] WARNING: No streams in track event!');
      }
    };

    // Add local tracks
    _localStream!.getTracks().forEach((track) {
      print('[WebRTC] Adding local track: ${track.kind}');
      _peerConnection!.addTrack(track, _localStream!);
    });

    // Handle ICE candidates
    _peerConnection!.onIceCandidate = (candidate) {
      if (candidate.candidate != null) {
        print('[WebRTC] Sending ICE candidate');
        socket!.emit('ice-candidate', {'roomId': roomId, ...candidate.toMap()});
      }
    };

    // Monitor connection state
    _peerConnection!.onConnectionState = (state) {
      print('[WebRTC] Connection state: $state');
      if (state == RTCPeerConnectionState.RTCPeerConnectionStateDisconnected ||
          state == RTCPeerConnectionState.RTCPeerConnectionStateFailed ||
          state == RTCPeerConnectionState.RTCPeerConnectionStateClosed) {
        _endCall();
      }
    };

    // Monitor ICE connection state
    _peerConnection!.onIceConnectionState = (state) {
      print('[WebRTC] ICE connection state: $state');
    };
  }

  void _endCall() {
    print('[CALL] Ended');
    socket?.emit('call-ended', roomId);
    _peerConnection?.close();
    _peerConnection = null;
    _remoteRenderer.srcObject = null;
    setState(() => _callState = CallState.idle);
  }

  @override
  void dispose() {
    socket?.dispose();
    _peerConnection?.close();
    _localStream?.dispose();
    _localRenderer.dispose();
    _remoteRenderer.dispose();
    super.dispose();
  }

  // ================= UI =================

  @override
  Widget build(BuildContext context) {
    // Debug print to check renderer state
    print('[UI] Building UI - CallState: $_callState, Remote stream: ${_remoteRenderer.srcObject != null}');

    return Scaffold(
      appBar: AppBar(
        title: const Text('Video Call'),
        backgroundColor: Colors.blueAccent,
      ),
      body: Stack(
        children: [
          // Background - Remote video (full screen)
          if (_callState == CallState.inCall &&
              _remoteRenderer.srcObject != null)
            Positioned.fill(
              child: Container(
                color: Colors.black,
                child: RTCVideoView(
                  _remoteRenderer,
                  objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitCover,
                  mirror: false,
                  filterQuality: FilterQuality.medium,
                ),
              ),
            )
          else
            Container(
              color: Colors.black87,
              child: Center(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    const Icon(
                      Icons.video_call,
                      size: 80,
                      color: Colors.white54,
                    ),
                    const SizedBox(height: 20),
                    Text(
                      _callState == CallState.calling
                          ? 'Calling...'
                          : _callState == CallState.inCall
                          ? 'Connecting video...'
                          : 'Ready to start a call',
                      style: const TextStyle(color: Colors.white, fontSize: 20),
                    ),
                  ],
                ),
              ),
            ),

          // Local video preview (Picture-in-Picture)
          Positioned(
            top: 20,
            right: 20,
            width: 120,
            height: 160,
            child: Container(
              decoration: BoxDecoration(
                border: Border.all(color: Colors.white, width: 2),
                borderRadius: BorderRadius.circular(12),
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(10),
                child: RTCVideoView(
                  _localRenderer,
                  mirror: true,
                  objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitCover,
                ),
              ),
            ),
          ),

          // Bottom controls
          Positioned(bottom: 40, left: 0, right: 0, child: _buildControls()),

          // Incoming call overlay
          if (_callState == CallState.incoming) _incomingCallOverlay(),
        ],
      ),
    );
  }

  Widget _buildControls() {
    return Center(
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          if (_callState == CallState.idle)
            FloatingActionButton.extended(
              onPressed: startCall,
              backgroundColor: Colors.green,
              icon: const Icon(Icons.call),
              label: const Text('Start Call'),
            ),

          if (_callState == CallState.inCall || _callState == CallState.calling)
            FloatingActionButton(
              onPressed: _endCall,
              backgroundColor: Colors.red,
              child: const Icon(Icons.call_end, size: 30),
            ),
        ],
      ),
    );
  }

  Widget _incomingCallOverlay() {
    return Container(
      color: Colors.black.withOpacity(0.8),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text(
              'Incoming Call',
              style: TextStyle(color: Colors.white, fontSize: 24),
            ),
            const SizedBox(height: 20),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: Colors.green,
                  ),
                  onPressed: acceptCall,
                  child: const Text('Accept'),
                ),
                const SizedBox(width: 20),
                ElevatedButton(
                  style: ElevatedButton.styleFrom(backgroundColor: Colors.red),
                  onPressed: rejectCall,
                  child: const Text('Reject'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
