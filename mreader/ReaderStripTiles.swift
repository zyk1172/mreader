import QuartzCore
import SwiftUI
import UIKit

/// The decoded source remains bounded by Reader's existing tier policy. Only
/// compositor tiles are allocated for a long strip, avoiding one giant texture.
struct ReaderStripTiles: UIViewRepresentable {
    let image: CGImage
    func makeUIView(context: Context) -> ReaderStripTileView { ReaderStripTileView() }
    func updateUIView(_ view: ReaderStripTileView, context: Context) { view.setImage(image) }
}

final class ReaderStripTileView: UIView {
    override class var layerClass: AnyClass { ReaderStripTileLayer.self }
    private var image: CGImage?
    func setImage(_ image: CGImage) {
        guard self.image !== image else { return }
        self.image = image
        updateSnapshot()
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        updateSnapshot()
    }
    private func updateSnapshot() {
        guard let layer = layer as? ReaderStripTileLayer, let image else { return }
        layer.update(image: image, size: bounds.size)
    }
}

/// CATiledLayer calls draw on background threads. Read one immutable snapshot
/// under a lock; never read UIKit view state or mutate layer contents there.
nonisolated final class ReaderStripTileLayer: CATiledLayer, @unchecked Sendable {
    private let snapshotLock = NSLock()
    private var snapshot: (image: CGImage, size: CGSize)?
    override init() {
        super.init()
        tileSize = CGSize(width: 512, height: 512)
        levelsOfDetail = 1
        // Long strips render at fitWidth and are never zoomed (single-finger pan is
        // handed to the outer UIScrollView in continuous scroll), so a magnification
        // LOD bias is pure overhead: it forces the highest-LOD tile on first display
        // and keeps extra magnified tiers resident. Keep a single magnification LOD.
        levelsOfDetailBias = 0
    }
    override init(layer: Any) { super.init(layer: layer) }
    required init?(coder: NSCoder) { super.init(coder: coder) }
    override class func fadeDuration() -> CFTimeInterval { 0 }

    func update(image: CGImage, size: CGSize) {
        let changed = snapshotLock.withLock {
            if let previous = snapshot, previous.image === image, previous.size == size { return false }
            snapshot = (image, size)
            return true
        }
        if changed { setNeedsDisplay() }
    }
    override func draw(in context: CGContext) {
        guard let state = snapshotLock.withLock({ snapshot }), state.size.width > 0, state.size.height > 0 else { return }
        let region = context.boundingBoxOfClipPath.intersection(CGRect(origin: .zero, size: state.size))
        guard !region.isNull, region.width > 0, region.height > 0 else { return }
        // Draw the full image once and let Core Graphics clip to the tile's dirty
        // region. A per-tile `CGImage.cropping(to:)` allocates a fresh bitmap on every
        // draw callback; a long strip yields many vertical tiles, so that allocation
        // churn lands directly on the scroll hot path.
        let fullRect = CGRect(origin: .zero, size: state.size)
        context.saveGState()
        context.clip(to: region)
        context.translateBy(x: 0, y: state.size.height)
        context.scaleBy(x: 1, y: -1)
        context.interpolationQuality = .medium
        context.draw(state.image, in: fullRect)
        context.restoreGState()
    }
}
