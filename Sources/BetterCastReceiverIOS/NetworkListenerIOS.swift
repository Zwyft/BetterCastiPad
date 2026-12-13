#if canImport(UIKit)
import Foundation
import UIKit
import Network
import CoreMedia

protocol NetworkListenerDelegate: AnyObject {
    func networkListener(_ listener: NetworkListenerIOS, didUpdateStatus status: String)
    func networkListener(_ listener: NetworkListenerIOS, didReceiveInput event: InputEvent) // If we were receiving input
    /// Called whenever the discovered Mac-sender list changes. Optional.
    func networkListener(_ listener: NetworkListenerIOS, didUpdateDiscoveredSenders senders: [DiscoveredSender])
    /// Called when the last sender connection has gone away. Optional.
    func networkListenerDidDisconnect(_ listener: NetworkListenerIOS)
}

extension NetworkListenerDelegate {
    func networkListener(_ listener: NetworkListenerIOS, didUpdateDiscoveredSenders senders: [DiscoveredSender]) {}
    func networkListenerDidDisconnect(_ listener: NetworkListenerIOS) {}
}

/// A Mac sender discovered via Bonjour (`_bettercast-sender._tcp`).
struct DiscoveredSender: Equatable {
    let name: String
    let endpoint: NWEndpoint
    static func == (lhs: DiscoveredSender, rhs: DiscoveredSender) -> Bool {
        return lhs.name == rhs.name
    }
}

class NetworkListenerIOS {
    weak var delegate: NetworkListenerDelegate?
    
    /// Seconds before the TCP listener is rebuilt. Grows on each failure so a listen
    /// problem does not re-register the Bonjour name every second.
    private var tcpRestartDelay: TimeInterval = 1

    private var tcpListener: NWListener?       // Wi-Fi — reachable by all devices
    private var tcpP2PListener: NWListener?    // AWDL — low-latency for Apple devices
    private var udpListener: NWListener?

    /// Bumped whenever the listeners are replaced. `NWListener.cancel()` is asynchronous
    /// and the old listener still reports `.cancelled`/`.failed` afterwards; without this,
    /// a late event from an old listener could cancel the fresh one that replaced it.
    private var listenerGeneration = 0
    
    private var connectedClients: [NWConnection] = []
    
    // Dependencies
    weak var videoDecoder: VideoDecoder?
    weak var videoRenderer: VideoRendererIOS?
    private var audioPlayer: AudioPlayerIOS?
    
    private let networkQueue = DispatchQueue(label: "com.bettercast.network.ios", qos: .userInteractive)
    
    // UDP Reassembly
    private var udpBuffer: [UInt32: (total: Int, chunks: [UInt16: Data], time: Date)] = [:]
    private let udpLock = NSLock()
    private var lastDecodedFrameId: UInt32 = 0
    private var lastKeyframeRequest = Date.distantPast
    
    // Stats
    private var udpPacketsReceived = 0

    /// Connections that have delivered at least one frame. A socket that connects and
    /// sends nothing (a port probe, a sender that crashed on start) is dropped after a
    /// few seconds instead of leaving the video screen up forever.
    private var connectionsWithMedia: Set<ObjectIdentifier> = []
    
    // Heartbeat
    private var heartbeatTimer: Timer?

    // Browser for discovering Mac senders that are accepting iOS-initiated connections
    // NWBrowser is iOS 13+. Stored as AnyObject so this class still compiles at the
    // iOS 12 deployment target; sender discovery is gated behind #available below.
    private var senderBrowser: AnyObject?
    private(set) var discoveredSenders: [DiscoveredSender] = []

    // AWDL interface cache (mirrors Mac sender). Populated by NWPathMonitor; pinned on
    // outbound dials so iOS uses AWDL P2P instead of Wi-Fi LAN when both are available.
    private var pathMonitor: NWPathMonitor?
    private var cachedAWDLInterface: NWInterface?

    // Last sender we successfully dialed — used to re-establish the link when the user
    // toggles audio in Settings.
    private var lastDialedSender: DiscoveredSender?

    // Currently active dial-out connection (separate from accepted clients so we can
    // cancel it cleanly during reconnect).
    private var activeDialConnection: NWConnection?
    private var awdlDialFallbackTimer: DispatchSourceTimer?

    /// Set false to drop audio payloads (`0x02`) at the framing layer. Toggleable from Settings.
    /// Defaults to whatever was persisted last; new installs default to enabled.
    var audioEnabled: Bool = {
        if UserDefaults.standard.object(forKey: "audioEnabled") == nil { return true }
        return UserDefaults.standard.bool(forKey: "audioEnabled")
    }()

    init() {}

    func setup(decoder: VideoDecoder, renderer: VideoRendererIOS) {
        self.videoDecoder = decoder
        self.videoRenderer = renderer
        self.audioPlayer = AudioPlayerIOS()
        decoder.delegate = self
    }

    func start() {
        startPathMonitor()
        startTCP()
        startUDP()
        startHeartbeat()
        // Sender discovery (NWBrowser) is iOS 13+. On iOS 12 the receiver still listens
        // and accepts connections from the Mac (NWListener) — it just can't browse for senders.
        if #available(iOS 13.0, *) {
            startSenderBrowser()
        }
    }

    /// Watch for the AWDL pseudo-interface so we can pin outbound dials to it (same
    /// trick the Mac sender uses in BetterCastSenderApp.swift:2520+).
    private func startPathMonitor() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self = self else { return }
            for interface in path.availableInterfaces {
                if interface.name.contains("awdl") || interface.name.contains("llw") {
                    let wasNil = (self.cachedAWDLInterface == nil)
                    self.cachedAWDLInterface = interface
                    if wasNil {
                        LogManager.shared.log("ReceiverIOS: Cached AWDL interface \(interface.name) for P2P dial-out")
                    }
                    return
                }
            }
        }
        monitor.start(queue: networkQueue)
        self.pathMonitor = monitor
    }

    /// Bonjour service type advertised by Mac senders accepting iOS-initiated connections.
    /// Inlined here because Constants.swift isn't part of the Xcode project for this target.
    private static let senderInviteServiceType = "_bettercast-sender._tcp"

    /// Browse for Mac senders advertising `_bettercast-sender._tcp` on the local network
    /// (and over AWDL for iPhone↔Mac). The discovered list is mirrored on the delegate.
    @available(iOS 13.0, *)
    private func startSenderBrowser() {
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = true

        let browser = NWBrowser(
            for: .bonjour(type: NetworkListenerIOS.senderInviteServiceType, domain: nil),
            using: parameters
        )

        browser.stateUpdateHandler = { (state: NWBrowser.State) in
            switch state {
            case .ready:
                LogManager.shared.log("ReceiverIOS: Browsing for \(NetworkListenerIOS.senderInviteServiceType)")
            case .failed(let error):
                LogManager.shared.log("ReceiverIOS: Sender browser failed \(error)")
            default: break
            }
        }

        browser.browseResultsChangedHandler = { [weak self] (results: Set<NWBrowser.Result>, _: Set<NWBrowser.Result.Change>) in
            guard let self = self else { return }
            let senders: [DiscoveredSender] = results.compactMap { result in
                if case .service(let name, _, _, _) = result.endpoint {
                    return DiscoveredSender(name: name, endpoint: result.endpoint)
                }
                return nil
            }
            DispatchQueue.main.async {
                self.discoveredSenders = senders
                self.delegate?.networkListener(self, didUpdateDiscoveredSenders: senders)
            }
        }

        browser.start(queue: networkQueue)
        self.senderBrowser = browser
    }

    /// Dial out to a discovered Mac sender. The Mac side accepts the socket, builds a
    /// ConnectionPipeline, and starts streaming through this same socket (data direction
    /// stays Mac → iOS). We just hand the connection off to the existing receive flow.
    ///
    /// When an AWDL interface is cached, the first attempt pins to it (mirroring the Mac
    /// sender's behaviour for outbound calls to Apple receivers). A 4s fallback timer
    /// retries without the pin if the P2P attempt doesn't reach `.ready`.
    func connectToSender(_ sender: DiscoveredSender) {
        lastDialedSender = sender
        cancelActiveDial()
        dial(sender, preferP2P: cachedAWDLInterface != nil)
    }

    private func dial(_ sender: DiscoveredSender, preferP2P: Bool) {
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = true
        if let tcp = parameters.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.enableKeepalive = true
            tcp.noDelay = true
        }

        let pathLabel: String
        if preferP2P, let awdl = cachedAWDLInterface {
            parameters.requiredInterface = awdl
            pathLabel = "P2P/AWDL(\(awdl.name))"
        } else {
            pathLabel = "default"
        }

        let connection = NWConnection(to: sender.endpoint, using: parameters)
        activeDialConnection = connection
        LogManager.shared.log("ReceiverIOS: Dialing \(sender.name) via \(pathLabel)")
        DispatchQueue.main.async {
            self.delegate?.networkListener(self, didUpdateStatus: "Connecting to \(sender.name) (\(pathLabel))...")
        }

        if preferP2P {
            scheduleAWDLFallback(for: sender, connection: connection)
        }

        handleNewConnection(connection, type: "TCP")
    }

    private func scheduleAWDLFallback(for sender: DiscoveredSender, connection: NWConnection) {
        awdlDialFallbackTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: networkQueue)
        timer.schedule(deadline: .now() + 4.0)
        timer.setEventHandler { [weak self] in
            guard let self = self else { return }
            guard self.activeDialConnection === connection else { return }
            if connection.state != .ready {
                LogManager.shared.log("ReceiverIOS: AWDL dial not ready after 4s — falling back to default routing")
                connection.cancel()
                self.dial(sender, preferP2P: false)
            }
        }
        timer.resume()
        awdlDialFallbackTimer = timer
    }

    /// Send a one-shot hello with the device's friendly name. The Mac sender uses this
    /// to look up the matching `_bettercast._tcp` service in its browse list and
    /// re-dial via that endpoint, getting both proper naming and AWDL routing.
    private func sendDeviceHello(on connection: NWConnection) {
        let name = (UserDefaults.standard.string(forKey: "customDeviceName")?
            .trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? UIDevice.current.name
        let hello = InputEvent(type: .command, keyCode: 770, deviceName: name)
        guard let data = try? JSONEncoder().encode(hello) else { return }
        var packet = Data()
        var length32 = UInt32(data.count).bigEndian
        packet.append(Data(bytes: &length32, count: 4))
        packet.append(data)
        connection.send(content: packet, completion: .contentProcessed { _ in
            LogManager.shared.log("ReceiverIOS: Sent device hello '\(name)' to Mac")
        })
    }

    private func cancelActiveDial() {
        awdlDialFallbackTimer?.cancel()
        awdlDialFallbackTimer = nil
        if let conn = activeDialConnection {
            conn.cancel()
            activeDialConnection = nil
        }
    }

    /// Persist + apply the audio-enabled flag. If we previously dialed a sender, drop
    /// the current connections and re-dial so the link is cleanly re-established with
    /// the new setting. Otherwise just drop the accepted Mac→iOS connections and let
    /// the Mac's heartbeat reconnect.
    func setAudioEnabled(_ enabled: Bool) {
        guard audioEnabled != enabled else { return }
        audioEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "audioEnabled")
        LogManager.shared.log("ReceiverIOS: Audio \(enabled ? "enabled" : "disabled") — reconnecting")
        reconnect()
    }

    /// Drop every active client + dial, clear the remembered sender, and put us
    /// back in "waiting" state. Used by the Settings "Disconnect" action.
    func disconnect() {
        cancelActiveDial()
        let toCancel = connectedClients
        connectedClients.removeAll()
        connectionsWithMedia.removeAll()
        connectionFormat.removeAll()
        for conn in toCancel {
            conn.cancel()
        }
        lastDialedSender = nil
        LogManager.shared.log("ReceiverIOS: Disconnected by user")
        DispatchQueue.main.async {
            self.delegate?.networkListener(self, didUpdateStatus: "Waiting for Sender...")
        }
    }

    /// Re-register the Bonjour services after the device name changes.
    ///
    /// The advertised name is fixed when a listener starts, so the old code asked the user
    /// to restart the app. Cancelling and rebuilding the listeners applies the name at
    /// once; established streams keep their connections.
    func applyDeviceNameChange() {
        networkQueue.async { [weak self] in
            guard let self = self else { return }
            self.listenerGeneration += 1
            let generation = self.listenerGeneration

            // Detach the current listeners before cancelling them. Their state handlers
            // fire later (cancellation is asynchronous), and the identity check in
            // handleListenerState drops those events once the fields are nil.
            let oldTCP = self.tcpListener
            let oldP2P = self.tcpP2PListener
            let oldUDP = self.udpListener
            self.tcpListener = nil
            self.tcpP2PListener = nil
            self.udpListener = nil
            oldTCP?.cancel()
            oldP2P?.cancel()
            oldUDP?.cancel()

            let name = UserDefaults.standard.string(forKey: "customDeviceName") ?? UIDevice.current.name
            LogManager.shared.log("ReceiverIOS: Re-advertising as '\(name)'")

            // Rebuild after the old sockets had time to release port 51820, or the fixed
            // port is still busy and the new listener would fall back to a random one.
            self.networkQueue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self = self, self.listenerGeneration == generation else { return }
                self.startTCP()
                self.startUDP()
            }
        }
    }

    private func reconnect() {
        cancelActiveDial()
        let toCancel = connectedClients
        connectedClients.removeAll()
        connectionsWithMedia.removeAll()
        connectionFormat.removeAll()
        for conn in toCancel {
            conn.cancel()
        }
        if let sender = lastDialedSender {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self = self else { return }
                self.connectToSender(sender)
            }
        }
    }
    
    private func startTCP() {
        // Use custom name from settings, fall back to system device name
        let deviceName = UserDefaults.standard.string(forKey: "customDeviceName")
            ?? UIDevice.current.name

        // 1. Wi-Fi listener — reachable by ALL devices (Windows, Linux, Android, Mac)
        do {
            let tcpOptions = NWProtocolTCP.Options()
            tcpOptions.enableKeepalive = true
            tcpOptions.noDelay = true
            let parameters = NWParameters(tls: nil, tcp: tcpOptions)
            parameters.serviceClass = .interactiveVideo

            // Try preferred port first for consistency with Mac/Windows receivers
            var listener: NWListener
            do {
                listener = try NWListener(using: parameters, on: 51820)
            } catch {
                LogManager.shared.log("ReceiverIOS (TCP): Port 51820 unavailable, using system-assigned port")
                listener = try NWListener(using: parameters)
            }
            listener.service = NWListener.Service(name: deviceName, type: "_bettercast._tcp")

            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let listener = listener else { return }
                self?.handleListenerState(state, type: "TCP", listener: listener)
            }
            listener.newConnectionHandler = { [weak self] connection in
                LogManager.shared.log("ReceiverIOS (TCP): New connection from \(connection.endpoint)")
                self?.handleNewConnection(connection, type: "TCP")
            }

            listener.start(queue: networkQueue)
            self.tcpListener = listener
        } catch {
            LogManager.shared.log("ReceiverIOS (TCP): Error \(error)")
        }

        // 2. AWDL/P2P listener — low-latency direct link for Apple devices (Mac sender)
        //    Uses dynamic port (Apple devices resolve via Bonjour, don't need fixed port)
        do {
            let tcpOptions = NWProtocolTCP.Options()
            tcpOptions.enableKeepalive = true
            tcpOptions.noDelay = true
            let p2pParams = NWParameters(tls: nil, tcp: tcpOptions)
            p2pParams.includePeerToPeer = true
            p2pParams.serviceClass = .interactiveVideo

            let p2pListener = try NWListener(using: p2pParams) // dynamic port — OK for Apple
            p2pListener.service = NWListener.Service(name: "\(deviceName) P2P", type: "_bettercast._tcp")

            p2pListener.stateUpdateHandler = { [weak self, weak p2pListener] state in
                guard let p2pListener = p2pListener else { return }
                self?.handleListenerState(state, type: "TCP-P2P", listener: p2pListener)
            }
            p2pListener.newConnectionHandler = { [weak self] connection in
                LogManager.shared.log("ReceiverIOS (TCP-P2P): New AWDL connection from \(connection.endpoint)")
                self?.handleNewConnection(connection, type: "TCP")
            }

            p2pListener.start(queue: networkQueue)
            self.tcpP2PListener = p2pListener
        } catch {
            LogManager.shared.log("ReceiverIOS (TCP-P2P): Error \(error)")
        }
    }
    
    private func startUDP() {
        do {
            let parameters = NWParameters.udp
            parameters.includePeerToPeer = true
            
            let listener = try NWListener(using: parameters)
            let udpDeviceName = UIDevice.current.name
            listener.service = NWListener.Service(name: udpDeviceName, type: "_bettercast._udp")
            
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let listener = listener else { return }
                self?.handleListenerState(state, type: "UDP", listener: listener)
            }
            
            listener.newConnectionHandler = { [weak self] connection in
                LogManager.shared.log("ReceiverIOS (UDP): New connection from \(connection.endpoint)")
                self?.handleNewConnection(connection, type: "UDP")
            }
            
            listener.start(queue: networkQueue)
            self.udpListener = listener
        } catch {
            LogManager.shared.log("ReceiverIOS (UDP): Error \(error)")
        }
    }
    
    private func handleListenerState(_ state: NWListener.State, type: String, listener: NWListener) {
        // Ignore events from a listener that has already been replaced. Cancellation is
        // asynchronous, so the old listener reports back after the new one is in place.
        let isCurrent: Bool
        switch type {
        case "TCP": isCurrent = (listener === self.tcpListener)
        case "TCP-P2P": isCurrent = (listener === self.tcpP2PListener)
        default: isCurrent = (listener === self.udpListener)
        }
        guard isCurrent else { return }

        // A restart scheduled by this listener must not add a second listener after a
        // rename has already replaced it.
        let generation = listenerGeneration
        switch state {
        case .ready:
            if let port = listener.port {
                LogManager.shared.log("ReceiverIOS (\(type)): Ready on port \(port)")
            } else {
                LogManager.shared.log("ReceiverIOS (\(type)): Ready")
            }
            if type == "TCP" { self.tcpRestartDelay = 1 }
            DispatchQueue.main.async {
                if type == "TCP" {
                    self.delegate?.networkListener(self, didUpdateStatus: "Ready. Waiting for Sender...")
                }
            }
        case .failed(let error):
            LogManager.shared.log("ReceiverIOS (\(type)): Failed \(error) — restarting...")
            DispatchQueue.main.async {
                if type == "TCP" {
                    self.delegate?.networkListener(self, didUpdateStatus: "Restarting listener...")
                }
            }
            // Auto-restart the failed listener
            switch type {
            case "TCP":
                self.tcpListener?.cancel()
                self.tcpListener = nil
                // Each rebuild registers the Bonjour name again, and mDNS renames a
                // repeated name "iPad (2)", "iPad (3)" ... A fast retry loop fills the
                // Mac's device list with those names, so back off between attempts.
                let delay = self.tcpRestartDelay
                self.tcpRestartDelay = min(self.tcpRestartDelay * 2, 30)
                LogManager.shared.log("ReceiverIOS (TCP): Retrying in \(Int(delay))s")
                DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self = self, self.listenerGeneration == generation else { return }
                    self.startTCP()
                }
            case "TCP-P2P":
                // P2P failure is non-critical — just log it
                self.tcpP2PListener?.cancel()
                self.tcpP2PListener = nil
                LogManager.shared.log("ReceiverIOS (TCP-P2P): AWDL listener stopped, Wi-Fi listener still active")
            default:
                self.udpListener?.cancel()
                self.udpListener = nil
                DispatchQueue.global().asyncAfter(deadline: .now() + 1.0) { [weak self] in
                    guard let self = self, self.listenerGeneration == generation else { return }
                    self.startUDP()
                }
            }
        default:
            break
        }
    }
    
    private func handleNewConnection(_ connection: NWConnection, type: String) {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self = self else { return }
            switch state {
            case .ready:
                LogManager.shared.log("ReceiverIOS: \(type) Connection ready")
                DispatchQueue.main.async {
                    self.delegate?.networkListener(self, didUpdateStatus: "Connected via \(type)")
                }

                // Add to clients list safely
                // (Using a lock or simple check on queue)
                if !self.connectedClients.contains(where: { $0 === connection }) {
                    self.connectedClients.append(connection)
                }

                // Outbound dial: send a device-name hello so the Mac re-dials via the
                // proper Bonjour service name (and gets AWDL P2P via its own pinning).
                if connection === self.activeDialConnection {
                    self.sendDeviceHello(on: connection)
                }

                if type == "UDP" {
                    self.receiveUDP(on: connection)
                } else {
                    self.receiveTCP(on: connection)
                    self.scheduleFirstFrameWatchdog(for: connection)
                }
            case .failed(let error):
                LogManager.shared.log("ReceiverIOS: Connection failed \(error)")
                self.removeConnection(connection)
            case .cancelled:
                self.removeConnection(connection)
            default:
                break
            }
        }
        connection.start(queue: networkQueue)
    }
    
    /// Drop a TCP connection that never sent a frame. A probe only completes the TCP
    /// handshake, so nothing else would ever end its session.
    private func scheduleFirstFrameWatchdog(for connection: NWConnection) {
        // Ten seconds is far longer than a real sender needs to send its first frame,
        // yet short enough that a probe cannot leave the app stuck.
        networkQueue.asyncAfter(deadline: .now() + 10.0) { [weak self, weak connection] in
            guard let self = self, let connection = connection else { return }
            let id = ObjectIdentifier(connection)
            guard self.connectedClients.contains(where: { $0 === connection }),
                  !self.connectionsWithMedia.contains(id) else { return }
            LogManager.shared.log("ReceiverIOS: No media after 10s — dropping connection that sent nothing")
            connection.cancel()
        }
    }

    private func removeConnection(_ connection: NWConnection) {
        connectionsWithMedia.remove(ObjectIdentifier(connection))
        connectionFormat.removeValue(forKey: ObjectIdentifier(connection))

        // Only a connection that was really in the list can end the session. The
        // intentional teardowns (user Disconnect, audio-toggle reconnect) empty the list
        // before they cancel, so their late cancellation events land here as no-ops and
        // do not send the UI back to the connect screen mid-reconnect.
        guard let index = connectedClients.firstIndex(where: { $0 === connection }) else { return }
        connectedClients.remove(at: index)

        guard connectedClients.isEmpty else { return }
        LogManager.shared.log("ReceiverIOS: Last connection closed — back to the connect screen")
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.delegate?.networkListenerDidDisconnect(self)
        }
    }
    
    // Per-connection framing format: nil = not yet detected, true = type-byte (desktop), false = legacy (Swift/Android)
    private var connectionFormat: [ObjectIdentifier: Bool] = [:]

    /// When the newest video body arrived, so the receive-to-picture time can be measured.
    private var lastVideoDecodeStart: UInt64?
    private var videoTimingCount = 0

    /// Largest frame the receiver accepts. A corrupt length must not park the socket
    /// waiting for a body that will never come.
    private static let maxFrameLength = 64 << 20

    private func receiveTCP(on connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] content, _, isComplete, error in
            guard let self = self else { return }
            if let error = error {
                LogManager.shared.log("ReceiverIOS (TCP): Receive error \(error) — closing connection")
                connection.cancel()
                return
            }

            guard let content = content, content.count == 4 else {
                // A closed stream reports no bytes forever. Calling receive again here used
                // to spin this callback at full speed after the sender disconnected.
                if isComplete {
                    LogManager.shared.log("ReceiverIOS (TCP): Sender closed the connection")
                    connection.cancel()
                } else {
                    self.receiveTCP(on: connection)
                }
                return
            }

            let length = content.withUnsafeBytes { $0.load(as: UInt32.self).bigEndian }
            let bodyLength = Int(length)
            guard bodyLength > 0 && bodyLength <= NetworkListenerIOS.maxFrameLength else {
                LogManager.shared.log("ReceiverIOS (TCP): Bad frame length \(bodyLength) — closing connection")
                connection.cancel()
                return
            }

            connection.receive(minimumIncompleteLength: bodyLength, maximumLength: bodyLength) { body, _, isComplete, error in
                if error == nil, let body = body, !body.isEmpty {
                    self.handleReceivedBody(body, connection: connection)
                }
                if error != nil || (isComplete && (body?.isEmpty ?? true)) {
                    LogManager.shared.log("ReceiverIOS (TCP): Stream ended while reading a frame")
                    connection.cancel()
                    return
                }
                self.receiveTCP(on: connection)
            }
        }
    }

    private func handleReceivedBody(_ body: Data, connection: NWConnection) {
        let connId = ObjectIdentifier(connection)
        if connectionsWithMedia.insert(connId).inserted {
            LogManager.shared.log("ReceiverIOS: First frame from \(connection.endpoint)")
        }
        let firstByte = body[body.startIndex]

        // Auto-detect framing on first frame
        if connectionFormat[connId] == nil {
            if firstByte == 0x01 || firstByte == 0x02 {
                connectionFormat[connId] = true
                LogManager.shared.log("ReceiverIOS: Detected type-byte framing (desktop sender)")
            } else {
                connectionFormat[connId] = false
                LogManager.shared.log("ReceiverIOS: Detected legacy framing (Swift/Android sender)")
            }
        }

        if connectionFormat[connId] == true {
            // Type-byte framing: [0x01=video | 0x02=audio][payload]
            let payload = body.dropFirst(1)
            if firstByte == 0x01 {
                lastVideoDecodeStart = DispatchTime.now().uptimeNanoseconds
                videoDecoder?.decode(data: payload)
            } else if firstByte == 0x02 {
                if audioEnabled {
                    audioPlayer?.decode(aacData: payload)
                }
            }
        } else {
            // Legacy framing: raw video data (with 8-byte PTS prefix handled by decoder)
            videoDecoder?.decode(data: body)
        }
    }
    
    private func receiveUDP(on connection: NWConnection) {
        connection.receiveMessage { [weak self] content, contentContext, isComplete, error in
            if let error = error { return }
            if let content = content, !content.isEmpty {
                 self?.handleUDPPacket(content)
            }
            self?.receiveUDP(on: connection)
        }
    }
    
    private func handleUDPPacket(_ data: Data) {
        guard data.count > 8 else { return }
        
        let header = data.prefix(8)
        let payload = data.dropFirst(8)
        
        let frameID = header.withUnsafeBytes { $0.load(fromByteOffset: 0, as: UInt32.self).bigEndian }
        let chunkID = header.withUnsafeBytes { $0.load(fromByteOffset: 4, as: UInt16.self).bigEndian }
        let totalChunks = header.withUnsafeBytes { $0.load(fromByteOffset: 6, as: UInt16.self).bigEndian }
        
        udpLock.lock()
        defer { udpLock.unlock() }
        
        if lastDecodedFrameId == 0 { lastDecodedFrameId = frameID &- 1 }
        
        if udpBuffer[frameID] == nil {
            udpBuffer[frameID] = (total: Int(totalChunks), chunks: [:], time: Date())
        }
        
        udpBuffer[frameID]?.chunks[chunkID] = payload
        
        if let entry = udpBuffer[frameID], entry.chunks.count == entry.total {
            
            // Gap Detection
            let diff = Int(frameID) - Int(lastDecodedFrameId)
            if diff > 1 && diff < 1000 {
                 // Throttle to 2.0s
                 if Date().timeIntervalSince(lastKeyframeRequest) > 2.0 {
                     LogManager.shared.log("ReceiverIOS: Gap Detected. Requesting IDR.")
                     sendInputEvent(InputEvent(type: .command, keyCode: 999))
                     lastKeyframeRequest = Date()
                 }
            }
            
            lastDecodedFrameId = frameID
            
            let sortedChunks = entry.chunks.sorted { $0.key < $1.key }
            var fullData = Data()
            for (_, chunkData) in sortedChunks {
                fullData.append(chunkData)
            }
            
            self.videoDecoder?.decode(data: fullData)
            udpBuffer.removeValue(forKey: frameID)
            
            // Aggressive cleanup to prevent memory buildup on iOS
            udpPacketsReceived += 1
            if udpPacketsReceived % 30 == 0 || udpBuffer.count > 10 {
                 for (key, val) in udpBuffer {
                    if val.time.timeIntervalSinceNow < -0.5 {
                        udpBuffer.removeValue(forKey: key)
                    }
                }
            }
        }
    }
    
    private func startHeartbeat() {
        LogManager.shared.log("ReceiverIOS: Starting heartbeat timer (0.5s interval)")
        DispatchQueue.main.async { [weak self] in
            self?.heartbeatTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                self?.sendHeartbeat()
            }
        }
    }

    private var heartbeatCount = 0

    private func sendHeartbeat() {
        // The heartbeat is a keep-alive, not a user action: send it once and keep the log
        // to one line a minute. Logging every beat filled the console with two lines a
        // second while the link was idle.
        heartbeatCount += 1
        if heartbeatCount % 120 == 1 {
            LogManager.shared.log("ReceiverIOS: Heartbeat \(heartbeatCount) (\(connectedClients.count) client(s))")
        }
        sendOnce(InputEvent(type: .command, keyCode: 888))
    }

    /// Send one packet to every client, with no retries. Used for keep-alives, which do
    /// not need the triple send that protects a user's click.
    private func sendOnce(_ event: InputEvent) {
        guard let data = try? JSONEncoder().encode(event) else { return }
        var packet = Data()
        var length32 = UInt32(data.count).bigEndian
        packet.append(Data(bytes: &length32, count: 4))
        packet.append(data)

        networkQueue.async { [weak self] in
            guard let self = self else { return }
            for connection in self.connectedClients {
                connection.send(content: packet, completion: .contentProcessed { _ in })
            }
        }
    }
    
    func sendInputEvent(_ event: InputEvent) {
        // Reliability: send 3x for critical events
        let isCritical = (event.type == .leftMouseDown || event.type == .leftMouseUp || event.type == .rightMouseDown || event.type == .rightMouseUp || event.type == .keyDown || event.type == .keyUp || event.type == .command)
        let repeatCount = isCritical ? 3 : 1
        
        guard let data = try? JSONEncoder().encode(event) else { return }
        var packet = Data()
        var length32 = UInt32(data.count).bigEndian
        packet.append(Data(bytes: &length32, count: 4))
        packet.append(data)
        
        networkQueue.async { [weak self] in
            guard let self = self else { return }
            for connection in self.connectedClients {
                for _ in 0..<repeatCount {
                    connection.send(content: packet, completion: .contentProcessed { _ in })
                }
            }
        }
    }
}

// Conformance to VideoDecoderDelegate
extension NetworkListenerIOS: VideoDecoderDelegate {
    func didDecode(sampleBuffer: CMSampleBuffer) {
        if let start = lastVideoDecodeStart {
            videoTimingCount += 1
            if videoTimingCount % 60 == 1 {
                let ms = Double(DispatchTime.now().uptimeNanoseconds &- start) / 1_000_000.0
                LogManager.shared.log(String(format: "ReceiverIOS: frame received to decoded %.1f ms", ms))
            }
        }
        DispatchQueue.main.async {
            self.videoRenderer?.enqueue(sampleBuffer)
        }
    }
}
#endif

