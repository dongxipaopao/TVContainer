import SwiftUI

/// Metrics matching the tvOS Home Screen app tile. The artwork itself is
/// exactly 400×240 pt (the 16:9 tvOS app-icon size); the name lives in a
/// fixed-height strip underneath so revealing it on focus never shifts the
/// grid.
enum TVHomeTileMetrics {
    static let artworkWidth: CGFloat = 400
    static let artworkHeight: CGFloat = 240
    static let cornerRadius: CGFloat = 20
    static let columnSpacing: CGFloat = 40
    static let rowSpacing: CGFloat = 44
    static let columns = 4
}

/// Button style for home tiles that renders the label verbatim — no
/// background, plate, border, or focused-state decoration of any kind.
///
/// This must not be `.plain`: on tvOS PlainButtonStyle still decorates
/// its focused state with a pale rounded-rectangle highlight plate
/// behind the whole label (artwork + name strip), which is exactly the
/// white frame seen on device in 1.0.23–1.0.25. `focusEffectDisabled`
/// only turns off the system focus effect (scale/shadow/halo); it does
/// not remove a button style's own focused background, so adding it in
/// 1.0.23 left the plate in place. A custom style whose body is just
/// the label leaves nothing that can draw a plate: focus feedback is
/// solely the artwork scaling up in the card below, like tvOS Home.
struct TVTileButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .focusEffectDisabled(true)
            .opacity(configuration.isPressed ? 0.85 : 1)
    }
}

/// A tvOS Home Screen style tile: 400×240 artwork with the app name shown
/// only while the tile is focused (or lifted in edit mode). The name is
/// bare text with a shadow — no plate behind it — and the focus lift is
/// applied to the artwork only, so nothing draws a bar under the tile.
struct TVGuestCard: View {
    let app: TVGuest
    var showName: Bool = false
    var focused: Bool = false
    var rotation: Double = 0
    var lifted: Bool = false
    var stackTarget: Bool = false

    var body: some View {
        VStack(spacing: 14) {
            TVTileArtwork(app: app)
                .overlay {
                    if stackTarget {
                        RoundedRectangle(cornerRadius: TVHomeTileMetrics.cornerRadius)
                            .strokeBorder(.blue, lineWidth: 4)
                    }
                }
                .scaleEffect(focused && !lifted ? 1.08 : 1)
                .shadow(color: .black.opacity(lifted ? 0.55 : (focused ? 0.5 : 0.28)),
                        radius: lifted ? 28 : (focused ? 24 : 14),
                        y: lifted ? 16 : (focused ? 12 : 8))
            Text(app.name)
                .font(.headline.weight(.semibold))
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.85), radius: 8, y: 2)
                .lineLimit(1)
                .frame(width: TVHomeTileMetrics.artworkWidth, height: 34)
                .opacity(showName ? 1 : 0)
                .offset(y: showName ? 0 : 6)
        }
        .rotationEffect(.degrees(rotation))
        .scaleEffect(lifted ? 1.06 : 1)
        .animation(.easeOut(duration: 0.18), value: showName)
        .animation(.easeOut(duration: 0.18), value: lifted)
        .animation(.easeOut(duration: 0.18), value: focused)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(app.name)
    }
}

/// The 400×240 artwork shared by app tiles and folder previews.
struct TVTileArtwork: View {
    let app: TVGuest

    var body: some View {
        Group {
            if let icon = app.icon {
                Image(uiImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFill()
            } else {
                ZStack {
                    Rectangle().fill(.blue.gradient)
                    Image(systemName: "app.dashed")
                        .font(.system(size: 80))
                        .foregroundStyle(.white)
                }
            }
        }
        .frame(width: TVHomeTileMetrics.artworkWidth,
               height: TVHomeTileMetrics.artworkHeight)
        .clipped()
        .clipShape(RoundedRectangle(cornerRadius: TVHomeTileMetrics.cornerRadius))
    }
}

/// A folder tile in the same 400×240 footprint: a frosted tile holding a
/// 3×2 preview of the contained apps' artwork, name shown only on focus.
struct TVFolderCard: View {
    let name: String
    let apps: [TVGuest]
    var showName: Bool = false
    var focused: Bool = false
    var rotation: Double = 0
    var lifted: Bool = false
    var stackTarget: Bool = false

    var body: some View {
        VStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: TVHomeTileMetrics.cornerRadius)
                    .fill(.white.opacity(0.16))
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(112), spacing: 12), count: 3),
                          spacing: 12) {
                    ForEach(Array(apps.prefix(6))) { app in
                        Group {
                            if let icon = app.icon {
                                Image(uiImage: icon)
                                    .resizable()
                                    .interpolation(.high)
                                    .scaledToFill()
                            } else {
                                ZStack {
                                    Rectangle().fill(.blue.gradient)
                                    Image(systemName: "app.dashed")
                                        .font(.system(size: 28))
                                        .foregroundStyle(.white)
                                }
                            }
                        }
                        .frame(width: 112, height: 67)
                        .clipped()
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                }
                .padding(20)
            }
            .frame(width: TVHomeTileMetrics.artworkWidth,
                   height: TVHomeTileMetrics.artworkHeight)
            .overlay {
                if stackTarget {
                    RoundedRectangle(cornerRadius: TVHomeTileMetrics.cornerRadius)
                        .strokeBorder(.blue, lineWidth: 4)
                }
            }
            .scaleEffect(focused && !lifted ? 1.08 : 1)
            .shadow(color: .black.opacity(lifted ? 0.55 : (focused ? 0.5 : 0.28)),
                    radius: lifted ? 28 : (focused ? 24 : 14),
                    y: lifted ? 16 : (focused ? 12 : 8))
            Text(name)
                .font(.headline.weight(.semibold))
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.85), radius: 8, y: 2)
                .lineLimit(1)
                .frame(width: TVHomeTileMetrics.artworkWidth, height: 34)
                .opacity(showName ? 1 : 0)
                .offset(y: showName ? 0 : 6)
        }
        .rotationEffect(.degrees(rotation))
        .scaleEffect(lifted ? 1.06 : 1)
        .animation(.easeOut(duration: 0.18), value: showName)
        .animation(.easeOut(duration: 0.18), value: lifted)
        .animation(.easeOut(duration: 0.18), value: focused)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(name), folder, \(apps.count) apps")
    }
}

// Different icon shapes get different card widths. Wrap complete cards into
// rows instead of stretching every card to an adaptive grid column's width.
// Retained for the icon preview tests; the Apps grid itself now uses the
// fixed tvOS Home Screen tile metrics above.
struct TVAppFlowLayout: Layout {
    var spacing: CGFloat = 40
    var rowSpacing: CGFloat = 44

    private func positions(width: CGFloat, subviews: Subviews) -> (points: [CGPoint], size: CGSize) {
        var points: [CGPoint] = []
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > width {
                x = 0
                y += rowHeight + rowSpacing
                rowHeight = 0
            }
            points.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return (points, CGSize(width: width, height: y + rowHeight))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 1200
        return positions(width: width, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let result = positions(width: bounds.width, subviews: subviews)
        for (index, view) in subviews.enumerated() {
            let point = result.points[index]
            view.place(at: CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y),
                       anchor: .topLeading, proposal: ProposedViewSize(view.sizeThatFits(.unspecified)))
        }
    }
}
