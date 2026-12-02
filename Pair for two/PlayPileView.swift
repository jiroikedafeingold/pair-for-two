import SwiftUI

/// The shared table center during pegging: the cut card set off to the side (it counts for everyone's
/// hands but is never played during the pegging), the running count, the sequence of played cards
/// (visible to both players), and a face-down crib indicator.
struct PlayPileView: View {
    let snapshot: PlayerSnapshot
    var vm: GameViewModel
    var cardWidth: CGFloat = 60
    /// Regular height is an iPad, where the labels are drawn much larger — see `PlayText`.
    @Environment(\.verticalSizeClass) private var vSizeClass
    private var roomy: Bool { vSizeClass == .regular }
    private var labelFont: Font { PlayText.sized(13, weight: .semibold, roomy: roomy) }

    var body: some View {
        HStack(alignment: .top, spacing: cardWidth * 0.5) {
            cutStack      // labeled "The Cut" + the extra spacing keeps it clearly apart from the play
            playedStack
            cribStack
        }
    }

    // MARK: The cut card (off to the side — counts for hands, but isn't played)

    private var cutStack: some View {
        VStack(spacing: 6) {
            Text("The Cut").font(labelFont).foregroundStyle(Color.cribGold)
            if let cut = snapshot.starter {
                RankSuitTile(card: cut, width: cardWidth)
            } else {
                CardView(card: nil, faceUp: false, width: cardWidth)
            }
        }
    }

    // MARK: Played cards + running count

    private var playedStack: some View {
        VStack(spacing: 6) {
            // Running count lives here (frees vertical space above the play area for bigger cards).
            Text("Count \(snapshot.runningCount)")
                .font(PlayText.sized(14, weight: .bold, roomy: roomy)).monospacedDigit()
                .foregroundStyle(.white)
                .lineLimit(1).fixedSize()
                .padding(.horizontal, 10).padding(.vertical, 2)
                .background(Capsule().fill(Color.black.opacity(0.4)))

            if snapshot.playSequence.isEmpty {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [5]))
                    .foregroundStyle(.white.opacity(0.25))
                    .frame(width: cardWidth * 2.2, height: cardWidth * 1.45)
                    .overlay(Text("Play area").font(PlayText.sized(13, roomy: roomy))
                        .foregroundStyle(.white.opacity(0.4)))
            } else {
                // One group per count, with a divider between each. Cards from a count that has been
                // reset (a go or 31) are grayed out; the current count stays full-strength. Once the
                // play is over the last count stays bright, but its dividers remain.
                let laps = self.laps
                let lastIsLive = snapshot.lapCardCount > 0
                    || snapshot.phase != .pegging || snapshot.whoseTurn == nil
                HStack(spacing: 8) {
                    ForEach(laps.indices, id: \.self) { i in
                        if i > 0 { lapDivider }
                        laneRow(laps[i], isOld: !(i == laps.count - 1 && lastIsLive))
                    }
                    // The count has just reset and nobody has led yet: the divider still marks where
                    // the new count starts.
                    if !lastIsLive { lapDivider }
                }
            }
        }
    }

    /// The hand's played cards split into laps (one per count). The current lap is the trailing
    /// `lapCardCount` cards; earlier boundaries are recovered from the cards themselves — a lap ends
    /// at 31, or before a card that wouldn't have fit (the count only resets on a go once neither
    /// player can lay, so whoever leads next always holds only cards that overflow the old count).
    private var laps: [[PlayedCard]] {
        let sequence = snapshot.playSequence
        let finishedCount = max(0, sequence.count - snapshot.lapCardCount)
        var laps: [[PlayedCard]] = []
        var current: [PlayedCard] = []
        var count = 0
        for pc in sequence.prefix(finishedCount) {
            let value = pc.card.countingValue
            if count + value > 31 { laps.append(current); current = []; count = 0 }
            current.append(pc)
            count += value
            if count == 31 { laps.append(current); current = []; count = 0 }
        }
        if !current.isEmpty { laps.append(current) }
        if snapshot.lapCardCount > 0 { laps.append(Array(sequence.suffix(snapshot.lapCardCount))) }
        return laps.filter { !$0.isEmpty }
    }

    /// A run of played cards as simplified rank+suit tiles (readable at this small size), lightly
    /// overlapped so each rank stays visible, each with a color bar showing who played it. A lap whose
    /// count has been reset is grayed out — still readable, but clearly out of play.
    private func laneRow(_ cards: [PlayedCard], isOld: Bool) -> some View {
        HStack(spacing: -cardWidth * 0.28) {
            ForEach(cards) { pc in
                RankSuitTile(card: pc.card,
                             width: cardWidth,
                             isHighlighted: !isOld && pc == snapshot.playSequence.last)
                    .overlay(alignment: .bottom) {
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .fill(vm.theme(for: pc.player).primary)
                            .frame(height: max(3, cardWidth * 0.07))
                            .padding(.horizontal, cardWidth * 0.12)
                            .padding(.bottom, cardWidth * 0.05)
                    }
            }
        }
        // Dimmed rather than faded, so the overlapped tiles don't show through each other.
        .saturation(isOld ? 0 : 1)
        .brightness(isOld ? -0.32 : 0)
    }

    /// The line delineating finished laps from the current one.
    private var lapDivider: some View {
        RoundedRectangle(cornerRadius: 1, style: .continuous)
            .fill(Color.cribGold.opacity(0.55))
            .frame(width: 2, height: cardWidth * 1.35)
    }

    // MARK: Crib

    private var cribStack: some View {
        VStack(spacing: 6) {
            // The dot is the dealer's color — the same language as the bars under the played cards,
            // so "whose crib is that?" has the same answer as "who played that card?".
            HStack(spacing: 4) {
                Circle()
                    .fill(vm.theme(for: snapshot.dealer).primary)
                    .frame(width: 7, height: 7)
                Text("Crib").font(labelFont).foregroundStyle(Color.cribGold)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: vm.cribLabel))
            ZStack {
                if let crib = snapshot.crib {          // revealed at the show
                    HStack(spacing: -cardWidth * 0.6) {
                        ForEach(crib) { CardView(card: $0, width: cardWidth) }
                    }
                } else {
                    ForEach(0..<max(snapshot.cribCount, 1), id: \.self) { i in
                        CardView(card: nil, faceUp: false, width: cardWidth)
                            .offset(x: CGFloat(i) * 3, y: CGFloat(i) * 3)
                    }
                }
            }
            .opacity(snapshot.cribCount == 0 && snapshot.crib == nil ? 0.3 : 1)
        }
    }
}
