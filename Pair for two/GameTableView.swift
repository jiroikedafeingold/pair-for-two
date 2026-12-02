import SwiftUI
import StoreKit

/// The root game screen. Landscape: top ~1/3 is the scoreboard + coach banner + flag chips + manual
/// scoring; bottom ~2/3 is the shared play area and the current player's hand. Card sizes scale off
/// the geometry, so the same layout simply grows on iPad — no device checks.
struct GameTableView: View {
    @State var vm: GameViewModel
    var onExit: () -> Void = {}
    @State private var showingSettings = false
    @State private var showingHelp = false
    @State private var showingQuitConfirm = false
    @AppStorage("confirmRelease") private var confirmRelease = true
    @AppStorage("localName") private var localName = "Player"
    @AppStorage("localColorID") private var localColorID = 1
    @AppStorage("scoringMode") private var scoringModeRaw = ScoringMode.off.rawValue

    // Opponent "+X" score preview: hold their displayed score for 3s while showing what they added.
    @State private var displayedOppScore: Int? = nil
    @State private var oppPending: Int = 0
    @State private var oppPendingTask: Task<Void, Never>? = nil

    // Uncommitted slider amount on the local panel, so Continue can fold it in ("Add N & continue").
    @State private var uncommittedLocal = 0
    /// The link has been down long enough that the likeliest reason is the other player has left the
    /// app — see `connectionBannerText`.
    @State private var reconnectSlow = false
    @State private var clearScoreSignal = 0

    // Transient "Go / 31 — take the score" alert, shown for a couple of seconds when the event fires.
    /// The gold pop-ups that point at points: his heels, a go, 31, the last card. On by default —
    /// they're most valuable to someone still learning what's theirs to take — and a local preference,
    /// so each player decides for their own screen.
    @AppStorage("scoreReminders") private var scoreReminders = true
    @State private var pegAlert: String? = nil
    @State private var pegAlertTask: Task<Void, Never>? = nil

    // "Check my count" — shows the correct scoring for the hand/crib currently being counted.
    @State private var showCheck = false
    /// Measured height of the rail's prompt-and-button column, so it can be positioned against the cards
    /// instead of against a guess.
    @State private var actionHeight: CGFloat = 0

    // Set when THIS device changes the scoring mode, so the resulting snapshot change doesn't also
    // toast us — only the other player is told "so-and-so switched scoring".
    @State private var initiatedScoringChange = false

    /// The one-time Wi-Fi Aware pairing is being offered: a word on what it is for before the system's
    /// own sheet, which explains nothing about this game, takes over.
    @State private var showingWiFiAwareIntro = false

    // Scoring replay. The auto pre-win replay plays before the win screen; `preWinReplayShown` flips
    // once it's done so the win screen — and its celebration haptic — appears only then, never while
    // the replay is still covering the table. `showManualReplay` is the win screen's "Replay scoring".
    @State private var preWinReplayShown = false
    @State private var showManualReplay = false
    // Safety net so the pre-win replay can never strand the player short of the win screen.
    @State private var replayWatchdog: Task<Void, Never>?
    // Shown when "Play again" is tapped but the other player is no longer reachable; auto-returns home.
    @State private var playAgainUnavailable = false
    @AppStorage("replayBeforeWin") private var replayBeforeWin = true
    @AppStorage("scoreTrackEnabled") private var scoreTrackEnabled = true

    // One brief gold flash on the help/settings icons when the play screen appears (and on
    // foreground), so players notice where to find help and change scoring mid-game.
    @State private var glowTrigger = 0
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.requestReview) private var requestReview
    @Environment(\.horizontalSizeClass) private var hSizeClass
    /// Regular *height* is the iPad test (a big iPhone in landscape is regular-width but compact-height).
    @Environment(\.verticalSizeClass) private var vSizeClass

    /// How much bigger the top band's type is drawn than its original size. The band is capped at
    /// 190pt on iPad and its contents used barely half of that; a landscape phone has less to spare,
    /// so it gets a smaller step. Both fit the shortest phone (SE) with the banner at one line.
    private var bandTextScale: CGFloat { vSizeClass == .regular ? 1.6 : 1.25 }
    /// iPad: the labels on the felt are drawn much larger (see `PlayText`).
    private var roomy: Bool { vSizeClass == .regular }
    /// The hinge on an open iPhone Duo, in the table's coordinates; nil everywhere else. See
    /// `FoldDivision`.
    @State private var foldDivision: FoldDivision?
    private var onFoldInner: Bool { foldDivision != nil }
    /// The table is taller than it is wide: the open iPhone Duo held upright (its inner display
    /// ignores the app's landscape-only setting), or an iPad in portrait. The table then stacks into
    /// two pages — see `tableLayout`.
    @State private var isPortrait = false
    /// The hinge running across the screen when the open Duo is held upright; nil everywhere else.
    @State private var foldAcross: FoldBand?
    /// The iPhone Duo's cover screen in landscape: a nearly square phone screen of compact height (no
    /// other iPhone is that shape). Its score band is shorter and runs into the side margins.
    @State private var isDuoCover = false

    // The body is split into layered `some View` properties on purpose: a single long chain of
    // modifiers (sheets + ~10 onChange handlers) makes the Swift type-checker blow up (multi-minute
    // builds). Each boundary below gives the checker a fixed anchor, keeping builds fast.
    var body: some View {
        interactiveScreen
            .modifier(FeedbackHandlers(vm: vm,
                                       onCardPlay: { GameFeedback.shared.play(.cardPlay) },
                                       onCutTap: { GameFeedback.shared.play(.cutTap) },
                                       onDeckLift: { GameFeedback.shared.play(.deckLift) },
                                       onPhase: handlePhaseChange,
                                       onCutForDeal: handleCutForDealChange,
                                       onPegEvent: handlePegEvent,
                                       onClaimTick: previewOpponentClaim,
                                       onOpponentOut: handleOpponentOut,
                                       onAppear: { GameFeedback.shared.prepare(); triggerIconGlow() }))
            .ignoresSafeArea(.container, edges: .bottom)
            .onChange(of: scenePhase) { _, phase in if phase == .active { triggerIconGlow() } }
    }

    /// Flash the help + settings icons once to point players to them. Runs when the play screen
    /// appears and on every foreground.
    private func triggerIconGlow() { glowTrigger += 1 }

    /// What the pairing buys, and what each side has to do next. Two whole sentences per role rather
    /// than one assembled from parts, so each translates as a unit.
    @ViewBuilder private var wiFiAwareIntroText: some View {
        let name = vm.snapshot.opponentName
        if vm.wiFiAwarePairing == .advertise {
            Text("Pairing the two phones once over Wi-Fi Aware lets them connect and reconnect in a second or two, with no searching. This phone will show as available to pair: choose it on \(name)'s phone, then confirm on both.",
                 comment: "Explains the one-time Wi-Fi Aware pairing to the host; %@ is the other player's name")
        } else {
            Text("Pairing the two phones once over Wi-Fi Aware lets them connect and reconnect in a second or two, with no searching. Choose \(name)'s phone from the list that appears, then confirm on both phones.",
                 comment: "Explains the one-time Wi-Fi Aware pairing to the guest; %@ is the other player's name")
        }
    }

    /// The table plus the sheets, quit dialog, and the state-sync handlers.
    private var interactiveScreen: some View {
        tableScreen
            .sheet(isPresented: $showingSettings) {
                SettingsView(onDone: { showingSettings = false }, linkKind: vm.linkKind)
            }
            .sheet(isPresented: $showingHelp) {
                HelpView(onDone: { showingHelp = false })
            }
            .confirmationDialog("Quit this game?", isPresented: $showingQuitConfirm, titleVisibility: .visible) {
                Button("Quit game", role: .destructive) { vm.quit() }
                Button("Keep playing", role: .cancel) {}
            } message: {
                Text("This ends the game for both players.")
            }
            // The game was quit (by you or the other player) — return to the menu.
            .onChange(of: vm.ended) { _, ended in if ended { onExit() } }
            // The one-time Wi-Fi Aware pairing: say what it is for, then both phones put the system's
            // sheet up together.
            .onChange(of: vm.wiFiAwarePairing) { _, role in
                if role != nil { showingWiFiAwareIntro = true }
            }
            .alert("Pair these phones for faster connections", isPresented: $showingWiFiAwareIntro) {
                Button("Pair now") {
                    guard let role = vm.wiFiAwarePairing else { return }
                    Task { @MainActor in
                        var paired = false
                        if #available(iOS 26, *) {
                            paired = await WiFiAwarePairingSheet.present(role, peerEnded: { vm.peerEndedWiFiAwarePairing })
                        }
                        vm.wiFiAwarePairingFinished(paired: paired)
                    }
                }
                Button("Not now", role: .cancel) { vm.wiFiAwarePairingFinished(paired: false) }
            } message: {
                wiFiAwareIntroText
            }
            // Push name/color changes into the running game when Settings closes, so the highlight,
            // slider and score colors update live (for this device and the opponent).
            .onChange(of: showingSettings) { _, isShowing in
                if !isShowing {
                    vm.updateLocalIdentity(name: localName.trimmingCharacters(in: .whitespaces), colorID: localColorID)
                    let newMode = ScoringMode.stored(scoringModeRaw)
                    // Note that WE changed it, so we don't toast ourselves when the shared state updates.
                    if newMode != vm.snapshot.scoringMode { initiatedScoringChange = true }
                    vm.setScoringMode(newMode)
                }
            }
            // The scoring mode is shared: whoever changes it, both devices switch. Tell the other
            // player, and keep this device's Settings in sync so closing it doesn't revert the change.
            .onChange(of: vm.snapshot.scoringMode) { _, newMode in
                scoringModeRaw = newMode.rawValue
                if vm.snapshotIsCatchUp {
                    // Joining a game already set up: that's the host's mode, not a change anyone made.
                } else if initiatedScoringChange {
                    initiatedScoringChange = false
                } else {
                    showPegAlert(String(localized: "\(vm.snapshot.opponentName) switched scoring to \(newMode.title)",
                                        comment: "Toast: first %@ is a player name, second the scoring mode's name"))
                }
            }
    }

    private var tableScreen: some View {
        GeometryReader { geo in
            // Explicit CGFloat types keep these arithmetic bindings cheap for the type-checker.
            let height: CGFloat = geo.size.height
            let width: CGFloat = geo.size.width
            // Cap the scoreboard band so it doesn't leave a tall dead zone on iPad; the play area
            // takes the rest. 0.37 is enough for the (top-anchored) banner + flags + scoreboard/panel
            // while leaving the play area room for the show cards AND the Continue button below them.
            // The cap only ever bites on iPad (a phone's 37% is well under it), where the panel is
            // drawn larger and wants clear felt beneath it rather than sitting on the band's edge.
            // The Duo's cover screen is short; there the band gives a little more of it to the cards.
            let coverScreen: Bool = isPhoneHardware && width > height && width / height < 1.6
                && vSizeClass == .compact
            // The cut for deal comes before anyone has a point, so on a phone the band drops the score
            // panel (0 / 0 is all it could show) and keeps only the prompt line; the cards take the rest.
            let topBandHeight: CGFloat = scoresHiddenForCut ? Self.promptOnlyBandHeight
                : coverScreen ? (height * 0.32).rounded() : min(height * 0.37, 230)
            let playHeight: CGFloat = height - topBandHeight
            // Every phase reserves a fixed trailing "action rail" for its scoring flags + prompt +
            // button, so nothing stacks below the cards. iPad gets a much wider rail (it dwarfed the
            // big screen at the iPhone width); iPhone keeps it narrow so the cards get the space.
            // On the open iPhone Duo the rail is the whole right page, so the hinge falls in the gutter
            // between the cards and the controls instead of across either. Measured, not assumed to be
            // centered: the rail starts at the hinge's trailing edge.
            let fold: FoldDivision? = foldDivision
            let railWidth: CGFloat = fold.map { width - 4 - $0.maxX }
                ?? (hSizeClass == .regular ? min(width * 0.30, 420) : 156)
            // What's actually left for the cards: the rail, the 12pt gap beside it and the row's own
            // 4pt of horizontal padding each side all come out first. Leaving those 20 points out is
            // what pushed the rail off the right edge of a standard iPad — the card row sized itself
            // to space it didn't have, and being intrinsically sized it won the HStack.
            // With a hinge, the gap beside the rail is the hinge itself (see `playScene`), so the cards
            // get everything left of it.
            let playWidth: CGFloat = fold.map { $0.minX - 4 } ?? (width - railWidth - 20)
            // Card aspect is height = width * 1.45. Each phase's cards fill as much of the play area as
            // its layout allows, capped by the width the row needs. Discard: a 6-card hand. Pegging: a
            // pile ABOVE the hand, so shorter. Show: the cut + a 4-card row. Cut: just two big cards.
            let handWidth: CGFloat = min((playWidth - 34) / 7.0, (playHeight - 64) / 1.45)
            // The pegging hand is never more than four cards. On the iPhone Duo — both its screens are
            // nearly square, which no other iPhone is — it's sized for exactly those four rather than
            // inheriting the six-card discard size: four cards and the hand's three gaps (0.18 of a card
            // each) across the play column, or the hand plus the half-size pile above it, the pile's
            // labels and the padding down it, whichever runs out first. Every other device is unchanged.
            let duoScreen: Bool = isPhoneHardware && width / height < 1.6
            // On the Duo the hand keeps 20 points clear each side; hard against the column's edge it
            // sat right at the screen's left.
            let peggingHandWidth: CGFloat = duoScreen
                ? min((playWidth - 40) / 4.54, (playHeight - 74) / 2.175)
                : min(handWidth, (playHeight - 44) / 2.15)
            let pileWidth: CGFloat = peggingHandWidth * 0.5
            // The show row is: cut card + 16pt gap + a 4-card hand (8pt spacing) = 5 cards + ~44pt,
            // so /5 keeps it inside the play column instead of spilling into the rail.
            let showWidth: CGFloat = min((playWidth - 44) / 5.0, (playHeight - 40) / 1.45)
            // The cut screens (cut for deal + the starter cut) are just two cards, so they'd balloon on
            // iPad — halve them there. iPhone keeps the fitted size.
            let cutBase: CGFloat = min((playWidth - 50) / 2.2, (playHeight - 76) / 1.45)
            let cutWidth: CGFloat = hSizeClass == .regular ? cutBase * 0.5 : cutBase
            // The starter cut on a phone is one deck, two once it's lifted, with no names above or
            // label below — so it takes the height the cut for deal keeps for those: room for the
            // deck's stacked edges and its pulse, and for the lifted half beside it.
            let starterCutWidth: CGFloat? = isPhoneHardware
                ? min((playWidth - 70) / 2.1, (playHeight - 40) / 1.5)
                : nil

            // The discard on the Duo in landscape: six cards in a row are tiny there, so they fan,
            // overlapping as little as the room allows (see `discardArea`). On the cover screen the
            // button goes under them and they take the full width; on the inner screen they fill the
            // left page. Each card is as big as the height allows — a lifted card is 1.67 card
            // widths tall — or as a fan overlapped down to 40% per card fits across, whichever is less.
            let fanWidth: CGFloat = coverScreen ? width - 40 : playWidth - 40
            let fanHeight: CGFloat = coverScreen ? playHeight - 28 - Self.underCardsButtonRoom : playHeight - 28
            let discard: DuoDiscard? = duoScreen && width > height
                ? DuoDiscard(cardWidth: min(fanWidth / 3.0, fanHeight / 1.67, 190),
                             rowWidth: fanWidth, buttonBelow: coverScreen)
                : nil

            if height > width, isPhoneHardware {   // the open Duo held upright; an iPad keeps its layout
                portraitTable(width: width, height: height, topBandHeight: topBandHeight)
            } else {
                tableLayout(topBandHeight: topBandHeight, railWidth: railWidth, handWidth: handWidth,
                            peggingHandWidth: peggingHandWidth, pileWidth: pileWidth,
                            showWidth: showWidth, cutWidth: cutWidth, starterCutWidth: starterCutWidth,
                            duoDiscard: discard)
            }
        }
        .readingFoldDivision($foldDivision, across: $foldAcross)
        .onGeometryChange(for: Bool.self) { $0.size.height > $0.size.width } action: { isPortrait = $0 && isPhoneHardware }
        .onGeometryChange(for: Bool.self) { proxy in
            let size = proxy.size
            return size.width > size.height && size.width / size.height < 1.6
        } action: { isDuoCover = $0 && isPhoneHardware && vSizeClass == .compact }
    }

    /// How the discard is laid out on the Duo in landscape. See `tableScreen` and `discardArea`.
    struct DuoDiscard {
        var cardWidth: CGFloat
        /// The width the fanned row may take.
        var rowWidth: CGFloat
        /// The cover screen: the button sits under the cards rather than in the rail.
        var buttonBelow: Bool
    }

    /// Height kept under the fanned discard on the cover screen for the button and the gap above it.
    private static let underCardsButtonRoom: CGFloat = 64

    /// The cut for deal on a phone in landscape: the top band holds only its prompt line. See
    /// `tableScreen`.
    private var scoresHiddenForCut: Bool {
        isPhoneHardware && !isPortrait && vm.snapshot.phase == .cutForDeal
    }

    /// The band's top inset, the prompt line and a little below it.
    private static let promptOnlyBandHeight: CGFloat = 52

    /// How much height the controls under the cards take in portrait: a row of scoring flags, a prompt,
    /// the big button and Check. Measured once there is a measurement; this is the first guess.
    private static let portraitControlsHeight: CGFloat = 150

    /// The portrait table: two pages. The top one holds the scoreboard and, while the cards are being
    /// played, the cut, the count and the crib; the bottom one holds the cards in play at the full width,
    /// with the flags, prompt and buttons beneath them. On the open Duo the hinge falls between the two
    /// pages and nothing is drawn on it; elsewhere the top page takes 45%.
    @ViewBuilder private func portraitTable(width: CGFloat, height: CGFloat, topBandHeight: CGFloat) -> some View {
        let topPage: CGFloat = foldAcross?.minY ?? (height * 0.45).rounded()
        let bottomTop: CGFloat = foldAcross?.maxY ?? topPage
        let cardsWidth: CGFloat = width - 8
        // The bottom page, less its vertical padding and the controls under the cards.
        let controls: CGFloat = max(Self.portraitControlsHeight, actionHeight + 44)
        let cardsHeight: CGFloat = max(60, height - bottomTop - 28 - controls)
        let handWidth: CGFloat = min((cardsWidth - 34) / 7.0, cardsHeight / 1.45)
        let peggingHandWidth: CGFloat = min((cardsWidth - 34) / 4.6, cardsHeight / 1.45)
        let showWidth: CGFloat = min((cardsWidth - 44) / 5.0, (cardsHeight - 24) / 1.45)
        let cutWidth: CGFloat = min((cardsWidth - 50) / 2.2, (cardsHeight - 40) / 1.45)
        // The pile spans the cut, up to eight overlapped played cards and the crib: about 9.5 cards.
        let pileWidth: CGFloat = min(width / 9.5, max(30, (topPage - topBandHeight - 64) / 1.45))
        // 290 keeps the buttons at their medium size (see `RailButton`): the full-size iPad button and
        // prompt took the height the cards below the fold need.
        tableLayout(topBandHeight: topBandHeight, railWidth: min(cardsWidth, 290), handWidth: handWidth,
                    peggingHandWidth: peggingHandWidth, pileWidth: pileWidth,
                    showWidth: showWidth, cutWidth: cutWidth,
                    portraitPages: (topPage: topPage, bottomTop: bottomTop))
    }

    /// The band-split layout + overlays. Extracted from the `GeometryReader` closure so that closure
    /// stays a few cheap bindings + one call — keeping the Swift type-checker fast.
    @ViewBuilder private func tableLayout(topBandHeight: CGFloat, railWidth: CGFloat, handWidth: CGFloat,
                                          peggingHandWidth: CGFloat, pileWidth: CGFloat,
                                          showWidth: CGFloat, cutWidth: CGFloat,
                                          starterCutWidth: CGFloat? = nil,
                                          duoDiscard: DuoDiscard? = nil,
                                          portraitPages: (topPage: CGFloat, bottomTop: CGFloat)? = nil) -> some View {
        let s = vm.snapshot
        VStack(spacing: 0) {
            topBand(s)
                .frame(maxWidth: .infinity)
                .frame(height: topBandHeight)
                // Clip any bottom overflow to the band (banner is top-anchored, so safe). Sideways it may
                // overflow: on the Duo's cover screen the score panel runs into the side margins.
                .mask { Rectangle().padding(.horizontal, isDuoCover ? -200 : 0) }
                // Full-bleed dark band: the background (added after the clip) extends into the top +
                // side safe areas so it spans the whole screen width, while the content inside stays
                // within the safe area.
                .background(alignment: .top) {
                    Color.black.opacity(0.22).ignoresSafeArea(edges: [.top, .horizontal])
                }

            if let pages = portraitPages {
                // The rest of the top page: the cut, the count and the crib, while the cards are played.
                Group {
                    if s.phase == .pegging {
                        PlayPileView(snapshot: s, vm: vm, cardWidth: pileWidth)
                    } else {
                        Color.clear
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: max(0, pages.topPage - topBandHeight))
                // The hinge, when there is one. Nothing goes on it.
                Color.clear.frame(height: max(0, pages.bottomTop - pages.topPage))
            }

            bottomBand(s, railWidth: railWidth, handWidth: handWidth, peggingHandWidth: peggingHandWidth,
                       pileWidth: pileWidth, showWidth: showWidth, cutWidth: cutWidth,
                       starterCutWidth: starterCutWidth, duoDiscard: duoDiscard)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        // Nothing can be sent while the link is down, so freeze the table rather than let taps — and
        // points staged on the slider — vanish. The connection banner says why.
        .allowsHitTesting(!linkDown)
        .background(felt)
        // Sit the reconnect/peg toasts just below the top band so they never cover the coach banner.
        .overlay(alignment: .top) { connectionBanner.padding(.top, topBandHeight + 12) }
        .overlay(alignment: .top) { pegAlertBanner.padding(.top, topBandHeight + 12) }
        .overlay(alignment: .topLeading) { quitButton }
        .overlay(alignment: .topTrailing) { topRightControls }
        .overlay { fullScreenOverlays(s) }
    }

    /// The modal, full-screen overlays (win, replay, check, opponent-left), grouped into one overlay
    /// so `tableScreen`'s modifier chain stays short.
    @ViewBuilder private func fullScreenOverlays(_ s: PlayerSnapshot) -> some View {
        // Whether to auto-play the scoring replay before revealing the win screen. Computed on the same
        // render as `.gameOver` (not set afterwards in onChange), so the win overlay — and the 4–7s
        // celebration haptic it fires in onAppear — is never inserted for even one frame while the
        // replay should be covering it.
        let wantsPreWinReplay = s.phase == .gameOver && replayBeforeWin
            && !vm.scoreLog.isEmpty && !preWinReplayShown
        if s.phase == .gameOver && !wantsPreWinReplay { winnerOverlay(s) }
        if wantsPreWinReplay || showManualReplay { replayOverlay(s, isPreWin: wantsPreWinReplay) }
        if showCheck { checkOverlay(s) }
        // At game-over the win/lose overlay handles the "opponent gone" case itself (its primary button
        // becomes "Back to menu"); the standalone notice is only for a mid-game disconnect.
        if vm.opponentLeft && s.phase != .gameOver { opponentLeftOverlay }
        if playAgainUnavailable { playAgainUnavailableOverlay }
    }

    /// Tapped "Play again": start the rematch if the other player is reachable, otherwise tell the
    /// player they're gone and head back to the menu (the command would otherwise be silently dropped).
    private func attemptPlayAgain() {
        if vm.opponentAvailable {
            vm.playAgain()
        } else {
            withAnimation { playAgainUnavailable = true }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2.0))
                guard !Task.isCancelled else { return }
                vm.quit()
            }
        }
    }

    /// Both cut cards vanished while the phase stayed put: a rank tie, reshuffled for a recut by the
    /// engine. Real cribbage — a tie cuts again — but the table just silently reset, so it read as the
    /// app losing the plot ("I cut, you cut… why am I cutting again?"). Say what happened. The rank
    /// comes from whichever tied card this device had seen; the other was equal, that's the tie.
    ///
    /// Detected from the snapshot rather than carried on the wire, so it works against any host.
    private func handleCutForDealChange(_ old: [PlayerID: Card], _ new: [PlayerID: Card]) {
        guard new.isEmpty, !old.isEmpty, vm.snapshot.phase == .cutForDeal else { return }
        GameFeedback.shared.play(.go)
        if let rank = old.values.first?.rank.label {
            showPegAlert(String(localized: "Tie — both cut a \(rank). Cut again.",
                                comment: "Toast after a tied cut for deal; %@ is a card rank like 7 or J"))
        } else {
            showPegAlert(String(localized: "Tie — cut again.",
                                comment: "Toast after a tied cut for deal"))
        }
    }

    /// Routes a phase change to the right feedback / replay trigger.
    private func handlePhaseChange(_ old: GamePhase, _ new: GamePhase) {
        // The other player moved on to the count while you still had pegging points staged on the
        // slider: add them now, as pegging points, rather than leaving them stranded in a panel the
        // show disables (or folded into your hand's count by "Add & continue").
        if old == .pegging, new != .pegging, new != .gameOver, uncommittedLocal > 0 {
            GameFeedback.shared.play(.score)
            vm.claim(uncommittedLocal, for: vm.snapshot.you)
            clearScoreSignal += 1; uncommittedLocal = 0
        }
        if new == .discardToCrib {
            GameFeedback.shared.play(.deal)
            // Fresh hand / rematch — re-arm the pre-win replay for the next game-over.
            preWinReplayShown = false
            showManualReplay = false
        }
        else if old == .cutStarter && new == .pegging {
            GameFeedback.shared.play(.starterReveal)
            // His heels: a Jack turned up as the starter is 2 for the dealer, and it's the score most
            // often missed at a real table — the cut happens and everyone's eyes are on their hands.
            if scoreReminders, vm.snapshot.starter?.rank == .jack {
                let s = vm.snapshot
                let auto = s.scoringMode == .auto
                let mine = s.dealer == s.you || vm.isLoopback
                if !mine {
                    showPegAlert(String(localized: "His Heels — 2 for \(vm.name(of: s.dealer))",
                                        comment: "Toast when the starter is a Jack; %@ is the dealer's name"))
                } else if auto {
                    showPegAlert(String(localized: "His Heels — 2 for you",
                                        comment: "Toast when the starter is a Jack and you are the dealer, scored automatically"))
                } else {
                    showPegAlert(String(localized: "His Heels — take 2",
                                        comment: "Toast telling the dealer to peg 2 for a Jack starter"))
                }
            }
        }
        else if new == .gameOver && replayBeforeWin && !vm.scoreLog.isEmpty {
            // The pre-win replay shows via `fullScreenOverlays` (computed from state); arm a watchdog
            // so the win screen still appears if the replay's async self-dismiss gets interrupted.
            startReplayWatchdog(eventCount: vm.scoreLog.count)
        }
    }

    /// Force the win screen if the pre-win replay hasn't dismissed itself by the time it should have
    /// finished (its self-dismiss is an async task that a stray re-render could cancel at the very end).
    private func startReplayWatchdog(eventCount: Int) {
        replayWatchdog?.cancel()
        // Mirror ScoringReplayView's pacing (~7s of steps + a 1.5s hold) and add a generous buffer.
        let per = max(0.12, min(0.5, 7.0 / Double(max(eventCount, 1))))
        let timeout = per * Double(eventCount) + 1.5 + 3.0
        replayWatchdog = Task { @MainActor in
            try? await Task.sleep(for: .seconds(timeout))
            guard !Task.isCancelled else { return }
            if !preWinReplayShown {
                withAnimation { preWinReplayShown = true }
            }
        }
    }

    /// The opponent just ran out of cards while you still hold more — nudge you to keep laying.
    private func handleOpponentOut() {
        if vm.opponentOutKeepPlaying {
            GameFeedback.shared.play(.go)
            showPegAlert(String(localized: "\(vm.snapshot.opponentName) is out — keep playing",
                                comment: "Toast: the other player has no cards left; %@ is their name"))
        }
    }

    // MARK: Go / 31 alert

    /// Fires the notification (haptic + sound + banner) when a go or 31 occurs, so the player who earns
    /// the point knows to take it.
    private func handlePegEvent() {
        guard let event = vm.lastPegEvent else { return }
        // With reminders off, the *scoring* pop-ups go quiet. "X said Go — your play" stays: that's
        // whose-turn information, not a score, and without it the play genuinely stalls.
        if !scoreReminders {
            if case .go = event.kind, event.points == 0 {} else { return }
        }
        let auto = vm.snapshot.scoringMode == .auto
        let mine = event.scorer == vm.snapshot.you || vm.isLoopback
        let who = vm.name(of: event.scorer)
        switch event.kind {
        case .go:
            if event.points == 0 {
                // "Go" was said and the play passed to the other player — notify only them.
                guard !mine else { return }
                GameFeedback.shared.play(.go)
                pegAlert = String(localized: "\(who) said Go — your play",
                                  comment: "Toast: the other player could not play; %@ is their name. 'Go' is the cribbage call")
            } else {
                GameFeedback.shared.play(.go)
                if auto && mine {
                    pegAlert = String(localized: "Go — you peg 1",
                                      comment: "Toast in automatic scoring when the go is yours")
                } else if auto {
                    pegAlert = String(localized: "Go — \(who) pegs 1",
                                      comment: "Toast in automatic scoring; %@ is the other player's name")
                } else if mine {
                    pegAlert = String(localized: "Go — take 1", comment: "Toast telling you to peg 1 for the go")
                } else {
                    pegAlert = String(localized: "\(who) takes 1 for the go", comment: "%@ is a player name")
                }
            }
        case .thirtyOne:
            GameFeedback.shared.play(.thirtyOne)
            if auto {
                pegAlert = String(localized: "31 for \(event.points)!",
                                  comment: "Toast in automatic scoring; %lld is the points pegged")
            } else if mine {
                pegAlert = String(localized: "31 — take \(event.points)",
                                  comment: "Toast telling you to peg for hitting 31; %lld is the points")
            } else {
                pegAlert = String(localized: "\(who) hits 31 for \(event.points)",
                                  comment: "%@ is a player name, %lld the points")
            }
        case .lastCard:
            // The hand's final card is down — tell both players, so the one who laid it takes the
            // point and the other knows the play is over and the count is next.
            GameFeedback.shared.play(.go)
            if auto && mine {
                pegAlert = String(localized: "Last card — you peg \(event.points)",
                                  comment: "Toast in automatic scoring when the last card was yours; %lld is the points")
            } else if auto {
                pegAlert = String(localized: "Last card — \(who) pegs \(event.points)",
                                  comment: "Toast in automatic scoring; %@ is the other player's name, %lld the points")
            } else if mine {
                pegAlert = String(localized: "Last card — take \(event.points)",
                                  comment: "Toast telling you to peg for the last card; %lld is the points")
            } else {
                pegAlert = String(localized: "Last card played — \(who) takes \(event.points)",
                                  comment: "%@ is a player name, %lld the points")
            }
        }
        scheduleClearPegAlert()
    }

    /// Show the gold toast, then clear it after a couple of seconds.
    private func showPegAlert(_ text: String) {
        withAnimation { pegAlert = text }
        scheduleClearPegAlert()
    }

    private func scheduleClearPegAlert() {
        pegAlertTask?.cancel()
        pegAlertTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.6))
            guard !Task.isCancelled else { return }
            withAnimation { pegAlert = nil }
        }
    }

    private func previewOpponentClaim() {
        let s = vm.snapshot
        guard let claimer = s.lastClaimPlayer, s.lastClaimAmount > 0, claimer == s.you.opponent else { return }
        if oppPending == 0 {
            displayedOppScore = s.opponentScore - s.lastClaimAmount   // hold at the pre-claim value
        }
        oppPending += s.lastClaimAmount
        oppPendingTask?.cancel()
        oppPendingTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            withAnimation { displayedOppScore = nil; oppPending = 0 }
        }
    }

    // MARK: Connection banner (non-blocking)

    /// A networked game whose link has dropped (pass-and-play is always connected).
    private var linkDown: Bool {
        !vm.isLoopback && (vm.connection == .reconnecting || vm.connection == .disconnected)
    }

    @ViewBuilder private var connectionBanner: some View {
        if !vm.opponentLeft, linkDown {
            HStack(spacing: 8) {
                ProgressView().tint(.white)
                // Online recovery needs the other player to accept a Game Center invitation — GameKit
                // has no way to rebuild a real-time match without them agreeing — so say so rather
                // than spinning on "Reconnecting…" while they wonder what to do.
                connectionBannerText
                    .font(PlayText.font(.caption, phoneSize: 12, weight: .semibold, roomy: roomy)).foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: 420)
            .padding(.horizontal, 22).padding(.vertical, 14)
            .background(Capsule().fill(Color.black.opacity(0.7)))
            .transition(.move(edge: .top).combined(with: .opacity))
            .task {
                reconnectSlow = false
                try? await Task.sleep(for: .seconds(12))
                guard !Task.isCancelled else { return }
                withAnimation { reconnectSlow = true }
            }
        }
    }

    /// Split out of the banner so each string is a plain literal: the localization extractor reads
    /// literals, not the branches of a ternary.
    @ViewBuilder private var connectionBannerText: some View {
        if vm.connection != .reconnecting {
            Text("Disconnected", comment: "Connection banner")
        } else if vm.isOnline {
            Text("Reconnecting… accept the Game Center invite to rejoin", comment: "Connection banner for an online game")
        } else if reconnectSlow {
            // A nearby link that hasn't come back in this long almost always means the other phone
            // isn't running the game: it switched apps or locked. Nothing on this phone can fix that,
            // so say what will.
            Text("Waiting for \(vm.snapshot.opponentName) — Pair for Two needs to be open on both phones",
                 comment: "Connection banner after a nearby link has been down a while; %@ is the other player's name")
        } else {
            Text("Reconnecting…", comment: "Connection banner")
        }
    }

    /// The go/31 "take the score" toast — bold and briefly shown so a player never misses their point.
    @ViewBuilder private var pegAlertBanner: some View {
        // Not while reconnecting: it sits where the connection banner does.
        if let text = pegAlert, !linkDown {
            Text(verbatim: text)
                .font(PlayText.font(.title3, phoneSize: 20, weight: .heavy, roomy: roomy))
                .foregroundStyle(.black)
                .padding(.horizontal, 20).padding(.vertical, 10)
                .background(Capsule().fill(Color.cribGold))
                .shadow(color: .black.opacity(0.35), radius: 8, y: 3)
                .transition(.scale.combined(with: .opacity))
        }
    }

    private var topRightControls: some View {
        HStack(spacing: 10) {
            controlButton("questionmark") { showingHelp = true }
                .accessibilityLabel("How to play")
            controlButton("gearshape.fill") { showingSettings = true }
                .accessibilityLabel("Settings")
        }
        .padding(.top, 6)
        .padding(.trailing, 10)
    }

    private func controlButton(_ systemName: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.white.opacity(0.7))
                .frame(width: 40, height: 40)
                .background(Circle().fill(Color.black.opacity(0.3)))
                .attentionGlow(trigger: glowTrigger)
        }
    }

    /// Leave the current game (ends it for both players). Confirmed before it takes effect.
    private var quitButton: some View {
        Button { showingQuitConfirm = true } label: {
            Image(systemName: "rectangle.portrait.and.arrow.right")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.white.opacity(0.7))
                .padding(11)
                .background(Circle().fill(Color.black.opacity(0.3)))
        }
        .padding(.top, 6)
        .padding(.leading, 10)
    }

    // MARK: Background

    private var felt: some View {
        FeltSurface()
            .ignoresSafeArea()
    }

    // MARK: Top band

    @ViewBuilder private func topBand(_ s: PlayerSnapshot) -> some View {
        VStack(spacing: 8) {
            Text(verbatim: vm.coachBanner)
                // 17 is what .headline resolves to; sized in points so the band's scale can multiply it.
                .font(.system(size: 17 * bandTextScale, weight: .bold))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .minimumScaleFactor(0.6)
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                // Keep clear of the settings gear / screen edges. The Duo's cover screen is narrow
                // enough that a long line shrinks only to 44 points from the edge and runs under the
                // help button, so there both sides clear the help-and-settings pair (two 40-point
                // buttons, their gap and inset) and the line stays centered.
                .padding(.horizontal, isDuoCover ? 104 : 44)

            // The scoring flags ("Fifteen 2 +2" …) live at the top of the felt now (see `bottomBand`),
            // so the dark band holds only the coach line + the scoreboard — giving the scores room.
            if scoresHiddenForCut {
                // Only the prompt line, before anyone has a point (see `tableScreen`).
            } else if s.scoringMode == .auto {
                // Auto mode: no manual controls — just a big names + scores scoreboard.
                autoScoreboard(s)
            } else {
                // A slider panel per peg this device may score: both for pass-and-play, just the
                // local player's when networked. Constrain the width so a single panel doesn't
                // stretch across a wide iPad.
                HStack(spacing: 12) {
                    ForEach(vm.scorablePlayers, id: \.self) { player in
                        scorePanel(for: player, s: s)
                    }
                }
                .frame(maxWidth: 900)
                .padding(.horizontal, isDuoCover ? 14 : 12)
                // The Duo's cover screen: the panel runs into the side margins, the same on both sides so
                // it stays centered. Its controls sit below the corner camera, which only the panel's
                // rounded border reaches. 14 rather than hard against the edge: the skunk mark on the
                // ring's left side is centered on the ring, so it hangs a few points outside the panel
                // and went off the screen.
                .ignoresSafeArea(.container, edges: isDuoCover ? .horizontal : [])
            }
        }
        // Anchor to the top (not centered) with clearance below the top controls, so the coach
        // banner is always visible near the top and can never be pushed off the top edge, whatever
        // the scoreboard/panel height. Any excess spills downward within the band.
        .frame(maxHeight: .infinity, alignment: .top)
        .padding(.top, 12)
        // The panel fills whatever height it is given, so this is what keeps a band of dark felt
        // showing beneath it — generous on iPad, where the band is tall enough to spare it.
        .padding(.bottom, scoresHiddenForCut ? 0 : vSizeClass == .regular ? 40 : 4)
    }

    /// Auto-scoring scoreboard: each player's name over a big score, in their color. The opponent's
    /// column carries the 3-second "+X" preview.
    @ViewBuilder private func autoScoreboard(_ s: PlayerSnapshot) -> some View {
        let you = s.you, opp = s.you.opponent
        let oppValue = displayedOppScore ?? vm.score(of: opp)
        HStack(spacing: 0) {
            scoreColumn(for: you, s: s)
            // A clear center divider between the two scores (a soft-capped vertical bar), distinct
            // from the thin progress ring so the two aren't confused.
            Capsule()
                .fill(LinearGradient(colors: [.white.opacity(0.06), .white.opacity(0.45), .white.opacity(0.06)],
                                     startPoint: .top, endPoint: .bottom))
                .frame(width: 2.5, height: vSizeClass == .regular ? 80 : 58)
            scoreColumn(for: opp, s: s)
        }
        .frame(maxWidth: 760)
        // An imagined oval around both names + scores, carrying each player's progress loop.
        .padding(.horizontal, 34)
        .padding(.vertical, 10)
        .overlay {
            if scoreTrackEnabled {
                ScoreTrackOverlay(youFraction: loopFraction(vm.score(of: you)),
                                  youColor: vm.theme(for: you).ring,
                                  opponentFraction: loopFraction(oppValue),
                                  opponentColor: vm.theme(for: opp).ring,
                                  cornerRadius: 200)
            }
        }
        .padding(.horizontal, 12)
    }

    /// How much of the loop a score fills: 0 at the start, a full loop (1) at the 121 game point.
    private func loopFraction(_ points: Int) -> Double {
        min(1, max(0, Double(points) / 121))
    }

    @ViewBuilder private func scoreColumn(for player: PlayerID, s: PlayerSnapshot) -> some View {
        let theme = vm.theme(for: player)
        let isOpponent = player != s.you
        let value = isOpponent ? (displayedOppScore ?? vm.score(of: player)) : vm.score(of: player)
        // Bigger on iPad only: on a landscape phone this scoreboard already fills the band to the
        // pixel, so growing it there would clip the bottom of the oval.
        let roomy = vSizeClass == .regular
        VStack(spacing: 4) {
            Text(verbatim: vm.name(of: player).uppercased())
                .font(.system(size: roomy ? 30 : 20, weight: .heavy))   // 20 is .title3
                .foregroundStyle(theme.primary)
                .playerColorRim()
                .lineLimit(1).minimumScaleFactor(0.5)
            HStack(alignment: .center, spacing: 6) {   // "+X" centered vertically against the score
                Text(verbatim: "\(value)")
                    .font(.system(size: roomy ? 60 : 44, weight: .heavy, design: .rounded))
                    .foregroundStyle(.white)
                    .monospacedDigit()
                    .minimumScaleFactor(0.7)
                if isOpponent && oppPending > 0 {
                    Text(verbatim: "+\(oppPending)")
                        .font(.system(size: roomy ? 28 : 20, weight: .heavy, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8).padding(.vertical, 2)
                        .background(Capsule().fill(theme.primary))
                        .transition(.scale.combined(with: .opacity))
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 10)   // keep names/scores clear of the divider and the oval's ends
    }

    @ViewBuilder private func scorePanel(for player: PlayerID, s: PlayerSnapshot, showsScore: Bool = true) -> some View {
        let theme = vm.theme(for: player)
        let isLocal = player == s.you
        // On the local panel, delay the opponent's score by 3s and show their "+X" preview.
        let oppScore = isLocal ? (displayedOppScore ?? vm.score(of: player.opponent)) : vm.score(of: player.opponent)
        ScorePanel(
            name: vm.name(of: player),
            score: vm.score(of: player),
            opponentScore: oppScore,
            primary: theme.primary,
            deep: theme.deep,
            disabled: s.phase == .gameOver || vm.scoringDisabled(for: player),
            canUndo: vm.canUndo(for: player),
            requireConfirm: isLocal ? confirmRelease : false,
            opponentColor: vm.theme(for: player.opponent).primary,
            opponentPending: isLocal ? oppPending : 0,
            ringColor: theme.ring,
            opponentRingColor: vm.theme(for: player.opponent).ring,
            plusColor: theme.plusOne,
            // A lone panel (networked play) carries both players' loops; with two panels
            // (pass-and-play) each shows only its own player's loop.
            showOpponentTrack: vm.scorablePlayers.count == 1,
            showsScore: showsScore,
            uncommitted: isLocal ? $uncommittedLocal : nil,
            clearSignal: isLocal ? clearScoreSignal : 0,
            onAdd: { GameFeedback.shared.play(.score); vm.claim($0, for: player) },
            onPlusOne: { GameFeedback.shared.play(.score); vm.claim(1, for: player) },
            onUndo: { vm.undo(for: player) },
            undoHistory: vm.recentClaims(for: player).map(\.amount),
            onUndoStep: { vm.undo(for: player, stepsBack: $0) },
            scale: bandTextScale
        )
    }

    // MARK: Bottom band

    @ViewBuilder private func bottomBand(_ s: PlayerSnapshot, railWidth: CGFloat, handWidth: CGFloat, peggingHandWidth: CGFloat, pileWidth: CGFloat, showWidth: CGFloat, cutWidth: CGFloat, starterCutWidth: CGFloat?, duoDiscard: DuoDiscard?) -> some View {
        VStack(spacing: 12) {
            switch s.phase {
            case .cutForDeal:
                cutForDealArea(s, width: cutWidth, railWidth: railWidth)
            case .discardToCrib:
                discardArea(s, width: handWidth, railWidth: railWidth, duo: duoDiscard)
            case .cutStarter:
                starterCutArea(s, width: starterCutWidth ?? cutWidth, railWidth: railWidth)
            case .pegging:
                peggingArea(s, handWidth: peggingHandWidth, pileWidth: pileWidth, railWidth: railWidth)
            case .showPone, .showDealer, .showCrib:
                showArea(s, pileWidth: showWidth, railWidth: railWidth)
            case .handComplete:
                handCompleteArea(s, railWidth: railWidth)
            default:
                Color.clear
            }
        }
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// One consistent landscape layout for every play phase: the cards/primary visual fill and center
    /// the space that's left, while the phase's prompt, status, and primary button sit in a fixed-width
    /// column on the trailing side — the same place on every screen. Nothing stacks below the cards, so
    /// the action never runs off the bottom on a short landscape phone.
    @ViewBuilder private func playScene<Play: View, Action: View>(
        _ s: PlayerSnapshot,
        railWidth: CGFloat,
        @ViewBuilder play: () -> Play,
        @ViewBuilder action: () -> Action
    ) -> some View {
        // The rail's width is ALWAYS reserved, whether or not it currently holds flags/a button, so
        // the cards keep a fixed centered position and never jump when a "Go" or message appears. The
        // scoring flags ("Fifteen 2 +2" …) live at the top of the rail, above the prompt/button.
        // Built here, outside the rail's GeometryReader, because that closure escapes and so can't
        // capture the `action` view builder itself.
        let actionColumn = VStack(spacing: 10) { action() }
        if isPortrait {
            // Portrait: the cards take the full width, and the flags, prompt and buttons sit under them
            // rather than in a side rail.
            VStack(spacing: 12) {
                play()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if !s.flags.isEmpty {
                    ScoreFlagsView(flags: s.flags,
                                   accent: vm.scoringPlayer.map { vm.theme(for: $0).primary } ?? .cribGold)
                }
                actionColumn
                    .frame(maxWidth: railWidth)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { actionHeight = $0 }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, 4)
        } else {
        // On the open iPhone Duo the gap between cards and rail *is* the hinge.
        HStack(spacing: foldDivision?.width ?? 12) {
            play()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Two stacked slots rather than an overlay: the scoring flags get their own slot at the top
            // (always reserved, so the prompt/button below never shifts as flags come and go — and a
            // long list scrolls inside it instead of running over the button and swallowing its taps),
            // then the prompt/button sits directly beneath it. Top-aligned, not centered in the leftover
            // space: centring pushed the prompt and buttons a long way below the cards they belong to,
            // and this lands them close to level with the (centered) cards instead.
            GeometryReader { rail in
                let slot = flagsSlotHeight(for: s, railHeight: rail.size.height)
                // Line the prompt and button up with the cards, which are centered in the play column —
                // so centered in the rail too — and only push them down if the flag chips would otherwise
                // be underneath them. The action's height is measured rather than assumed, because it
                // varies by phase (a two-line prompt over two buttons, or a lone "Go").
                let centered = (rail.size.height - actionHeight) / 2
                // …and never past the bottom of the rail, which on a short landscape phone is what the
                // flags-then-centered pair would otherwise ask for: the offset is a free translation, so
                // an overhanging Check button ran off the felt instead of being clipped or squeezed.
                let bottomed = max(0, rail.size.height - actionHeight)
                ZStack(alignment: .top) {
                    railFlags(s).frame(height: slot)
                    actionColumn
                        .frame(maxWidth: .infinity)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { actionHeight = $0 }
                        .offset(y: min(max(slot + 8, centered), bottomed))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
            .frame(width: railWidth)
            .frame(maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 4)
        }
    }

    /// Tallest the flags slot gets: enough for a hand's usual two chips plus its total, with the
    /// (scrollable) column carrying anything longer. Deliberately short — every point it grows pushes the
    /// prompt and buttons further below the cards being counted. Fixed rather than content-sized so the
    /// prompt/button keeps one position; the rail's text is pinned to the default Dynamic Type size, so
    /// this height holds whatever the reader's text setting is.
    private var railFlagsHeight: CGFloat { roomy ? 130 : 76 }   // the chips are drawn larger on iPad

    /// Height to assume for the prompt + primary button before the first measurement comes back. The
    /// flags slot gets whatever is left over, so on a short landscape phone the flags scroll rather than
    /// the button being squeezed off the felt.
    private static let railActionHeight: CGFloat = 96

    /// Height to give the rail's flags slot. Only the phases that actually surface scoring flags reserve
    /// it — reserving it everywhere pushed the tall "tap to cut" card down off the bottom of the felt.
    /// Within one of those phases the height is constant, so the prompt/button below never shifts as
    /// flags come and go. The button's own share is subtracted first, so a short landscape phone scrolls
    /// the flags column rather than squeezing the button.
    private func flagsSlotHeight(for s: PlayerSnapshot, railHeight: CGFloat) -> CGFloat {
        guard s.phase.surfacesScoreFlags || !s.flags.isEmpty else { return 0 }
        // The action's measured height, not the constant, once it has one: the show's prompt + Continue
        // + Check stack is well over the assumed 96, and on a compact phone the difference is the
        // whole margin — reserve a full-height flags slot as well and the two don't both fit.
        let action = max(GameTableView.railActionHeight, actionHeight)
        return min(railFlagsHeight, max(0, railHeight - action - 8))
    }

    /// The scoring flags for the current context, as a vertical column pinned to the top of the rail.
    /// Always rendered — the empty case is simply invisible — so the slot below it stays put.
    ///
    /// No name above the chips: the coach banner already says whose count this is ("Ann counts the crib",
    /// "Ben's play") and the chips carry that player's color, so the row was only costing the slot the
    /// height its total needs.
    private func railFlags(_ s: PlayerSnapshot) -> some View {
        ScoreFlagsView(flags: s.flags,
                       accent: vm.scoringPlayer.map { vm.theme(for: $0).primary } ?? .cribGold,
                       vertical: true)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .allowsHitTesting(!s.flags.isEmpty)
    }

    // MARK: Cut for deal

    /// Each player cuts once. Their card is shown to both. Once both have cut, the lower card wins the
    /// deal (and the first crib); the dealer then taps "Deal".
    @ViewBuilder private func cutForDealArea(_ s: PlayerSnapshot, width: CGFloat, railWidth: CGFloat) -> some View {
        playScene(s, railWidth: railWidth) {
            HStack(spacing: 34) {
                cutResult(for: .one, s: s, width: width)
                cutResult(for: .two, s: s, width: width)
            }
        } action: {
            if vm.cutForDealDecided {
                if vm.youDeal {
                    RailButton(title: String(localized: "Deal", comment: "Button: deal the hand"),
                               railWidth: railWidth, tint: .cribGold) { vm.advance() }
                } else {
                    waitingLabel(String(localized: "Waiting for \(vm.name(of: s.dealer)) to deal…",
                                        comment: "%@ is the dealer's name"))
                }
            } else if vm.youNeedToCut {
                Button { vm.cut() } label: {
                    VStack(spacing: 6) {
                        // As wide as the rail allows, short of its edges.
                        CardView(card: nil, faceUp: false, width: min(width * 0.85, railWidth - 16))
                        Text("Tap to cut").font(promptFont).foregroundStyle(.white)
                    }
                }
                .buttonStyle(.plain)
            } else {
                waitingLabel(String(localized: "Waiting for \(s.opponentName) to cut…",
                                    comment: "%@ is the other player's name"))
            }
        }
    }

    /// A spinner-over-text status, laid out to sit comfortably in the narrow action rail. The label keeps
    /// its full wrapped height (player names make these long) rather than being squeezed to one truncated
    /// line by the space that's left in the rail.
    private func waitingLabel(_ text: String) -> some View {
        VStack(spacing: 8) {
            ProgressView().tint(.white)
            Text(verbatim: text).font(PlayText.font(.callout, phoneSize: 16, roomy: roomy))
                .foregroundStyle(.white.opacity(0.8))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// The "tap to…" instructions beside the cards.
    private var promptFont: Font { PlayText.sized(18, weight: .semibold, roomy: roomy) }
    /// The small captions over cards and piles ("The Cut", a hand's label, the crib badge).
    private var captionFont: Font { PlayText.sized(13, roomy: roomy) }

    @ViewBuilder private func cutResult(for player: PlayerID, s: PlayerSnapshot, width: CGFloat) -> some View {
        let isWinner = vm.cutForDealDecided && s.dealer == player
        VStack(spacing: 4) {
            Text(verbatim: vm.name(of: player))
                .font(PlayText.sized(16, weight: .semibold, roomy: roomy))
                .foregroundStyle(.white.opacity(0.8))
                .lineLimit(1).minimumScaleFactor(0.5)   // a long name shrinks rather than truncating
            if let card = s.cutForDeal[player] {
                CardView(card: card, isHighlighted: isWinner, width: width)
            } else {
                CardView(card: nil, faceUp: false, width: width)
                    .opacity(0.35)
            }
            Group {
                if isWinner {
                    Text("deals · crib", comment: "Caption under the cut card that won the deal")
                } else {
                    Text(verbatim: " ")   // holds the row's height so the cards don't shift
                }
            }
            .font(PlayText.sized(13, weight: .bold, roomy: roomy))
            .lineLimit(1).minimumScaleFactor(0.6)   // one line in every language, so the cards stay put
            .foregroundStyle(Color.cribGold)
        }
        .frame(width: width + 12)
    }

    // MARK: Discard

    @ViewBuilder private func discardArea(_ s: PlayerSnapshot, width: CGFloat, railWidth: CGFloat,
                                          duo: DuoDiscard? = nil) -> some View {
        let cards = s.yourHand.sortedForDisplay()
        let deal = AnyHashable(s.yourHand.map(\.id))   // deal cards in on a fresh hand
        if let duo, duo.buttonBelow {
            // The Duo's cover screen: the fanned cards across the whole width, the button beneath.
            VStack(spacing: 14) {
                discardRow(cards, width: duo.cardWidth, spacing: fanSpacing(duo, count: cards.count), deal: deal)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                // The phone-sized button on one line, so the cards keep the height.
                discardButton(s, railWidth: 209, singleLine: true)
            }
            .padding(.horizontal, 4)
        } else {
            playScene(s, railWidth: railWidth) {
                if let duo {
                    discardRow(cards, width: duo.cardWidth, spacing: fanSpacing(duo, count: cards.count), deal: deal)
                } else {
                    discardRow(cards, width: width, deal: deal)
                }
            } action: {
                // On the Duo's inner screen the rail is a whole page; a page-sized button there took
                // more than its share, so it's drawn at the phone's size.
                discardButton(s, railWidth: duo == nil ? railWidth : min(railWidth, Self.compactButtonRail))
            }
        }
    }

    /// A rail width that gives the phone-sized button (see `RailButton`).
    private static let compactButtonRail: CGFloat = 200

    /// The gap between fanned discard cards: the usual gap when the row fits, otherwise an overlap
    /// just deep enough to fit `rowWidth`, and never so deep that less than 40% of a card shows.
    private func fanSpacing(_ duo: DuoDiscard, count: Int) -> CGFloat {
        let w = duo.cardWidth
        guard count > 1 else { return w * 0.18 }
        let fit = (duo.rowWidth - CGFloat(count) * w) / CGFloat(count - 1)
        return min(w * 0.18, max(-w * 0.6, fit))
    }

    @ViewBuilder private func discardButton(_ s: PlayerSnapshot, railWidth: CGFloat, singleLine: Bool = false) -> some View {
        if vm.youDiscarded {
            let text = String(localized: "Waiting for \(s.opponentName) to discard…",
                              comment: "You have sent your 2 crib cards; %@ is the other player's name")
            if singleLine {
                Text(verbatim: text).font(PlayText.font(.callout, phoneSize: 16, roomy: roomy))
                    .foregroundStyle(.white.opacity(0.8)).lineLimit(1).minimumScaleFactor(0.6)
            } else {
                waitingLabel(text)
            }
        } else {
        RailButton(title: s.yourSeat == .dealer
                   ? String(localized: "Send 2 to your crib", comment: "Button: discard two cards into your own crib")
                   : String(localized: "Send 2 to \(vm.name(of: s.dealer))'s crib",
                            comment: "Button: discard into the dealer's crib; %@ is their name"),
                   railWidth: railWidth,
                   tint: vm.theme(for: s.you).deep,
                   textColor: .white,
                   disabled: !vm.canConfirmDiscard,
                   singleLine: singleLine) {
            GameFeedback.shared.play(.discardConfirm)
            vm.confirmDiscard()
        }
        }
    }

    private func discardRow(_ cards: [Card], width: CGFloat, spacing: CGFloat? = nil,
                            deal: AnyHashable) -> some View {
        HandView(cards: cards,
                 selected: vm.selectedForDiscard,
                 onTap: { GameFeedback.shared.play(.discardSelect); vm.toggleDiscard($0) },
                 cardWidth: width,
                 spacing: spacing,
                 dealSignal: deal)
    }

    // MARK: Starter cut (pone lifts the deck, dealer turns up the cut — like an in-person cut)

    @ViewBuilder private func starterCutArea(_ s: PlayerSnapshot, width: CGFloat, railWidth: CGFloat) -> some View {
        let lifted = vm.starterCutLifted
        playScene(s, railWidth: railWidth) {
            HStack(alignment: .center, spacing: lifted ? 30 : 0) {
                // The remaining ("bottom") deck. The dealer taps it to turn up the starter.
                deckPile(width: width, highlighted: vm.youLiftCut || vm.youRevealStarter)
                    .onTapGesture {
                        if vm.youLiftCut { vm.liftCut() }
                        else if vm.youRevealStarter { vm.revealStarter() }
                    }
                    .allowsHitTesting(vm.youLiftCut || vm.youRevealStarter)

                // The portion the pone lifted off, set aside once the cut is made.
                if lifted {
                    deckPile(width: width, highlighted: false)
                        .opacity(0.8)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            .animation(.spring(response: 0.45, dampingFraction: 0.72), value: lifted)
        } action: {
            if vm.youLiftCut {
                Text("Tap the deck to cut").font(promptFont).foregroundStyle(.white)
                    .multilineTextAlignment(.center)
            } else if vm.youRevealStarter {
                Text("Tap the deck to turn up the cut").font(promptFont).foregroundStyle(.white)
                    .multilineTextAlignment(.center)
            } else {
                waitingLabel(lifted ? String(localized: "Waiting for \(vm.name(of: s.dealer)) to turn up the cut…",
                                             comment: "%@ is the dealer's name")
                                    : String(localized: "Waiting for \(vm.name(of: s.pone)) to cut the deck…",
                                             comment: "%@ is the non-dealer's name"))
            }
        }
    }

    /// A small stack of face-down cards drawn as a deck.
    private func deckPile(width: CGFloat, highlighted: Bool) -> some View {
        ZStack {
            ForEach(0..<4, id: \.self) { i in
                CardView(card: nil, faceUp: false,
                         isHighlighted: highlighted && i == 3,
                         width: width)
                    .offset(x: CGFloat(i) * 2.5, y: CGFloat(i) * -2.5)
            }
        }
        .scaleEffect(highlighted ? 1.04 : 1)
        .animation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true), value: highlighted)
    }

    // MARK: Pegging

    @ViewBuilder private func peggingArea(_ s: PlayerSnapshot, handWidth: CGFloat, pileWidth: CGFloat, railWidth: CGFloat) -> some View {
        playScene(s, railWidth: railWidth) {
            VStack(spacing: 8) {
                // On iPad, drop the pile down from the top of the play area (this top spacer balances the
                // two below, so the hand still sits centered between the pile and the bottom). iPhone
                // keeps the pile at the top.
                // In portrait the pile is on the top page (see `tableLayout`); only the hand is here.
                if !isPortrait {
                    if hSizeClass == .regular { Spacer(minLength: 0) }

                    // The running count lives inside the play pile, freeing this space for bigger cards.
                    PlayPileView(snapshot: s, vm: vm, cardWidth: pileWidth)
                }

                // Center your hand in the space between the pile and the bottom of the screen (rather
                // than pinning it to the very bottom). The equal spacers around a fixed-height slot keep
                // the layout put even once you've played your last card, right up until the count.
                Spacer(minLength: 0)
                ZStack {
                    if !vm.peggingComplete && !s.yourHand.isEmpty {
                        HandView(cards: s.yourHand.sortedForDisplay(),
                                 isEnabled: { vm.isLegalPlay($0) },
                                 onTap: { vm.play($0) },
                                 cardWidth: handWidth)
                    }
                }
                .frame(height: handWidth * 1.45)
                Spacer(minLength: 0)
            }
        } action: {
            if vm.peggingComplete {
                if vm.youStartCount {
                    // Fold any pending slider points in before advancing (like the show's Continue),
                    // so last-card / go / 31 points aren't stranded when moving to the count.
                    RailButton(title: uncommittedLocal > 0
                               ? String(localized: "Add \(uncommittedLocal) & count the hands",
                                        comment: "Adds the pending slider points, then starts the show; %lld is the points")
                               : String(localized: "Count the hands", comment: "Button: move from the play to the show"),
                               railWidth: railWidth, tint: .cribGold) {
                        if uncommittedLocal > 0 {
                            GameFeedback.shared.play(.score)
                            vm.claim(uncommittedLocal, for: vm.snapshot.you)
                            clearScoreSignal += 1; uncommittedLocal = 0
                        } else {
                            GameFeedback.shared.play(.advance)
                        }
                        vm.advance()
                    }
                } else {
                    waitingLabel(String(localized: "Waiting for \(vm.name(of: vm.snapshot.lastToPlay ?? vm.snapshot.you)) to start the count…",
                                    comment: "The play is over; %@ is the player who moves on to the count"))
                }
            } else if vm.canSayGo {
                RailButton(title: String(localized: "Go", comment: "Button: you have no card to play. A cribbage call"),
                           railWidth: railWidth, tint: .orange, textColor: .white) {
                    GameFeedback.shared.play(.advance)
                    vm.sayGo()
                }
            } else if !s.isYourTurn && s.whoseTurn != nil {
                waitingLabel(String(localized: "Waiting for \(s.opponentName) to play…",
                                    comment: "Pegging: it is the other player's turn; %@ is their name"))
            }
        }
    }

    // MARK: Show

    @ViewBuilder private func showArea(_ s: PlayerSnapshot, pileWidth: CGFloat, railWidth: CGFloat) -> some View {
        let isCrib = s.phase == .showCrib
        // The crib adds a badge + backing, so shrink its cards only a hair.
        let cardW = isCrib ? pileWidth * 0.92 : pileWidth
        playScene(s, railWidth: railWidth) {
            HStack(alignment: .top, spacing: 16) {
                VStack(spacing: 4) {
                    Text("The Cut").font(captionFont).foregroundStyle(.white.opacity(0.7))
                    if let starter = s.starter { CardView(card: starter, width: cardW) }
                }
                VStack(spacing: 6) {
                    // The crib gets a distinct gold badge + backing so it's obvious it's the crib
                    // being counted (not another hand).
                    if isCrib {
                        Label(vm.cribLabel.uppercased(), systemImage: "square.stack.3d.up.fill")
                            .font(PlayText.sized(13, weight: .heavy, roomy: roomy))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 10).padding(.vertical, 3)
                            .background(Capsule().fill(Color.cribGold))
                    } else {
                        Text(verbatim: vm.showLabel).font(captionFont).foregroundStyle(.white.opacity(0.7))
                    }
                    // Cards deal out one-by-one as they're shown (re-triggers each show sub-phase).
                    // In the crib, each card carries a marker in the color of whoever discarded it.
                    DealtCardsRow(cards: vm.showCards.sortedForDisplay(), cardWidth: cardW, dealSignal: s.phase,
                                  marker: { card in
                                      guard isCrib, let owner = vm.cribOwner(of: card) else { return nil }
                                      return (color: vm.theme(for: owner).primary, name: vm.name(of: owner))
                                  })
                        .padding(isCrib ? 5 : 0)
                        .background {
                            if isCrib {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(Color.cribGold.opacity(0.12))
                                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .stroke(Color.cribGold.opacity(0.55), lineWidth: 1))
                            }
                        }
                }
            }
        } action: {
            if vm.youAreCounting {
                // Once points are pending the button itself says what will happen ("Add 15 & continue"),
                // so the standing instruction is dropped — it would only crowd the narrow rail, where
                // the taller two-line button needs the room.
                let wideRail = railWidth >= 300
                if uncommittedLocal == 0, wideRail || s.flags.isEmpty {
                    Group {
                        if s.scoringMode == .auto {
                            Text("Scored automatically", comment: "The app is keeping score, so there is nothing to add")
                        } else {
                            Text("Count it on your slider, then Continue", comment: "Instruction while counting a hand")
                        }
                    }
                        .font(PlayText.font(wideRail ? .title3 : .caption, phoneSize: 15, roomy: roomy))
                        .foregroundStyle(.white.opacity(0.7))
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                // With a pending slider value (confirm-after-release), the button adds it, then advances.
                // In manual modes a check button sits below to verify the count.
                RailButton(title: uncommittedLocal > 0
                           ? String(localized: "Add \(uncommittedLocal) & continue",
                                    comment: "Adds the pending slider points and moves on; %lld is the points")
                           : String(localized: "Continue", comment: "Move on to the next step"),
                           railWidth: railWidth, tint: .cribGold) {
                    if uncommittedLocal > 0 {
                        GameFeedback.shared.play(.score)
                        vm.claim(uncommittedLocal, for: vm.snapshot.you)
                        clearScoreSignal += 1; uncommittedLocal = 0
                    } else {
                        GameFeedback.shared.play(.advance)
                    }
                    vm.advance()
                }

                if s.scoringMode != .auto {
                    Button {
                        GameFeedback.shared.play(.advance)
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { showCheck = true }
                    } label: {
                        Label("Check", systemImage: "checkmark.circle.fill")
                            .font(wideRail ? .system(size: 26, weight: .bold, design: .rounded)
                                           : .system(size: 17, weight: .bold, design: .rounded))
                            .foregroundStyle(Color.cribGold)
                            .padding(.horizontal, wideRail ? 22 : 16)
                            .padding(.vertical, wideRail ? 14 : 11)
                            .background(Capsule().fill(Color.white.opacity(0.12)))
                            .overlay(Capsule().stroke(Color.cribGold.opacity(0.6), lineWidth: 1.2))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Check my count")
                }
            } else {
                waitingLabel(String(localized: "Waiting for \(vm.name(of: vm.showCountingPlayer ?? s.you)) to count…",
                                    comment: "%@ is the player counting their hand"))
            }
        }
    }

    // MARK: Hand complete

    @ViewBuilder private func handCompleteArea(_ s: PlayerSnapshot, railWidth: CGFloat) -> some View {
        playScene(s, railWidth: railWidth) {
            VStack(spacing: 10) {
                Text("Hand complete")
                    .font(PlayText.font(.title2, phoneSize: 22, weight: .bold, roomy: roomy)).foregroundStyle(.white)
                Text(verbatim: "\(s.yourName) \(s.yourScore)  •  \(s.opponentName) \(s.opponentScore)")
                    .font(PlayText.font(.title3, phoneSize: 20, roomy: roomy)).foregroundStyle(.white.opacity(0.85))
                    .multilineTextAlignment(.center)
            }
        } action: {
            // Only the next dealer starts the deal (the deal passes to the former pone).
            if vm.youStartNextDeal {
                RailButton(title: String(localized: "Deal next hand", comment: "Button: deal the next hand"),
                           railWidth: railWidth, tint: .cribGold) {
                    vm.advance()
                }
            } else {
                waitingLabel(String(localized: "Waiting for \(vm.name(of: vm.nextDealer)) to deal…",
                                    comment: "%@ is the next dealer's name"))
            }
        }
    }

    // MARK: Opponent-left overlay (an online opponent who never came back, or a nearby one who quit)

    @ViewBuilder private var opponentLeftOverlay: some View {
        ZStack {
            Color.black.opacity(0.65).ignoresSafeArea()
            VStack(spacing: 16) {
                Image(systemName: "wifi.slash").font(.system(size: 44)).foregroundStyle(.white)
                Text("Opponent left").font(.title2.weight(.bold)).foregroundStyle(.white)
                // Online now retries before giving up (re-inviting them back into the match), so this
                // is the end of that attempt rather than the first sign of trouble — say so.
                Group {
                    if vm.isOnline {
                        Text("We kept trying to get them back, but they didn't rejoin. This game can't be picked up from here.",
                             comment: "Shown when an online opponent never came back")
                    } else {
                        Text("\(vm.snapshot.opponentName) quit the game.",
                             comment: "Shown when a nearby opponent quit the game; %@ is their name")
                    }
                }
                    .font(.callout).foregroundStyle(.white.opacity(0.8))
                    .multilineTextAlignment(.center).frame(maxWidth: 360)
                Button("Back to menu") { onExit() }
                    .buttonStyle(.borderedProminent).tint(.cribGold).foregroundStyle(.black)
                    .controlSize(.large)
            }
            .padding(28)
        }
        .transition(.opacity)
    }

    /// Shown when "Play again" is tapped but the other player is gone — briefly explains, then the
    /// pending task returns to the menu (a "Back to menu" button skips the wait).
    @ViewBuilder private var playAgainUnavailableOverlay: some View {
        ZStack {
            Color.black.opacity(0.65).ignoresSafeArea()
            VStack(spacing: 16) {
                Image(systemName: "person.slash").font(.system(size: 44)).foregroundStyle(.white)
                Text("Opponent unavailable").font(.title2.weight(.bold)).foregroundStyle(.white)
                Text("The other player isn't available for another game. Returning to the menu…")
                    .font(.callout).foregroundStyle(.white.opacity(0.8))
                    .multilineTextAlignment(.center).frame(maxWidth: 360)
                Button("Back to menu") { vm.quit() }
                    .buttonStyle(.borderedProminent).tint(.cribGold).foregroundStyle(.black)
                    .controlSize(.large)
            }
            .padding(28)
        }
        .transition(.opacity)
    }

    // MARK: Check-my-count overlay

    /// Shows the correct count for the hand/crib being counted, so a manual scorer can verify.
    @ViewBuilder private func checkOverlay(_ s: PlayerSnapshot) -> some View {
        let flags = vm.checkScoreFlags
        let total = vm.checkScoreTotal
        ZStack {
            Color.black.opacity(0.6).ignoresSafeArea()
                .onTapGesture { withAnimation { showCheck = false } }

            VStack(spacing: 12) {
                Text("Correct count").font(.title3.weight(.bold)).foregroundStyle(.white)
                Text(verbatim: vm.showLabel).font(.caption).foregroundStyle(.white.opacity(0.7))

                if flags.isEmpty {
                    Text(verbatim: "0").font(.system(size: 46, weight: .heavy, design: .rounded)).foregroundStyle(Color.cribGold)
                    Text("Nothing scores in this hand.").font(.caption).foregroundStyle(.white.opacity(0.7))
                } else {
                    ScrollView {
                        VStack(spacing: 6) {
                            ForEach(Array(flags.enumerated()), id: \.offset) { _, f in
                                HStack {
                                    Text(f.localizedDetail).font(.callout).foregroundStyle(.white.opacity(0.9))
                                    Spacer(minLength: 16)
                                    Text(verbatim: "+\(f.points)").font(.callout.weight(.heavy)).foregroundStyle(Color.cribGold)
                                }
                            }
                        }
                    }
                    .frame(maxWidth: 300).frame(maxHeight: 150)
                    Rectangle().fill(.white.opacity(0.15)).frame(height: 1).frame(maxWidth: 300)
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(verbatim: "\(total)").font(.system(size: 44, weight: .heavy, design: .rounded)).foregroundStyle(Color.cribGold)
                        // Two keys rather than one inflected string: the number is already on screen
                        // in the big face above, so only the bare noun belongs here.
                        Group {
                            if total == 1 {
                                Text("point", comment: "Unit after a score of one, e.g. '1 point'")
                            } else {
                                Text("points", comment: "Unit after a score of more than one, e.g. '12 points'")
                            }
                        }
                        .font(.caption).foregroundStyle(.white.opacity(0.7))
                    }
                }

                Button("Got it") { withAnimation { showCheck = false } }
                    .buttonStyle(.borderedProminent).tint(.cribGold).foregroundStyle(.black)
                    .padding(.top, 2)
            }
            .padding(24)
            .frame(maxWidth: 380)
            .background(
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .stroke(Color.cribGold.opacity(0.4), lineWidth: 1))
            )
            .padding(24)
        }
        .transition(.opacity)
    }

    // MARK: Winner overlay (Criboard's confetti + skunk celebration)

    @ViewBuilder private func winnerOverlay(_ s: PlayerSnapshot) -> some View {
        if let info = vm.winnerInfo {
            // Pass-and-play shows the winner celebration; networked shows each device its own result.
            let youWon = vm.isLoopback || info.winner == s.you
            if youWon {
                WinnerOverlay(
                    winner: info.winner,
                    skunk: info.skunk,
                    winnerTheme: vm.theme(for: info.winner),
                    winnerName: vm.name(of: info.winner),
                    canReplay: !vm.scoreLog.isEmpty,
                    opponentLeft: vm.opponentLeft,
                    onPlayAgain: { attemptPlayAgain() },
                    onReplay: { withAnimation { showManualReplay = true } },
                    onExit: { vm.quit() }
                )
                // Ask for a rating on a win, once the celebration has had a moment to land.
                .task {
                    guard vm.reviewPromptDue else { return }
                    try? await Task.sleep(for: .seconds(2.5))
                    guard !Task.isCancelled, vm.reviewPromptDue else { return }
                    vm.reviewPromptShown()
                    requestReview()
                }
            } else {
                LoserOverlay(
                    winnerName: vm.name(of: info.winner),
                    skunk: info.skunk,
                    canReplay: !vm.scoreLog.isEmpty,
                    opponentLeft: vm.opponentLeft,
                    onPlayAgain: { attemptPlayAgain() },
                    onReplay: { withAnimation { showManualReplay = true } },
                    onExit: { vm.quit() }
                )
            }
        }
    }

    /// The scoring replay — steps through every score of the game. Shown before the win screen (auto
    /// option) or from the win screen's "Replay scoring" button.
    @ViewBuilder private func replayOverlay(_ s: PlayerSnapshot, isPreWin: Bool) -> some View {
        ScoringReplayView(
            events: vm.scoreLog,
            p1Name: vm.name(of: .one), p2Name: vm.name(of: .two),
            p1Theme: vm.theme(for: .one), p2Theme: vm.theme(for: .two),
            onFinish: {
                replayWatchdog?.cancel()
                withAnimation {
                    // Pre-win: reveal the win screen (which now fires its celebration). Manual: just
                    // dismiss back to the already-visible win screen.
                    if isPreWin { preWinReplayShown = true }
                    showManualReplay = false
                }
            }
        )
        .transition(.opacity)
    }
}

// MARK: - Rail button

/// A primary button for the action rail. The rail is narrow (156pt on iPhone) while the labels can get
/// long — "Add 15 & continue", "Add 15 & count the hands", "Send 2 to Ann's crib" — so the label wraps
/// to two lines and shrinks a little instead of running off the end of the rail, which spills over the
/// screen edge and reads as the text being cut off.
///
/// `railWidth` is the hard bound: the button is only ever as wide as the rail it sits in, less a little
/// breathing room, and never wider than `maxWidth` so it doesn't stretch across a roomy iPad rail.
///
/// A concrete view (rather than a method on `GameTableView` returning `some View`) so its modifier chain
/// and width arithmetic are type-checked once here instead of at every call site — the phase functions
/// are already close to what the Swift type-checker will do quickly.
private struct RailButton: View {
    let title: String
    let railWidth: CGFloat
    let tint: Color
    var textColor: Color = .black
    var disabled: Bool = false
    /// Shrink the title onto one line rather than wrapping it — for a button under the cards, where
    /// every point of height is the cards'.
    var singleLine: Bool = false
    let action: () -> Void

    /// How big the type can be is a question about the rail, not about the device: an iPad in Split
    /// View, or in portrait, has a much narrower rail than one in full-screen landscape. Sizing this
    /// from the vertical size class while the rail's width came from the horizontal one is what sent
    /// the Continue button off the edge of a standard iPad.
    private enum Room { case phone, medium, wide }
    private var room: Room {
        if railWidth >= 300 { return .wide }
        if railWidth >= 210 { return .medium }
        return .phone
    }

    private var titleFont: Font {
        switch room {
        case .wide:   .system(size: 34, weight: .bold, design: .rounded)
        case .medium: .system(size: 22, weight: .bold, design: .rounded)
        case .phone:  .system(size: 19, weight: .bold, design: .rounded)
        }
    }

    private var verticalPadding: CGFloat {
        switch room {
        case .wide:   22
        case .medium: 10
        case .phone:  6
        }
    }

    /// Never wider than this, so a button doesn't stretch across a roomy rail.
    private var widthCap: CGFloat {
        switch room {
        case .wide:   420
        case .medium: 300
        case .phone:  240
        }
    }

    var body: some View {
        let cap: CGFloat = widthCap
        let width: CGFloat = min(railWidth - 8, cap)
        Button(action: action) {
            Text(title)
                .font(titleFont)
                .lineLimit(singleLine ? 1 : 2)
                .minimumScaleFactor(0.6)
                .multilineTextAlignment(.center)
                // Without this the bordered style hands the label a single line's height, so a long
                // title truncates ("Add 15 & count the…") instead of wrapping onto a second line.
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity)
                .padding(.vertical, verticalPadding)
        }
        .buttonStyle(.borderedProminent)
        .tint(tint)
        .foregroundStyle(textColor)
        .controlSize(.large)
        .disabled(disabled)
        .frame(maxWidth: width)
    }
}

// MARK: - Dealt cards row (show phase)

/// Renders the counted cards dealing out one at a time — each drops in from above with a spring —
/// so the hand (and the crib) is clearly presented as it's shown. Re-deals whenever `dealSignal`
/// changes (pone hand → dealer hand → crib).
private struct DealtCardsRow: View {
    let cards: [Card]
    let cardWidth: CGFloat
    let dealSignal: GamePhase
    /// Optional per-card marker drawn just below the card — used by the crib to show, in each
    /// player's color, who put that card in. Returns nil for cards that shouldn't be marked.
    var marker: (Card) -> (color: Color, name: String)? = { _ in nil }
    @State private var revealed = DealtCardsRow.initialRevealed

    /// Normally nothing is revealed until the deal-in animation runs. The App Store screenshot
    /// previews start fully dealt instead: a preview snapshot is taken on the first frame, where the
    /// animation has revealed no cards at all, leaving an empty table in the shot.
    private static var initialRevealed: Int {
#if DEBUG
        dealsCardsInstantly ? Int.max : 0
#else
        0
#endif
    }

    var body: some View {
        HStack(spacing: 8) {
            ForEach(Array(cards.enumerated()), id: \.element.id) { idx, card in
                let shown = idx < revealed
                VStack(spacing: 4) {
                    CardView(card: card, width: cardWidth)
                    if let marker = marker(card) {
                        Capsule()
                            .fill(marker.color)
                            .frame(width: cardWidth * 0.55, height: 4)
                            .overlay(Capsule().stroke(.black.opacity(0.25), lineWidth: 0.5))
                            .accessibilityElement()
                            .accessibilityLabel("From \(marker.name)")
                    }
                }
                .opacity(shown ? 1 : 0)
                .scaleEffect(shown ? 1 : 0.6, anchor: .top)
                .offset(y: shown ? 0 : -60)
                .rotationEffect(.degrees(shown ? 0 : (idx.isMultiple(of: 2) ? -10 : 10)))
                .animation(.spring(response: 0.45, dampingFraction: 0.68), value: revealed)
            }
        }
        .task(id: dealSignal) {
#if DEBUG
            if dealsCardsInstantly { revealed = cards.count; return }
#endif
            revealed = 0
            guard !cards.isEmpty else { return }
            // One riffle for the whole deal-out. Per-card feedback fired a synchronous Core Haptics
            // start() on every card, which stalled the reveal animation on iPhone (iPads have no
            // haptics, so they stayed smooth) — the start-of-round deal has no per-card feedback and
            // is smooth, so we match it here.
            GameFeedback.shared.play(.deal)
            try? await Task.sleep(for: .milliseconds(140))
            for i in 1...cards.count {
                revealed = i
                try? await Task.sleep(for: .milliseconds(105))
            }
        }
    }
}

// MARK: - Feedback handlers

/// The cluster of state-driven feedback `onChange` handlers, pulled into its own `ViewModifier`.
/// Keeping these out of the main view body is what stops the Swift type-checker from blowing up on
/// one enormous modifier chain (which turned builds into multi-minute affairs).
private struct FeedbackHandlers: ViewModifier {
    let vm: GameViewModel
    let onCardPlay: () -> Void
    let onCutTap: () -> Void
    let onDeckLift: () -> Void
    let onPhase: (GamePhase, GamePhase) -> Void
    let onCutForDeal: ([PlayerID: Card], [PlayerID: Card]) -> Void
    let onPegEvent: () -> Void
    let onClaimTick: () -> Void
    let onOpponentOut: () -> Void
    let onAppear: () -> Void

    private var live: Bool { !vm.snapshotIsCatchUp }

    func body(content: Content) -> some View {
        content
            .onAppear(perform: onAppear)
            // Preview the opponent's "+X" for 3s before their score updates on this device.
            // Every moment below is skipped on a catch-up snapshot (joining or rejoining a game under
            // way): those changes are the game arriving, not anything that just happened.
            .onChange(of: vm.snapshot.claimTick) { _, _ in if live { onClaimTick() } }
            // Tactile + audio feedback, driven by the state so BOTH devices feel each moment of play.
            .onChange(of: vm.snapshot.playSequence.count) { old, new in if live && new > old { onCardPlay() } }
            .onChange(of: vm.snapshot.cutForDeal.count) { old, new in if live && new > old { onCutTap() } }
            // The whole dict, not the count: a tie is a non-empty → empty transition, and telling the
            // players about it needs the tied card, not just that something changed.
            .onChange(of: vm.snapshot.cutForDeal) { old, new in if live { onCutForDeal(old, new) } }
            .onChange(of: vm.snapshot.starterCutLifted) { old, new in if live && new && !old { onDeckLift() } }
            .onChange(of: vm.snapshot.phase) { old, new in onPhase(old, new) }
            .onChange(of: vm.pegEventTick) { old, new in if live && new > old { onPegEvent() } }
            .onChange(of: vm.snapshot.opponentHandCount) { old, new in if live && new == 0 && old > 0 { onOpponentOut() } }
    }
}

// MARK: - Previews

// Every preview below drives a real game through `GameViewModel.loopback`, which is debug-only (a
// shipping build is two-phone, so single-device play is compiled out) — hence the `#if DEBUG` around
// the whole preview section.
#if DEBUG

private struct GameTablePreview: View {
    @State private var vm: GameViewModel = {
        let vm = GameViewModel.loopback(names: [.one: "Ann", .two: "Ben"],
                                        colorIDs: [.one: 1, .two: 7], seed: 42, scoringMode: .feedback)
        vm.cut(); vm.cut(); vm.advance()          // both cut, then deal
        for _ in 0..<2 where vm.snapshot.phase == .discardToCrib {   // both discard 2 → starter cut
            let hand = vm.snapshot.yourHand
            if hand.count >= 2 { vm.toggleDiscard(hand[0]); vm.toggleDiscard(hand[1]); vm.confirmDiscard() }
        }
        if vm.snapshot.phase == .cutStarter { vm.liftCut(); vm.revealStarter() }   // pone cuts, dealer reveals → pegging
        var guardCount = 0                        // play out pegging → the show
        while vm.snapshot.phase == .pegging && !vm.peggingComplete {
            guardCount += 1; if guardCount > 60 { break }
            let s = vm.snapshot
            let legal = CribbageScorer.legalPlays(hand: s.yourHand, count: s.runningCount)
            if let c = legal.min(by: { $0.countingValue < $1.countingValue }) { vm.play(c) } else { vm.sayGo() }
        }
        if vm.peggingComplete { vm.advance() }    // → showPone (count the pone's hand)
        return vm
    }()
    var body: some View { GameTableView(vm: vm) }
}

#Preview(traits: .landscapeLeft) {
    GameTablePreview()
}

// The opening screen: nobody has cut yet, so the rail holds the tall "tap to cut" card.
private struct CutForDealPreview: View {
    @State private var vm: GameViewModel = GameViewModel.loopback(
        names: [.one: "Ann", .two: "Ben"], colorIDs: [.one: 1, .two: 7], seed: 42, scoringMode: .feedback)
    var body: some View { GameTableView(vm: vm) }
}

#Preview("Cut for deal", traits: .landscapeLeft) {
    CutForDealPreview()
}

private struct AutoScoreboardPreview: View {
    @State private var vm: GameViewModel = {
        let vm = GameViewModel.loopback(names: [.one: "Ann", .two: "Ben"],
                                        colorIDs: [.one: 1, .two: 7], seed: 42, scoringMode: .auto)
        vm.cut(); vm.cut(); vm.advance()
        for _ in 0..<2 where vm.snapshot.phase == .discardToCrib {
            let hand = vm.snapshot.yourHand
            if hand.count >= 2 { vm.toggleDiscard(hand[0]); vm.toggleDiscard(hand[1]); vm.confirmDiscard() }
        }
        if vm.snapshot.phase == .cutStarter { vm.liftCut(); vm.revealStarter() }
        var guardCount = 0                        // play out pegging → the show (count the hands)
        while vm.snapshot.phase == .pegging && !vm.peggingComplete {
            guardCount += 1; if guardCount > 60 { break }
            let s = vm.snapshot
            let legal = CribbageScorer.legalPlays(hand: s.yourHand, count: s.runningCount)
            if let c = legal.min(by: { $0.countingValue < $1.countingValue }) { vm.play(c) } else { vm.sayGo() }
        }
        if vm.peggingComplete { vm.advance() }    // → showPone
        return vm
    }()
    var body: some View { GameTableView(vm: vm) }
}

#Preview("Auto scoreboard", traits: .landscapeLeft) {
    AutoScoreboardPreview()
}

// The manual starter cut, stopped with the pone about to lift the deck.
private struct StarterCutPreview: View {
    @State private var vm: GameViewModel = {
        let vm = GameViewModel.loopback(names: [.one: "Ann", .two: "Ben"],
                                        colorIDs: [.one: 1, .two: 7], seed: 42, scoringMode: .feedback)
        vm.cut(); vm.cut(); vm.advance()
        for _ in 0..<2 where vm.snapshot.phase == .discardToCrib {
            let hand = vm.snapshot.yourHand
            if hand.count >= 2 { vm.toggleDiscard(hand[0]); vm.toggleDiscard(hand[1]); vm.confirmDiscard() }
        }
        return vm   // stops at .cutStarter, not yet lifted
    }()
    var body: some View { GameTableView(vm: vm) }
}

#Preview("Starter cut", traits: .landscapeLeft) {
    StarterCutPreview()
}

// The starter cut after the pone has lifted — the dealer is about to turn up the cut.
private struct StarterRevealPreview: View {
    @State private var vm: GameViewModel = {
        let vm = GameViewModel.loopback(names: [.one: "Ann", .two: "Ben"],
                                        colorIDs: [.one: 1, .two: 7], seed: 42, scoringMode: .feedback)
        vm.cut(); vm.cut(); vm.advance()
        for _ in 0..<2 where vm.snapshot.phase == .discardToCrib {
            let hand = vm.snapshot.yourHand
            if hand.count >= 2 { vm.toggleDiscard(hand[0]); vm.toggleDiscard(hand[1]); vm.confirmDiscard() }
        }
        vm.liftCut()   // pone has lifted; dealer now reveals
        return vm
    }()
    var body: some View { GameTableView(vm: vm) }
}

#Preview("Starter reveal", traits: .landscapeLeft) {
    StarterRevealPreview()
}

// Mid-pegging, stopped just after a lap reset so the delineation line between the finished lap and the
// current one is visible.
private struct PeggingLapPreview: View {
    @State private var vm: GameViewModel = {
        let vm = GameViewModel.loopback(names: [.one: "Ann", .two: "Ben"],
                                        colorIDs: [.one: 1, .two: 7], seed: 13, scoringMode: .feedback)
        vm.cut(); vm.cut(); vm.advance()
        for _ in 0..<2 where vm.snapshot.phase == .discardToCrib {
            let hand = vm.snapshot.yourHand
            if hand.count >= 2 { vm.toggleDiscard(hand[0]); vm.toggleDiscard(hand[1]); vm.confirmDiscard() }
        }
        if vm.snapshot.phase == .cutStarter { vm.liftCut(); vm.revealStarter() }
        var guardCount = 0
        while vm.snapshot.phase == .pegging && !vm.peggingComplete {
            guardCount += 1; if guardCount > 40 { break }
            let s = vm.snapshot
            // Stop once a lap has finished (some cards out of play) and the new lap has begun.
            if s.playSequence.count - s.lapCardCount > 0 && s.lapCardCount > 0 { break }
            let legal = CribbageScorer.legalPlays(hand: s.yourHand, count: s.runningCount)
            if let c = legal.min(by: { $0.countingValue < $1.countingValue }) { vm.play(c) } else { vm.sayGo() }
        }
        return vm
    }()
    var body: some View { GameTableView(vm: vm) }
}

#Preview("Pegging lap divider", traits: .landscapeLeft) {
    PeggingLapPreview()
}

// Game over — the winner celebration overlay.
private struct WinnerPreview: View {
    @State private var vm: GameViewModel = {
        let vm = GameViewModel.loopback(names: [.one: "Ann", .two: "Ben"],
                                        colorIDs: [.one: 1, .two: 7], seed: 42, scoringMode: .feedback)
        vm.cut(); vm.cut(); vm.advance()
        for _ in 0..<2 where vm.snapshot.phase == .discardToCrib {
            let hand = vm.snapshot.yourHand
            if hand.count >= 2 { vm.toggleDiscard(hand[0]); vm.toggleDiscard(hand[1]); vm.confirmDiscard() }
        }
        if vm.snapshot.phase == .cutStarter { vm.liftCut(); vm.revealStarter() }
        vm.claim(24, for: .two)          // give Ben a respectable score
        vm.claim(121, for: .one)         // Ann goes out — winner celebration
        return vm
    }()
    var body: some View { GameTableView(vm: vm) }
}

#Preview("Winner", traits: .landscapeLeft) {
    WinnerPreview()
}

// The crib being counted — distinct gold badge + backing, cards dealing out.
private struct CribShowPreview: View {
    @State private var vm: GameViewModel = {
        let vm = GameViewModel.loopback(names: [.one: "Ann", .two: "Ben"],
                                        colorIDs: [.one: 1, .two: 7], seed: 42, scoringMode: .feedback)
        vm.cut(); vm.cut(); vm.advance()
        for _ in 0..<2 where vm.snapshot.phase == .discardToCrib {
            let hand = vm.snapshot.yourHand
            if hand.count >= 2 { vm.toggleDiscard(hand[0]); vm.toggleDiscard(hand[1]); vm.confirmDiscard() }
        }
        if vm.snapshot.phase == .cutStarter { vm.liftCut(); vm.revealStarter() }
        var g = 0
        while vm.snapshot.phase == .pegging && !vm.peggingComplete {
            g += 1; if g > 60 { break }
            let s = vm.snapshot
            let legal = CribbageScorer.legalPlays(hand: s.yourHand, count: s.runningCount)
            if let c = legal.min(by: { $0.countingValue < $1.countingValue }) { vm.play(c) } else { vm.sayGo() }
        }
        if vm.peggingComplete { vm.advance() }   // → showPone
        vm.advance()                             // → showDealer
        vm.advance()                             // → showCrib
        return vm
    }()
    var body: some View { GameTableView(vm: vm) }
}

#Preview("Crib show", traits: .landscapeLeft) {
    CribShowPreview()
}

#endif

