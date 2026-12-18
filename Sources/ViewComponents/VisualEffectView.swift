import SwiftUI
import AppKit

/// A material that follows the window's appearance. `.hudWindow` is the dark
/// HUD material regardless of theme, which left the light-theme title bar a
/// muddy grey with dark controls on top. In light mode, HUD requests fall back
/// to the light window background material instead.
private final class AdaptiveVisualEffectView: NSVisualEffectView {
    var requestedMaterial: NSVisualEffectView.Material = .hudWindow {
        didSet { applyRequestedMaterial() }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyRequestedMaterial()
    }

    func applyRequestedMaterial() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        material = VisualEffectView.resolvedMaterial(requestedMaterial, isDark: isDark)
    }
}

struct VisualEffectView: NSViewRepresentable {
    var material: NSVisualEffectView.Material
    var blendingMode: NSVisualEffectView.BlendingMode
    var state: NSVisualEffectView.State = .active
    var emphasized: Bool = false
    
    init(material: NSVisualEffectView.Material = .hudWindow,
         blendingMode: NSVisualEffectView.BlendingMode = .behindWindow,
         state: NSVisualEffectView.State = .active,
         emphasized: Bool = true) {
        self.material = material
        self.blendingMode = blendingMode
        self.state = state
        self.emphasized = emphasized
    }

    static func resolvedMaterial(
        _ material: NSVisualEffectView.Material,
        isDark: Bool
    ) -> NSVisualEffectView.Material {
        guard material == .hudWindow, !isDark else { return material }
        return .underWindowBackground
    }

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = AdaptiveVisualEffectView()
        view.requestedMaterial = material
        view.blendingMode = blendingMode
        view.state = state
        view.isEmphasized = emphasized
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        if let view = nsView as? AdaptiveVisualEffectView {
            view.requestedMaterial = material
        } else {
            let isDark = nsView.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            nsView.material = Self.resolvedMaterial(material, isDark: isDark)
        }
        nsView.blendingMode = blendingMode
        nsView.state = state
        nsView.isEmphasized = emphasized
    }
}
