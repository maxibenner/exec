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
    private lazy var close = button("Close", symbol: "xmark", action: #selector(closePreview))
    private lazy var share = button("Share", symbol: "square.and.arrow.up", action: #selector(shareOriginal(_:)))
    private var controlsVisible = UIAccessibility.isVoiceOverRunning

    init(image: UIImage, title: String, shareURL: URL, source: @escaping @MainActor () -> (UIView, CGRect)?,
         onDismiss: @escaping @MainActor () -> Void) {
        imageView = UIImageView(image: image)
        self.shareURL = shareURL
        self.source = source
        self.onDismiss = onDismiss
        super.init(nibName: nil, bundle: nil)
        self.title = title
        // A DOM image only supplies a rect inside a WKWebView, not an individual
        // source view. Never zoom the whole illustration as if it were the image.
        if #available(iOS 18, *), source()?.0 is UIImageView, !UIAccessibility.isReduceMotionEnabled {
            modalPresentationStyle = .overFullScreen
            let options = UIViewController.Transition.ZoomOptions()
            options.interactiveDismissShouldBegin = { [weak self] context in
                context.willBegin && self?.canDragToDismiss == true
            }
            options.alignmentRectProvider = { [weak self] context in
                self?.alignmentRect(for: context.sourceView)
            }
            preferredTransition = .zoom(options: options) { [weak self] context in
                self?.visibleSource(in: context.sourceViewController.viewIfLoaded?.window)?.0
            }
        } else {
            modalPresentationStyle = .custom
            transitioningDelegate = self
        }
        modalPresentationCapturesStatusBarAppearance = true
    }

    required init?(coder: NSCoder) { fatalError("Use init(image:title:shareURL:source:onDismiss:)") }

    override var prefersStatusBarHidden: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .secondarySystemBackground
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
        let tap = UITapGestureRecognizer(target: self, action: #selector(toggleControls))
        tap.require(toFail: doubleTap)
        scrollView.addGestureRecognizer(tap)
        if modalPresentationStyle == .custom {
            let pan = UIPanGestureRecognizer(target: self, action: #selector(dragToDismiss(_:)))
            pan.maximumNumberOfTouches = 1
            pan.delegate = self
            scrollView.addGestureRecognizer(pan)
            scrollView.panGestureRecognizer.require(toFail: pan)
        }

        close.accessibilityIdentifier = "transcript-lightbox-close"
        share.accessibilityIdentifier = "transcript-lightbox-share"
        updateControls(animated: false)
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

    @objc private func toggleControls() {
        controlsVisible.toggle()
        updateControls(animated: !UIAccessibility.isReduceMotionEnabled)
    }

    private func updateControls(animated: Bool) {
        imageView.accessibilityCustomActions = [UIAccessibilityCustomAction(name: controlsVisible ? "Hide Controls" : "Show Controls") { [weak self] _ in
            self?.toggleControls()
            return true
        }]
        UIView.animate(withDuration: animated ? 0.18 : 0, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
            self.share.alpha = self.controlsVisible ? 1 : 0
            self.close.alpha = self.share.alpha
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // Sharing can cover us; an interactive dismissal can be cancelled. Neither
        // should discard the staged original while this controller still owns it.
        if isBeingDismissed { onDismiss() }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let size = view.bounds.size
        guard viewportSize != size, size.width > 0, size.height > 0,
              let image = imageView.image, image.size.width > 0, image.size.height > 0 else { return }
        let zoom = scrollView.zoomScale
        let content = scrollView.contentSize
        let focus = CGPoint(x: content.width > 0 ? (scrollView.contentOffset.x + viewportSize.width / 2) / content.width : 0.5,
                            y: content.height > 0 ? (scrollView.contentOffset.y + viewportSize.height / 2) / content.height : 0.5)
        viewportSize = size
        scrollView.frame = view.bounds
        scrollView.setZoomScale(1, animated: false)
        let fit = min(size.width / image.size.width, size.height / image.size.height)
        imageView.frame = CGRect(origin: .zero, size: CGSize(width: image.size.width * fit, height: image.size.height * fit))
        scrollView.contentSize = imageView.frame.size
        scrollView.setZoomScale(zoom, animated: false)
        centerImage()
        let inset = scrollView.contentInset, scaled = scrollView.contentSize
        scrollView.contentOffset = CGPoint(x: max(-inset.left, min(scaled.width - size.width + inset.right, focus.x * scaled.width - size.width / 2)),
                                           y: max(-inset.top, min(scaled.height - size.height + inset.bottom, focus.y * scaled.height - size.height / 2)))
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }
    func scrollViewDidZoom(_ scrollView: UIScrollView) { centerImage() }

    private func centerImage() {
        imageView.accessibilityValue = Double(scrollView.zoomScale).formatted(.percent.precision(.fractionLength(0)))
        let x = max(0, (scrollView.bounds.width - imageView.frame.width) / 2)
        let y = max(0, (scrollView.bounds.height - imageView.frame.height) / 2)
        scrollView.contentInset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
    }

    private var atFit: Bool { scrollView.zoomScale <= scrollView.minimumZoomScale + 0.001 }
    private var canDragToDismiss: Bool {
        atFit && !scrollView.isZooming && !scrollView.isZoomBouncing && presentedViewController == nil
    }

    // Match the native source's entire bounds, including any aspect-fit margins.
    // Converting the live image (not its initial fit rect) includes pan and zoom.
    private func alignmentRect(for thumbnail: UIView) -> CGRect? {
        view.layoutIfNeeded()
        let full = imageView.convert(imageView.bounds, to: view)
        let size = thumbnail.bounds.size
        guard !full.isEmpty, size.width > 0, size.height > 0 else { return nil }
        let scale = max(full.width / size.width, full.height / size.height)
        return full.insetBy(dx: (full.width - size.width * scale) / 2, dy: (full.height - size.height * scale) / 2)
    }

    @objc private func toggleZoom(_ tap: UITapGestureRecognizer) {
        let animate = !UIAccessibility.isReduceMotionEnabled
        guard atFit else { scrollView.setZoomScale(1, animated: animate); return }
        let point = tap.location(in: imageView)
        let size = CGSize(width: scrollView.bounds.width / 3, height: scrollView.bounds.height / 3)
        scrollView.zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                                   width: size.width, height: size.height), animated: animate)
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
        return canDragToDismiss && !isBeingDismissed && !isBeingPresented && speed.y > abs(speed.x)
    }

    @objc private func dragToDismiss(_ pan: UIPanGestureRecognizer) {
        let progress = min(1, max(0, pan.translation(in: view).y / max(1, view.bounds.height * 0.5)))
        switch pan.state {
        case .began:
            let driver = UIPercentDrivenInteractiveTransition()
            if !UIAccessibility.isReduceMotionEnabled { driver.timingCurve = UISpringTimingParameters(dampingRatio: 0.88) }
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
                             source: UIViewController) -> UIViewControllerAnimatedTransitioning? { Animator(self, opening: true) }
    func animationController(forDismissed dismissed: UIViewController) -> UIViewControllerAnimatedTransitioning? {
        Animator(self, opening: false)
    }
    func interactionControllerForDismissal(using animator: UIViewControllerAnimatedTransitioning)
        -> UIViewControllerInteractiveTransitioning? { interaction }

    private final class Presentation: UIPresentationController {
        override var shouldRemovePresentersView: Bool { false }
        override var frameOfPresentedViewInContainerView: CGRect { containerView?.bounds ?? .zero }
    }

    // Ask for the anchor at each transition, never retain a cell or its old geometry.
    private func visibleSource(in window: UIWindow?) -> (UIView, CGRect)? {
        guard let (sourceView, rect) = source(), let window, sourceView.window === window, !rect.isEmpty else { return nil }
        var ancestor: UIView? = sourceView
        var visible = sourceView.convert(rect, to: window).intersection(window.bounds)
        while let view = ancestor {
            if view.isHidden || view.alpha < 0.01 { return nil }
            if view.clipsToBounds { visible = visible.intersection(view.convert(view.bounds, to: window)) }
            ancestor = view.superview
        }
        return visible.isEmpty ? nil : (sourceView, rect)
    }

    @MainActor
    private final class Animator: NSObject, UIViewControllerAnimatedTransitioning {
        let box: TranscriptImageLightbox
        let opening: Bool
        init(_ box: TranscriptImageLightbox, opening: Bool) { self.box = box; self.opening = opening }
        private var animator: UIViewPropertyAnimator?
        func transitionDuration(using transitionContext: UIViewControllerContextTransitioning?) -> TimeInterval {
            UIAccessibility.isReduceMotionEnabled ? 0.18 : 0.42
        }

        func animateTransition(using context: UIViewControllerContextTransitioning) {
            interruptibleAnimator(using: context).startAnimation()
        }

        func interruptibleAnimator(using context: UIViewControllerContextTransitioning) -> UIViewImplicitlyAnimating {
            if let animator { return animator }
            let opening = self.opening
            let root: UIView = context.view(forKey: opening ? .to : .from) ?? box.view
            let container = context.containerView
            if opening {
                root.frame = context.finalFrame(for: box)
                container.addSubview(root)
            }
            root.layoutIfNeeded()
            let image = box.imageView
            let full = image.convert(image.bounds, to: container)
            let anchor = UIAccessibility.isReduceMotionEnabled ? nil : box.visibleSource(in: container.window).map { $0.0.convert($0.1, to: container) }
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
            let duration = transitionDuration(using: context)
            let animator = moving == nil ? UIViewPropertyAnimator(duration: duration, curve: .easeInOut)
                : UIViewPropertyAnimator(duration: duration, dampingRatio: 0.88)
            animator.scrubsLinearly = true
            animator.addAnimations {
                root.alpha = opening ? 1 : 0
                if let anchor { moving?.frame = opening ? full : anchor }
            }
            animator.addCompletion { [weak self] _ in
                let completed = !context.transitionWasCancelled
                moving?.removeFromSuperview()
                image.isHidden = false
                if opening && !completed { root.removeFromSuperview() }
                context.completeTransition(completed)
                root.alpha = 1
                self?.animator = nil
            }
            self.animator = animator
            return animator
        }
    }
}
