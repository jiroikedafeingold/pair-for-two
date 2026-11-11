import Foundation

// MARK: - Wire messages

/// Everything that crosses the wire between the two devices. The host is the referee: guests send
/// *intents*; the host validates, mutates the canonical `GameState`, and broadcasts `.snapshot`.
nonisolated enum GameMessage: Codable, Sendable {
    // Handshake / lifecycle
    case hello(name: String, colorID: Int, playerToken: UUID)
    case assignSeat(PlayerID)              // host → guest: which player you are
    case snapshot(PlayerSnapshot)          // host → guests: current redacted view

    // Guest → host intents
    case intentCut(index: Int)
    case intentDiscard([Card])
    case intentPlay(Card)
    case intentGo
    case intentLiftCut(index: Int)          // pone lifts the deck for the starter cut
    case intentRevealStarter                // dealer turns up the starter
    case claimPoints(player: PlayerID, amount: Int)
    case undo(player: PlayerID)
    case undoStep(player: PlayerID, stepsBack: Int)   // undo the last stepsBack + 1 claims (0 = as `undo`)
    case advance                            // "continue" through cut-for-deal recut / show steps / next deal
    case playAgain
    case updateIdentity(name: String, colorID: Int)   // live name/color change from Settings
    case setScoringMode(Int)                          // live scoring-mode change from Settings
    case quitGame                                     // either side ends the game for both players
    /// Guest → host, once, after a first Multipeer connection between two phones that both have
    /// Wi-Fi Aware: "put up the system pairing sheet, I'm putting up mine". Builds that predate it
    /// can't decode it and drop it, which is the right answer. See `GameViewModel.considerWiFiAwarePairing`.
    case requestWiFiAwarePairing
    /// Guest → host, once the guest's pairing sheet has closed: whether a pairing came of it. The
    /// host's own sheet can't always tell — re-pairing two phones that were paired before doesn't add
    /// to its paired-device list — so this is what takes it down. Older builds drop it, and their
    /// sheet closes as it always did.
    case wiFiAwarePairingEnded(paired: Bool)
}

// MARK: - Transport events

/// Connection lifecycle plus inbound messages, surfaced as a single async stream.
nonisolated enum TransportEvent: Sendable {
    case connected
    case reconnecting
    case disconnected
    case received(GameMessage)
}

// MARK: - Which link is carrying the game

/// How the two devices are actually talking. Surfaced in the UI because "it wouldn't connect" is
/// impossible to act on without it: the same two phones can pair over Bluetooth with no network at
/// all, or over a Wi-Fi network that may be blocking peer-to-peer traffic, and the fix differs.
nonisolated enum LinkKind: Sendable {
    case direct        // Multipeer: Bluetooth / peer-to-peer Wi-Fi, no network involved
    case wifiNetwork   // LANTransport: Bonjour + TCP across a shared Wi-Fi network
    case wifiAware     // WiFiAwareTransport: paired iPhones over peer-to-peer Wi-Fi, no network involved
    case online        // Game Center
    case sameDevice    // loopback (pass-and-play)

    /// Names the path in the words a player would use, for "Connected over …".
    var name: String {
        switch self {
        case .direct:      return String(localized: "Bluetooth / Wi-Fi Direct",
                                         comment: "The two phones are connected directly, with no network")
        case .wifiNetwork: return String(localized: "your Wi-Fi network",
                                         comment: "The two devices are connected through the Wi-Fi network they share")
        case .wifiAware:   return String(localized: "Wi-Fi Aware",
                                         comment: "The two paired phones are connected directly over Wi-Fi Aware; a technology name")
        case .online:      return String(localized: "Game Center", comment: "Connected through Apple's Game Center")
        case .sameDevice:  return String(localized: "this phone", comment: "Both players are sharing one device")
        }
    }
}

// MARK: - Transport protocol

/// Abstraction over how the two devices talk. v1 ships `MultipeerTransport` (in-person) and
/// `LoopbackTransport` (single-device dev/test & pass-and-play). Game Center can slot in later
/// behind this same protocol.
protocol GameTransport: Sendable {
    /// Whether this device owns the authoritative `GameState` (runs the engine).
    var isHost: Bool { get }

    /// Connection events and inbound messages.
    var events: AsyncStream<TransportEvent> { get }

    /// Which path is carrying the game — see `LinkKind`.
    var linkKind: LinkKind { get }

    /// Sends a message to the peer. On the host this typically means a snapshot; on a guest, an intent.
    func send(_ message: GameMessage) async

    /// Ask the transport to re-establish the connection (e.g. after returning from the background).
    /// `force` rebuilds the session even if it still *believes* it is connected — needed after a
    /// background/foreground cycle, where the OS often hasn't yet detected that the link dropped.
    func reconnect(force: Bool)

    /// Shut the transport down for good. Declared here, not just on `NearbyTransport`, so a view model
    /// holding `any GameTransport` can release the radios when its game is over — a nearby transport
    /// advertises for the whole game, and one left running would answer a partner's invitation on
    /// behalf of a game that no longer exists.
    func stop()

    /// Tell the transport which game it is carrying (`GameState.matchID`). A nearby transport puts it
    /// in the invitations it sends and checks it against the ones it receives, so two interrupted games
    /// within radio range of each other can't cross-pair.
    func setMatchToken(_ token: String?)

    /// Stand discovery back up. Worth calling whenever the app returns to the foreground: a browser or
    /// advertiser can come back from a suspend dead, and a recovery already under way won't restart
    /// one — so without this a game could sit "reconnecting" having quietly stopped looking.
    func resumeSearch()

    /// Whether the connected peer's phone can pair over Wi-Fi Aware. Only a transport that
    /// *discovered* the peer can know (Multipeer's browser reads it from the advertisement), and
    /// only the game's guest ever did, so it is the guest that offers the pairing.
    var peerSupportsWiFiAware: Bool { get }
}

extension GameTransport {
    var peerSupportsWiFiAware: Bool { false }
    func reconnect(force: Bool) {}   // no-op by default (e.g. loopback)
    func reconnect() { reconnect(force: false) }
    func stop() {}                   // no-op by default (e.g. loopback, Game Center)
    func setMatchToken(_ token: String?) {}   // only the nearby transports pair by invitation
    func resumeSearch() {}                   // only the nearby transports search
}

// MARK: - Nearby transports

/// A same-room transport that `ConnectView` drives directly and `RootView` can retarget as host
/// or guest when resuming a saved game.
///
/// Two of them exist and run side by side: `MultipeerSession` (iOS↔iOS, needs no network) and
/// `LANTransport` (iOS↔Android over Bonjour + TCP). The connect screen merges their discovery
/// into one list, so this abstraction is what lets it hand either one up without caring which.
///
/// `GameCenterTransport` deliberately does *not* conform — an online match is created by the
/// matchmaker, not browsed for, and its host role is elected rather than chosen.
@MainActor
protocol NearbyTransport: GameTransport, AnyObject {
    /// Settable because a resume decides the host by who holds the saved state, not by which
    /// button was tapped.
    var isHost: Bool { get set }

    /// Tear down discovery and any live connection.
    func stop()
}
