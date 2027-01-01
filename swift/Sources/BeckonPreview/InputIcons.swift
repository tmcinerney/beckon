import SwiftUI

/// Interpret Input's saved icon identifiers. The action name stays in the
/// inspector and accessible label, so two halves can share one visible legend.
extension KeyLegend {
    static func saved(_ id: String) -> KeyLegend? {
        guard id.hasPrefix("icon-"), let end = id.lastIndex(of: "-"), end > id.index(id.startIndex, offsetBy: 4)
        else { return nil }
        let name = String(id[..<end].dropFirst(5))
        if name.count == 1, name.first?.isNumber == true { return KeyLegend(name) }
        switch name {
        case "robot": return KeyLegend("", artwork: .robot)
        case "searchengin": return KeyLegend("", "magnifyingglass", artwork: .search)
        default: return symbolNames[name].map { KeyLegend("", $0) }
        }
    }

    static let symbolNames: [String: String] = [
        "arrow-down-long": "arrow.down", "arrow-left": "arrow.left",
        "arrow-right": "arrow.right", "arrow-up-long": "arrow.up",
        "arrow-rotate-left": "arrow.uturn.backward", "arrow-rotate-right": "arrow.uturn.forward",
        "arrows-left-right-to-line": "arrow.left.and.right", "arrows-turn-to-dots": "arrow.triangle.branch",
        "camera": "camera.fill", "chevron-up": "chevron.up", "chevron-down": "chevron.down",
        "circle-arrow-left": "arrow.left.circle.fill", "circle-arrow-right": "arrow.right.circle.fill",
        "circle-chevron-left": "chevron.left.circle.fill", "circle-chevron-right": "chevron.right.circle.fill",
        "circle-play": "play.circle.fill", "circle-xmark": "xmark.circle.fill",
        "code-branch": "arrow.triangle.branch", "columns": "rectangle.split.2x1",
        "compass": "location.north.circle", "copy": "doc.on.doc", "desktop": "desktopcomputer",
        "envelope": "envelope.fill", "eraser": "eraser.fill", "expand": "viewfinder",
        "file-lines": "doc.text", "fish": "fish.fill", "house": "house", "keyboard": "keyboard",
        "list": "list.bullet", "magnifying-glass": "magnifyingglass",
        "magnifying-glass-minus": "minus.magnifyingglass", "magnifying-glass-plus": "plus.magnifyingglass",
        "microphone": "mic.fill", "microphone-lines": "mic", "paper-plane": "paperplane",
        "paste": "list.clipboard", "plus": "plus", "repeat": "repeat", "scissors": "scissors",
        "sitemap": "point.3.connected.trianglepath.dotted", "sun": "sun.max.fill",
        "table-columns": "rectangle.split.2x1.fill", "terminal": "terminal.fill",
        "truck-fast": "box.truck.fill", "user": "person.fill", "voicemail": "recordingtape",
        "window-restore": "macwindow.on.rectangle"
    ]
}

enum FaceArtwork {
    case robot, search
}

/// Native vector marks for saved designs with no direct SF Symbol equivalent.
struct ArtworkView: View {
    let artwork: FaceArtwork

    var body: some View {
        GeometryReader { proxy in
            let size = min(proxy.size.width, proxy.size.height)
            switch artwork {
            case .search:
                Image(systemName: "magnifyingglass").resizable().scaledToFit()
                    .overlay {
                        Image(systemName: "bolt.fill").font(.system(size: size * 0.40))
                            .offset(x: -size * 0.11, y: -size * 0.11)
                    }
            case .robot:
                ZStack {
                    RoundedRectangle(cornerRadius: size * 0.19)
                        .stroke(lineWidth: size * 0.086)
                        .frame(width: size * 0.84, height: size * 0.64)
                    HStack(spacing: size * 0.19) {
                        Circle().frame(width: size * 0.13)
                        Circle().frame(width: size * 0.13)
                    }
                    Capsule().frame(width: size * 0.074, height: size * 0.2)
                        .offset(y: -size * 0.42)
                    Circle().frame(width: size * 0.14).offset(y: -size * 0.5)
                }
                .frame(width: size, height: size)
                .offset(y: size * 0.08)
            }
        }
    }
}
