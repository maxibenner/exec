import UIKit

@MainActor
final class TranscriptImageLightbox: UIViewController, UIScrollViewDelegate, UIGestureRecognizerDelegate,
    UIViewControllerTransitioningDelegate {
    private let imageView: UIImageView
    private let scrollView = UIScrollView()
    private let source: @MainActor () -> (UIView, CGRect)?
    private let shareURL: URL
    private let onDismiss: @MainActor () -> Void
    private var viewportSize: CGSize = .zero
    private var interaction: UIPercentDrivenInteractiveTransition?

    init(image: UIImage, title: String, shareURL: URL, source: @escaping @MainActor () -> (UIView, CGRect)?,
         onDismiss: @escaping @MainActor () -> Void) {
        imageView = UIImageView(image: image)
        self.shareURL = shareURL
        self.source = source
        self.onDismiss = onDismiss
        super.init(nibName: nil, bundle: nil)
        self.title = title
        modalPresentationStyle = .custom
        transitioningDelegate = self
        modalPresentationCapturesStatusBarAppearance = true
    }

    required init?(coder: NSCoder) { fatalError("Use init(image:title:shareURL:source:onDismiss:)") }

    override var prefersStatusBarHidden: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        view.accessibilityIdentifier = "transcript-lightbox"
        view.accessibilityViewIsModal = true

        scrollView.delegate = self
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.maximumZoomScale = 6
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        view.addSubview(scrollView)
        imageView.contentMode = .scaleAspectFit
        imageView.isAccessibilityElement = true
        imageView.accessibilityLabel = title
        imageView.accessibilityIdentifier = "transcript-lightbox-image"
        scrollView.addSubview(imageView)

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(toggleZoom(_:)))
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)
        let pan = UIPanGestureRecognizer(target: self, action: #selector(dragToDismiss(_:)))
        pan.maximumNumberOfTouches = 1
        pan.delegate = self
        scrollView.addGestureRecognizer(pan)
        scrollView.panGestureRecognizer.require(toFail: pan)

        let close = button("Close", symbol: "xmark", action: #selector(closePreview))
        close.accessibilityIdentifier = "transcript-lightbox-close"
        let share = button("Share", symbol: "square.and.arrow.up", action: #selector(shareOriginal(_:)))
        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            close.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 12),
            close.topAnchor.constraint(equalTo: safe.topAnchor, constant: 8),
            share.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -12),
            share.topAnchor.constraint(equalTo: close.topAnchor)
        ])
    }

    private func button(_ label: String, symbol: String, action: Selector) -> UIButton {
        var config = UIButton.Configuration.filled()
        config.image = UIImage(systemName: symbol)
        config.cornerStyle = .capsule
        config.baseBackgroundColor = UIColor(white: 0.14, alpha: 0.9)
        config.baseForegroundColor = .white
        let button = UIButton(configuration: config)
        button.accessibilityLabel = label
        button.addTarget(self, action: action, for: .touchUpInside)
        button.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(button)
        NSLayoutConstraint.activate([button.widthAnchor.constraint(equalToConstant: 44),
                                     button.heightAnchor.constraint(equalToConstant: 44)])
        return button
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        scrollView.frame = view.bounds
        let size = scrollView.bounds.size
        guard viewportSize != size, size.width > 0, size.height > 0,
              let image = imageView.image, image.size.width > 0, image.size.height > 0 else { return }
        viewportSize = size
        scrollView.setZoomScale(1, animated: false)
        let fit = min(size.width / image.size.width, size.height / image.size.height)
        imageView.frame = CGRect(origin: .zero, size: CGSize(width: image.size.width * fit, height: image.size.height * fit))
        scrollView.contentSize = imageView.frame.size
        centerImage()
        scrollView.contentOffset = CGPoint(x: -scrollView.contentInset.left, y: -scrollView.contentInset.top)
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }
    func scrollViewDidZoom(_ scrollView: UIScrollView) { centerImage() }

    private func centerImage() {
        let x = max(0, (scrollView.bounds.width - imageView.frame.width) / 2)
        let y = max(0, (scrollView.bounds.height - imageView.frame.height) / 2)
        scrollView.contentInset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
    }

    private var atFit: Bool { scrollView.zoomScale <= scrollView.minimumZoomScale + 0.001 }

    @objc private func toggleZoom(_ tap: UITapGestureRecognizer) {
        guard atFit else { scrollView.setZoomScale(1, animated: true); return }
        let point = tap.location(in: imageView)
        let size = CGSize(width: scrollView.bounds.width / 3, height: scrollView.bounds.height / 3)
        scrollView.zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                                   width: size.width, height: size.height), animated: true)
    }

    @objc private func shareOriginal(_ sender: UIButton) {
        let sheet = UIActivityViewController(activityItems: [shareURL], applicationActivities: nil)
        sheet.popoverPresentationController?.sourceView = sender
        sheet.popoverPresentationController?.sourceRect = sender.bounds
        present(sheet, animated: true)
    }

    @objc private func closePreview() { dismiss(animated: true) }
    override func accessibilityPerformEscape() -> Bool { closePreview(); return true }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
        let speed = pan.velocity(in: view)
        return atFit && !scrollView.isZooming && !scrollView.isZoomBouncing && !isBeingDismissed && !isBeingPresented
            && speed.y > abs(speed.x)
    }

    @objc private func dragToDismiss(_ pan: UIPanGestureRecognizer) {
        let progress = min(1, max(0, pan.translation(in: view).y / max(1, view.bounds.height * 0.5)))
        switch pan.state {
        case .began:
            let driver = UIPercentDrivenInteractiveTransition()
            driver.completionCurve = .easeOut
            interaction = driver
            dismiss(animated: true)
        case .changed:
            interaction?.update(progress)
        case .ended:
            let speed = pan.velocity(in: view).y
            if speed > 800 || (progress > 0.35 && speed >= -100) { interaction?.finish() }
            else { interaction?.cancel() }
            interaction = nil
        case .cancelled, .failed:
            interaction?.cancel()
            interaction = nil
        default: break
        }
    }

    func presentationController(forPresented presented: UIViewController, presenting: UIViewController?,
                                source: UIViewController) -> UIPresentationController? {
        Presentation(presentedViewController: presented, presenting: presenting)
    }

    func animationController(forPresented presented: UIViewController, presenting: UIViewController,
                             source: UIViewController) -> UIViewControllerAnimatedTransitioning? { Animator(opening: true) }
    func animationController(forDismissed dismissed: UIViewController) -> UIViewControllerAnimatedTransitioning? {
        Animator(opening: false)
    }
    func interactionControllerForDismissal(using animator: UIViewControllerAnimatedTransitioning)
        -> UIViewControllerInteractiveTransitioning? { interaction }

    private final class Presentation: UIPresentationController {
        override var shouldRemovePresentersView: Bool { false }
        override var frameOfPresentedViewInContainerView: CGRect { containerView?.bounds ?? .zero }
        override func dismissalTransitionDidEnd(_ completed: Bool) {
            super.dismissalTransitionDidEnd(completed)
            if completed { (presentedViewController as? TranscriptImageLightbox)?.onDismiss() }
        }
    }

    // Ask for the anchor at each transition, never retain a cell or its old geometry.
    private func anchor(in container: UIView) -> CGRect? {
        guard !UIAccessibility.isReduceMotionEnabled, let (sourceView, rect) = source(),
              let window = container.window, sourceView.window === window, !rect.isEmpty else { return nil }
        let frame = sourceView.convert(rect, to: container)
        var ancestor: UIView? = sourceView
        var visible = frame.intersection(container.bounds)
        while let view = ancestor {
            if view.isHidden || view.alpha < 0.01 { return nil }
            if view.clipsToBounds { visible = visible.intersection(view.convert(view.bounds, to: container)) }
            ancestor = view.superview
        }
        return visible.isEmpty ? nil : frame
    }

    @MainActor
    private final class Animator: NSObject, UIViewControllerAnimatedTransitioning {
        let opening: Bool
        init(opening: Bool) { self.opening = opening }
        func transitionDuration(using transitionContext: UIViewControllerContextTransitioning?) -> TimeInterval { 0.28 }

        func animateTransition(using context: UIViewControllerContextTransitioning) {
            let opening = self.opening
            guard let box = context.viewController(forKey: opening ? .to : .from) as? TranscriptImageLightbox,
                  let root = context.view(forKey: opening ? .to : .from) else { context.completeTransition(false); return }
            let container = context.containerView
            if opening {
                root.frame = context.finalFrame(for: box)
                container.addSubview(root)
            }
            root.layoutIfNeeded()
            let image = box.imageView
            let full = image.convert(image.bounds, to: container)
            let anchor = box.anchor(in: container)
            let moving: UIImageView?
            if let anchor, !full.isEmpty {
                let copy = UIImageView(image: image.image)
                copy.contentMode = .scaleAspectFit
                copy.frame = opening ? anchor : full
                container.addSubview(copy)
                image.isHidden = true
                moving = copy
            } else {
                moving = nil
            }
            root.alpha = opening ? 0 : 1
            UIView.animate(withDuration: transitionDuration(using: context), delay: 0,
                           options: [context.isInteractive ? .curveLinear : .curveEaseInOut]) {
                root.alpha = opening ? 1 : 0
                if let anchor { moving?.frame = opening ? full : anchor }
            } completion: { _ in
                let completed = !context.transitionWasCancelled
                moving?.removeFromSuperview()
                image.isHidden = false
                if opening && !completed { root.removeFromSuperview() }
                context.completeTransition(completed)
                root.alpha = 1
            }
        }
    }
}
