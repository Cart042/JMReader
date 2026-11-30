import SwiftUI
import UIKit

// MARK: - Horizontal Single-Page Zoomable Image Container

@MainActor
public struct ZoomableImageContainer: UIViewRepresentable {
    public let image: UIImage
    public let onSingleTapAtNormalizedX: (CGFloat) -> Void

    public init(
        image: UIImage,
        onSingleTapAtNormalizedX: @escaping (CGFloat) -> Void
    ) {
        self.image = image
        self.onSingleTapAtNormalizedX = onSingleTapAtNormalizedX
    }

    public init(
        image: UIImage,
        onSingleTap: @escaping () -> Void
    ) {
        self.init(image: image, onSingleTapAtNormalizedX: { _ in onSingleTap() })
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(onSingleTapAtNormalizedX: onSingleTapAtNormalizedX)
    }

    public func makeUIView(context: Context) -> ZoomableScrollView {
        let scrollView = ZoomableScrollView()
        scrollView.delegate = context.coordinator
        scrollView.minimumZoomScale = 1.0
        scrollView.maximumZoomScale = 4.0
        scrollView.bouncesZoom = true
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.decelerationRate = .fast
        scrollView.backgroundColor = .black

        scrollView.imageView.contentMode = .scaleAspectFit
        scrollView.imageView.backgroundColor = .black
        scrollView.imageView.image = image
        scrollView.displayedImageIdentifier = ObjectIdentifier(image)

        let doubleTap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleDoubleTap(_:))
        )
        doubleTap.numberOfTapsRequired = 2

        let singleTap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleSingleTap(_:))
        )
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)

        scrollView.addGestureRecognizer(doubleTap)
        scrollView.addGestureRecognizer(singleTap)

        context.coordinator.scrollView = scrollView
        return scrollView
    }

    public func updateUIView(_ uiView: ZoomableScrollView, context: Context) {
        context.coordinator.onSingleTapAtNormalizedX = onSingleTapAtNormalizedX
        context.coordinator.scrollView = uiView

        let newIdentifier = ObjectIdentifier(image)
        if uiView.displayedImageIdentifier != newIdentifier {
            uiView.displayedImageIdentifier = newIdentifier
            uiView.imageView.image = image
            if abs(uiView.zoomScale - uiView.minimumZoomScale) > 0.001 {
                uiView.setZoomScale(uiView.minimumZoomScale, animated: false)
            }
            uiView.resetLayoutToBounds()
        }
    }

    @MainActor
    public final class ZoomableScrollView: UIScrollView {
        public let imageView = UIImageView()
        fileprivate var displayedImageIdentifier: ObjectIdentifier?
        private var lastBoundsSize: CGSize = .zero

        override init(frame: CGRect) {
            super.init(frame: frame)
            addSubview(imageView)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        public override func layoutSubviews() {
            super.layoutSubviews()
            guard bounds.width > 0, bounds.height > 0 else { return }
            if bounds.size != lastBoundsSize {
                lastBoundsSize = bounds.size
                if abs(zoomScale - minimumZoomScale) > 0.001 {
                    setZoomScale(minimumZoomScale, animated: false)
                }
                resetLayoutToBounds()
            }
        }

        fileprivate func resetLayoutToBounds() {
            guard bounds.width > 0, bounds.height > 0 else { return }
            imageView.transform = .identity
            imageView.frame = CGRect(origin: .zero, size: bounds.size)
            contentSize = bounds.size
            contentOffset = .zero
        }
    }

    @MainActor
    public final class Coordinator: NSObject, UIScrollViewDelegate {
        public var onSingleTapAtNormalizedX: (CGFloat) -> Void
        public weak var scrollView: ZoomableScrollView?

        public init(onSingleTapAtNormalizedX: @escaping (CGFloat) -> Void) {
            self.onSingleTapAtNormalizedX = onSingleTapAtNormalizedX
        }

        public func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            (scrollView as? ZoomableScrollView)?.imageView
        }

        @objc public func handleSingleTap(_ recognizer: UITapGestureRecognizer) {
            guard let scrollView, scrollView.bounds.width > 0 else {
                onSingleTapAtNormalizedX(0.5)
                return
            }
            let location = recognizer.location(in: scrollView)
            let visualX = location.x - scrollView.contentOffset.x
            let normalizedX = min(max(visualX / scrollView.bounds.width, 0.0), 1.0)
            onSingleTapAtNormalizedX(normalizedX)
        }

        @objc public func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
            guard let scrollView else { return }
            if scrollView.zoomScale > scrollView.minimumZoomScale + 0.01 {
                scrollView.setZoomScale(scrollView.minimumZoomScale, animated: true)
                return
            }

            let targetScale = min(2.5, scrollView.maximumZoomScale)
            let boundsSize = scrollView.bounds.size
            guard boundsSize.width > 0, boundsSize.height > 0 else { return }

            let tapPoint = recognizer.location(in: scrollView.imageView)
            let zoomWidth = boundsSize.width / targetScale
            let zoomHeight = boundsSize.height / targetScale
            let maxOriginX = max(0, boundsSize.width - zoomWidth)
            let maxOriginY = max(0, boundsSize.height - zoomHeight)
            let originX = min(max(0, tapPoint.x - zoomWidth / 2.0), maxOriginX)
            let originY = min(max(0, tapPoint.y - zoomHeight / 2.0), maxOriginY)

            let zoomRect = CGRect(x: originX, y: originY, width: zoomWidth, height: zoomHeight)
            scrollView.zoom(to: zoomRect, animated: true)
        }
    }
}

// MARK: - Crisp UIKit Vertical Strip Zoom Container (P1-A2, P1-A3, P1-A4)

@MainActor
public struct JMVerticalStripContainer: UIViewRepresentable {
    public let viewModel: ComicReaderViewModel
    public let chapterId: String
    public let totalPages: Int
    public let layoutRevision: Int
    public let pageRenderRevision: Int
    public let isOfflineChapter: Bool
    public let pageSpacing: CGFloat
    public let isTapZoneEnabled: Bool
    public let hasNextChapter: Bool
    public let nextChapterTitle: String?
    public let autoScrollSpeed: Double
    public let isAutoScrollActive: Bool
    public let initialResumePageIndex: Int?
    public let jumpRequestToken: Int
    public let jumpTargetPageIndex: Int

    public let onToggleHUD: () -> Void
    public let onCurrentPageChanged: (Int) -> Void
    public let onRequestLoadPage: (Int) -> Void
    public let onRetryPage: (Int) -> Void
    public let onCycleImageDomain: () -> Void
    public let onTriggerNextChapter: () -> Void
    public let onDismissReader: () -> Void
    public let onAutoScrollInterrupted: () -> Void
    public let onInitialResumeApplied: () -> Void

    public init(
        viewModel: ComicReaderViewModel,
        chapterId: String,
        totalPages: Int,
        layoutRevision: Int? = nil,
        pageRenderRevision: Int,
        isOfflineChapter: Bool,
        pageSpacing: CGFloat,
        isTapZoneEnabled: Bool,
        hasNextChapter: Bool,
        nextChapterTitle: String?,
        autoScrollSpeed: Double,
        isAutoScrollActive: Bool,
        initialResumePageIndex: Int?,
        jumpRequestToken: Int,
        jumpTargetPageIndex: Int,
        onToggleHUD: @escaping () -> Void,
        onCurrentPageChanged: @escaping (Int) -> Void,
        onRequestLoadPage: @escaping (Int) -> Void,
        onRetryPage: @escaping (Int) -> Void,
        onCycleImageDomain: @escaping () -> Void,
        onTriggerNextChapter: @escaping () -> Void,
        onDismissReader: @escaping () -> Void,
        onAutoScrollInterrupted: @escaping () -> Void,
        onInitialResumeApplied: @escaping () -> Void
    ) {
        self.viewModel = viewModel
        self.chapterId = chapterId
        self.totalPages = totalPages
        self.layoutRevision = layoutRevision ?? viewModel.layoutRevision
        self.pageRenderRevision = pageRenderRevision
        self.isOfflineChapter = isOfflineChapter
        self.pageSpacing = pageSpacing
        self.isTapZoneEnabled = isTapZoneEnabled
        self.hasNextChapter = hasNextChapter
        self.nextChapterTitle = nextChapterTitle
        self.autoScrollSpeed = autoScrollSpeed
        self.isAutoScrollActive = isAutoScrollActive
        self.initialResumePageIndex = initialResumePageIndex
        self.jumpRequestToken = jumpRequestToken
        self.jumpTargetPageIndex = jumpTargetPageIndex
        self.onToggleHUD = onToggleHUD
        self.onCurrentPageChanged = onCurrentPageChanged
        self.onRequestLoadPage = onRequestLoadPage
        self.onRetryPage = onRetryPage
        self.onCycleImageDomain = onCycleImageDomain
        self.onTriggerNextChapter = onTriggerNextChapter
        self.onDismissReader = onDismissReader
        self.onAutoScrollInterrupted = onAutoScrollInterrupted
        self.onInitialResumeApplied = onInitialResumeApplied
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    public func makeUIView(context: Context) -> VerticalStripScrollView {
        let scrollView = VerticalStripScrollView()
        let coordinator = context.coordinator
        coordinator.attach(to: scrollView)
        return scrollView
    }

    public func updateUIView(_ uiView: VerticalStripScrollView, context: Context) {
        context.coordinator.update(from: self, scrollView: uiView)
    }

    public static func dismantleUIView(_ uiView: VerticalStripScrollView, coordinator: Coordinator) {
        coordinator.teardown()
    }

    // MARK: - Custom ScrollView

    @MainActor
    public final class VerticalStripScrollView: UIScrollView {
        fileprivate let contentContainerView = UIView()
        fileprivate var onBoundsDidChange: (() -> Void)?
        fileprivate var onWindowChanged: ((Bool) -> Void)?
        private var lastBoundsSize: CGSize = .zero

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .black
            minimumZoomScale = 1.0
            maximumZoomScale = 3.5
            bouncesZoom = true
            alwaysBounceVertical = true
            alwaysBounceHorizontal = false
            showsVerticalScrollIndicator = false
            showsHorizontalScrollIndicator = false
            contentInsetAdjustmentBehavior = .never
            decelerationRate = .normal

            // Clear container view carries zero backing texture; child UIImageViews render full-res directly.
            contentContainerView.backgroundColor = .clear
            addSubview(contentContainerView)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        public override func layoutSubviews() {
            super.layoutSubviews()
            guard bounds.width > 0, bounds.height > 0 else { return }
            if bounds.size != lastBoundsSize {
                lastBoundsSize = bounds.size
                onBoundsDidChange?()
            }
        }

        public override func didMoveToWindow() {
            super.didMoveToWindow()
            onWindowChanged?(window != nil)
        }
    }

    // MARK: - Touch-Down Interruption Detector

    @MainActor
    private final class TouchDownDetectorGestureRecognizer: UIGestureRecognizer {
        var onTouchDown: (() -> Void)?

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            super.touchesBegan(touches, with: event)
            onTouchDown?()
            state = .failed
        }
    }

    // MARK: - Weak CADisplayLink Proxy

    @MainActor
    private final class DisplayLinkProxy: NSObject {
        weak var coordinator: Coordinator?

        @objc func handleTick(_ link: CADisplayLink) {
            guard let coordinator else {
                link.invalidate()
                return
            }
            coordinator.stepAutoScroll(link)
        }
    }

    // MARK: - Virtualized Page Cell

    @MainActor
    private final class VerticalPageCellView: UIView {
        private enum DisplayedState: Equatable {
            case none
            case loading(Int)
            case loaded(ObjectIdentifier)
            case failed(Int, String, Bool)
        }

        private let imageView = UIImageView()
        private let loadingStack = UIStackView()
        private let spinner = UIActivityIndicatorView(style: .medium)
        private let loadingLabel = UILabel()

        private let errorCard = UIView()
        private let errorIcon = UIImageView()
        private let errorTitleLabel = UILabel()
        private let errorMessageLabel = UILabel()
        private let retryButton = UIButton(type: .system)
        private let switchCDNButton = UIButton(type: .system)

        private var displayedState: DisplayedState = .none
        private var currentIndex: Int = 0
        var onRetry: ((Int) -> Void)?
        var onCycleCDN: (() -> Void)?

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .black
            clipsToBounds = true
            setupSubviews()
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        private func setupSubviews() {
            imageView.contentMode = .scaleAspectFit
            imageView.backgroundColor = .black
            imageView.clipsToBounds = true
            imageView.translatesAutoresizingMaskIntoConstraints = false
            addSubview(imageView)

            spinner.color = UIColor.white.withAlphaComponent(0.7)
            spinner.hidesWhenStopped = true

            loadingLabel.font = UIFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            loadingLabel.textColor = UIColor.white.withAlphaComponent(0.45)
            loadingLabel.textAlignment = .center

            loadingStack.axis = .vertical
            loadingStack.alignment = .center
            loadingStack.spacing = 8
            loadingStack.translatesAutoresizingMaskIntoConstraints = false
            loadingStack.addArrangedSubview(spinner)
            loadingStack.addArrangedSubview(loadingLabel)
            addSubview(loadingStack)

            let accentUIColor = UIColor(red: 0.98, green: 0.65, blue: 0.42, alpha: 1.0)

            errorCard.backgroundColor = UIColor.white.withAlphaComponent(0.06)
            errorCard.layer.cornerRadius = 10
            errorCard.layer.borderWidth = 1
            errorCard.layer.borderColor = UIColor.white.withAlphaComponent(0.14).cgColor
            errorCard.translatesAutoresizingMaskIntoConstraints = false
            addSubview(errorCard)

            let errorStack = UIStackView()
            errorStack.axis = .vertical
            errorStack.alignment = .center
            errorStack.spacing = 10
            errorStack.translatesAutoresizingMaskIntoConstraints = false
            errorCard.addSubview(errorStack)

            errorIcon.image = UIImage(systemName: "exclamationmark.triangle")
            errorIcon.tintColor = accentUIColor
            errorIcon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 22, weight: .regular)

            errorTitleLabel.font = UIFont.monospacedDigitSystemFont(ofSize: 15, weight: .semibold)
            errorTitleLabel.textColor = .white
            errorTitleLabel.textAlignment = .center

            errorMessageLabel.font = UIFont.systemFont(ofSize: 12)
            errorMessageLabel.textColor = UIColor.white.withAlphaComponent(0.65)
            errorMessageLabel.textAlignment = .center
            errorMessageLabel.numberOfLines = 2

            var retryConfig = UIButton.Configuration.filled()
            retryConfig.title = "重试本页"
            retryConfig.image = UIImage(systemName: "arrow.clockwise")
            retryConfig.imagePadding = 5
            retryConfig.baseBackgroundColor = accentUIColor
            retryConfig.baseForegroundColor = .white
            retryConfig.cornerStyle = .capsule
            retryConfig.contentInsets = NSDirectionalEdgeInsets(top: 7, leading: 12, bottom: 7, trailing: 12)
            retryConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
                var out = incoming
                out.font = UIFont.systemFont(ofSize: 12, weight: .semibold)
                return out
            }
            retryButton.configuration = retryConfig
            retryButton.addTarget(self, action: #selector(handleRetryTapped), for: .touchUpInside)

            var cdnConfig = UIButton.Configuration.filled()
            cdnConfig.title = "切换图床"
            cdnConfig.image = UIImage(systemName: "arrow.triangle.2.circlepath")
            cdnConfig.imagePadding = 5
            cdnConfig.baseBackgroundColor = UIColor.white.withAlphaComponent(0.16)
            cdnConfig.baseForegroundColor = .white
            cdnConfig.cornerStyle = .capsule
            cdnConfig.contentInsets = NSDirectionalEdgeInsets(top: 7, leading: 12, bottom: 7, trailing: 12)
            cdnConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
                var out = incoming
                out.font = UIFont.systemFont(ofSize: 12, weight: .medium)
                return out
            }
            switchCDNButton.configuration = cdnConfig
            switchCDNButton.addTarget(self, action: #selector(handleSwitchCDNTapped), for: .touchUpInside)

            let buttonRow = UIStackView(arrangedSubviews: [retryButton, switchCDNButton])
            buttonRow.axis = .horizontal
            buttonRow.spacing = 10
            buttonRow.alignment = .center

            errorStack.addArrangedSubview(errorIcon)
            errorStack.addArrangedSubview(errorTitleLabel)
            errorStack.addArrangedSubview(errorMessageLabel)
            errorStack.addArrangedSubview(buttonRow)

            NSLayoutConstraint.activate([
                imageView.topAnchor.constraint(equalTo: topAnchor),
                imageView.leadingAnchor.constraint(equalTo: leadingAnchor),
                imageView.trailingAnchor.constraint(equalTo: trailingAnchor),
                imageView.bottomAnchor.constraint(equalTo: bottomAnchor),

                loadingStack.centerXAnchor.constraint(equalTo: centerXAnchor),
                loadingStack.centerYAnchor.constraint(equalTo: centerYAnchor),

                errorCard.centerXAnchor.constraint(equalTo: centerXAnchor),
                errorCard.centerYAnchor.constraint(equalTo: centerYAnchor),
                errorCard.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 24),
                errorCard.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -24),

                errorStack.topAnchor.constraint(equalTo: errorCard.topAnchor, constant: 16),
                errorStack.leadingAnchor.constraint(equalTo: errorCard.leadingAnchor, constant: 16),
                errorStack.trailingAnchor.constraint(equalTo: errorCard.trailingAnchor, constant: -16),
                errorStack.bottomAnchor.constraint(equalTo: errorCard.bottomAnchor, constant: -16),
            ])
        }

        func configure(
            index: Int,
            state: ComicReaderViewModel.PageLoadState,
            isOfflineChapter: Bool
        ) {
            currentIndex = index

            switch state {
            case let .loaded(image):
                let nextState = DisplayedState.loaded(ObjectIdentifier(image))
                guard displayedState != nextState else { return }
                displayedState = nextState
                imageView.image = image
                imageView.isHidden = false
                loadingStack.isHidden = true
                spinner.stopAnimating()
                errorCard.isHidden = true

            case .idle, .loading:
                let nextState = DisplayedState.loading(index)
                guard displayedState != nextState else { return }
                displayedState = nextState
                imageView.image = nil
                imageView.isHidden = true
                errorCard.isHidden = true
                loadingLabel.text = "P.\(index + 1)"
                loadingStack.isHidden = false
                spinner.startAnimating()

            case let .failed(message):
                let nextState = DisplayedState.failed(index, message, isOfflineChapter)
                guard displayedState != nextState else { return }
                displayedState = nextState
                imageView.image = nil
                imageView.isHidden = true
                loadingStack.isHidden = true
                spinner.stopAnimating()
                errorTitleLabel.text = "第 \(index + 1) 页加载失败"
                errorMessageLabel.text = message
                switchCDNButton.isHidden = isOfflineChapter
                errorCard.isHidden = false
            }
        }

        func prepareForReuse() {
            displayedState = .none
            imageView.image = nil
            spinner.stopAnimating()
            loadingStack.isHidden = true
            errorCard.isHidden = true
        }

        @objc private func handleRetryTapped() {
            onRetry?(currentIndex)
        }

        @objc private func handleSwitchCDNTapped() {
            onCycleCDN?()
        }
    }

    // MARK: - Next Chapter Footer Card

    @MainActor
    private final class VerticalStripFooterView: UIView {
        private let cardView = UIView()
        private let iconView = UIImageView()
        private let titleLabel = UILabel()
        private let subtitleLabel = UILabel()
        private let actionButton = UIButton(type: .system)

        private var hasNextChapter: Bool = false
        private var nextTitle: String?
        private var isArmed: Bool = false
        private var hasConfigured: Bool = false

        var onNextChapterTapped: (() -> Void)?
        var onDismissTapped: (() -> Void)?

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .clear
            setupSubviews()
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        private func setupSubviews() {
            cardView.backgroundColor = UIColor.white.withAlphaComponent(0.06)
            cardView.layer.cornerRadius = 12
            cardView.layer.borderWidth = 1
            cardView.layer.borderColor = UIColor.white.withAlphaComponent(0.14).cgColor
            cardView.translatesAutoresizingMaskIntoConstraints = false
            addSubview(cardView)

            let stack = UIStackView()
            stack.axis = .vertical
            stack.alignment = .center
            stack.spacing = 8
            stack.translatesAutoresizingMaskIntoConstraints = false
            cardView.addSubview(stack)

            iconView.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 18, weight: .semibold)

            titleLabel.font = UIFont.systemFont(ofSize: 15, weight: .semibold)
            titleLabel.textColor = .white
            titleLabel.textAlignment = .center
            titleLabel.numberOfLines = 1

            subtitleLabel.font = UIFont.systemFont(ofSize: 12, weight: .regular)
            subtitleLabel.textColor = UIColor.white.withAlphaComponent(0.65)
            subtitleLabel.textAlignment = .center
            subtitleLabel.numberOfLines = 1

            actionButton.addTarget(self, action: #selector(handleActionTapped), for: .touchUpInside)

            stack.addArrangedSubview(iconView)
            stack.addArrangedSubview(titleLabel)
            stack.addArrangedSubview(subtitleLabel)
            stack.addArrangedSubview(actionButton)

            NSLayoutConstraint.activate([
                cardView.topAnchor.constraint(equalTo: topAnchor, constant: 8),
                cardView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
                cardView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
                cardView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),

                stack.centerYAnchor.constraint(equalTo: cardView.centerYAnchor),
                stack.leadingAnchor.constraint(equalTo: cardView.leadingAnchor, constant: 16),
                stack.trailingAnchor.constraint(equalTo: cardView.trailingAnchor, constant: -16),
            ])

            refreshAppearance()
        }

        func configure(hasNextChapter: Bool, nextChapterTitle: String?) {
            guard !hasConfigured || self.hasNextChapter != hasNextChapter || self.nextTitle != nextChapterTitle else {
                return
            }
            hasConfigured = true
            self.hasNextChapter = hasNextChapter
            self.nextTitle = nextChapterTitle
            refreshAppearance()
        }

        func setPullArmed(_ armed: Bool) {
            guard isArmed != armed else { return }
            isArmed = armed
            refreshAppearance()
        }

        private func refreshAppearance() {
            let accentUIColor = UIColor(red: 0.98, green: 0.65, blue: 0.42, alpha: 1.0)
            if hasNextChapter {
                let display = (nextTitle?.isEmpty == false) ? nextTitle! : "下一话"
                iconView.image = UIImage(systemName: isArmed ? "arrow.up.circle.fill" : "arrow.down.circle")
                iconView.tintColor = accentUIColor
                titleLabel.text = "下一话：\(display)"
                subtitleLabel.text = isArmed ? "松手立即进入下一话" : "上拉或轻点进入下一话"
                subtitleLabel.textColor = isArmed ? accentUIColor : UIColor.white.withAlphaComponent(0.68)
                cardView.layer.borderColor = (isArmed ? accentUIColor : UIColor.white.withAlphaComponent(0.16)).cgColor

                var config = UIButton.Configuration.filled()
                config.title = "进入下一话"
                config.image = UIImage(systemName: "chevron.right")
                config.imagePlacement = .trailing
                config.imagePadding = 5
                config.baseBackgroundColor = accentUIColor
                config.baseForegroundColor = .white
                config.cornerStyle = .capsule
                config.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 14, bottom: 6, trailing: 14)
                config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
                    var out = incoming
                    out.font = UIFont.systemFont(ofSize: 12, weight: .semibold)
                    return out
                }
                actionButton.configuration = config
            } else {
                iconView.image = UIImage(systemName: "checkmark.circle")
                iconView.tintColor = UIColor.white.withAlphaComponent(0.55)
                titleLabel.text = "已是最后一话"
                subtitleLabel.text = "本作品已全部阅读完毕"
                subtitleLabel.textColor = UIColor.white.withAlphaComponent(0.55)
                cardView.layer.borderColor = UIColor.white.withAlphaComponent(0.12).cgColor

                var config = UIButton.Configuration.filled()
                config.title = "返回作品详情"
                config.baseBackgroundColor = UIColor.white.withAlphaComponent(0.14)
                config.baseForegroundColor = .white
                config.cornerStyle = .capsule
                config.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 14, bottom: 6, trailing: 14)
                config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
                    var out = incoming
                    out.font = UIFont.systemFont(ofSize: 12, weight: .medium)
                    return out
                }
                actionButton.configuration = config
            }
        }

        @objc private func handleActionTapped() {
            if hasNextChapter {
                onNextChapterTapped?()
            } else {
                onDismissTapped?()
            }
        }
    }

    // MARK: - Coordinator

    @MainActor
    public final class Coordinator: NSObject, UIScrollViewDelegate, UIGestureRecognizerDelegate {
        private static let pullNextThreshold: CGFloat = 64
        private static let footerHeight: CGFloat = 152
        private static let footerTopPadding: CGFloat = 16

        private var parent: JMVerticalStripContainer
        private weak var scrollView: VerticalStripScrollView?

        private let footerView = VerticalStripFooterView()
        private var pageFrames: [CGRect] = []
        private var activeCells: [Int: VerticalPageCellView] = [:]
        private var recycledCells: [VerticalPageCellView] = []
        private var requestedLoadIndices: Set<Int> = []

        private var lastChapterId: String = ""
        private var lastTotalPages: Int = 0
        private var lastLayoutRevision: Int = -1
        private var lastPageRenderRevision: Int = -1
        private var lastPageSpacing: CGFloat = -1
        private var lastViewportWidth: CGFloat = 0
        private var lastHandledJumpToken: Int = 0
        private var lastReportedPageIndex: Int = -1
        private var appliedResumeForChapterId: String?

        private var isApplyingProgrammaticScroll: Bool = false
        private var hasPendingDeferredLayout: Bool = false
        private var pendingDeferredLayoutPreservesAnchor: Bool = true
        private var isPullNextArmed: Bool = false
        private var hasTriggeredNextChapterForChapter: Bool = false

        private var displayLink: CADisplayLink?
        private var displayLinkProxy: DisplayLinkProxy?
        private var lastDisplayLinkTimestamp: CFTimeInterval = 0

        init(parent: JMVerticalStripContainer) {
            self.parent = parent
            self.lastHandledJumpToken = parent.jumpRequestToken
            super.init()
        }

        func attach(to scrollView: VerticalStripScrollView) {
            self.scrollView = scrollView
            scrollView.delegate = self

            footerView.onNextChapterTapped = { [weak self] in
                guard let self, self.parent.hasNextChapter, !self.hasTriggeredNextChapterForChapter else {
                    return
                }
                self.hasTriggeredNextChapterForChapter = true
                self.stopDisplayLink()
                self.parent.onTriggerNextChapter()
            }
            footerView.onDismissTapped = { [weak self] in
                self?.stopDisplayLink()
                self?.parent.onDismissReader()
            }
            scrollView.contentContainerView.addSubview(footerView)

            let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
            doubleTap.numberOfTapsRequired = 2
            doubleTap.delegate = self

            let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap(_:)))
            singleTap.numberOfTapsRequired = 1
            singleTap.require(toFail: doubleTap)
            singleTap.delegate = self

            let touchDown = TouchDownDetectorGestureRecognizer()
            touchDown.cancelsTouchesInView = false
            touchDown.delaysTouchesBegan = false
            touchDown.onTouchDown = { [weak self] in
                self?.handleUserTouchDown()
            }

            scrollView.addGestureRecognizer(doubleTap)
            scrollView.addGestureRecognizer(singleTap)
            scrollView.addGestureRecognizer(touchDown)

            scrollView.onBoundsDidChange = { [weak self] in
                self?.handleBoundsDidChange()
            }
            scrollView.onWindowChanged = { [weak self] isInWindow in
                if isInWindow {
                    self?.syncAutoScrollState()
                } else {
                    self?.stopDisplayLink()
                }
            }

            update(from: parent, scrollView: scrollView)
        }

        func update(from newParent: JMVerticalStripContainer, scrollView: VerticalStripScrollView) {
            self.parent = newParent
            self.scrollView = scrollView

            let chapterChanged = newParent.chapterId != lastChapterId
            let countChanged = newParent.totalPages != lastTotalPages
            let spacingChanged = abs(newParent.pageSpacing - lastPageSpacing) > 0.01
            let layoutChanged = newParent.layoutRevision != lastLayoutRevision

            footerView.configure(
                hasNextChapter: newParent.hasNextChapter,
                nextChapterTitle: newParent.nextChapterTitle
            )

            if chapterChanged {
                resetForNewChapter(scrollView: scrollView, newChapterId: newParent.chapterId)
            }

            lastTotalPages = newParent.totalPages
            lastPageSpacing = newParent.pageSpacing
            lastLayoutRevision = newParent.layoutRevision
            lastPageRenderRevision = newParent.pageRenderRevision

            if scrollView.bounds.width > 0, scrollView.bounds.height > 0 {
                let needsLayout = chapterChanged
                    || countChanged
                    || spacingChanged
                    || layoutChanged
                    || pageFrames.count != newParent.totalPages
                if needsLayout {
                    let shouldPreserveAnchor = !chapterChanged && !countChanged && !pageFrames.isEmpty
                    let shouldDeferLayout = (scrollView.isZooming || scrollView.isDecelerating)
                        && !chapterChanged
                        && !countChanged
                        && !pageFrames.isEmpty
                    if shouldDeferLayout {
                        hasPendingDeferredLayout = true
                        pendingDeferredLayoutPreservesAnchor = pendingDeferredLayoutPreservesAnchor && shouldPreserveAnchor
                    } else {
                        hasPendingDeferredLayout = false
                        pendingDeferredLayoutPreservesAnchor = true
                        recomputeLayout(scrollView: scrollView, preserveViewportAnchor: shouldPreserveAnchor)
                    }
                }

                applyInitialResumeIfNeeded(scrollView: scrollView)

                if newParent.jumpRequestToken != lastHandledJumpToken {
                    lastHandledJumpToken = newParent.jumpRequestToken
                    if hasPendingDeferredLayout, !scrollView.isZooming {
                        hasPendingDeferredLayout = false
                        pendingDeferredLayoutPreservesAnchor = true
                        recomputeLayout(scrollView: scrollView, preserveViewportAnchor: false)
                    }
                    scrollToPage(newParent.jumpTargetPageIndex, in: scrollView, animated: false)
                }

                updateVisibleCells(in: scrollView, reportCurrentPage: false)
            }

            syncAutoScrollState()
        }

        func teardown() {
            stopDisplayLink()
            hasPendingDeferredLayout = false
            pendingDeferredLayoutPreservesAnchor = true
            parent.viewModel.updateMountedPageRange(nil)
            for cell in activeCells.values {
                cell.prepareForReuse()
                cell.removeFromSuperview()
            }
            activeCells.removeAll()
            recycledCells.removeAll()
            requestedLoadIndices.removeAll()
        }

        // MARK: - Layout & Virtualization

        private func resetForNewChapter(scrollView: VerticalStripScrollView, newChapterId: String) {
            lastChapterId = newChapterId
            appliedResumeForChapterId = nil
            lastReportedPageIndex = -1
            hasPendingDeferredLayout = false
            pendingDeferredLayoutPreservesAnchor = true
            isPullNextArmed = false
            hasTriggeredNextChapterForChapter = false
            footerView.setPullArmed(false)
            requestedLoadIndices.removeAll()
            parent.viewModel.updateMountedPageRange(nil)

            for cell in activeCells.values {
                cell.prepareForReuse()
                cell.removeFromSuperview()
                recycledCells.append(cell)
            }
            activeCells.removeAll()
            pageFrames.removeAll()

            isApplyingProgrammaticScroll = true
            if abs(scrollView.zoomScale - scrollView.minimumZoomScale) > 0.001 {
                scrollView.setZoomScale(scrollView.minimumZoomScale, animated: false)
            }
            scrollView.contentOffset = .zero
            isApplyingProgrammaticScroll = false
        }

        private func handleBoundsDidChange() {
            guard let scrollView, scrollView.bounds.width > 0, scrollView.bounds.height > 0 else {
                return
            }
            let widthChanged = abs(scrollView.bounds.width - lastViewportWidth) > 0.5
            if !widthChanged, scrollView.isZooming, !pageFrames.isEmpty {
                hasPendingDeferredLayout = true
                return
            }
            if widthChanged, abs(scrollView.zoomScale - scrollView.minimumZoomScale) > 0.001 {
                isApplyingProgrammaticScroll = true
                scrollView.setZoomScale(scrollView.minimumZoomScale, animated: false)
                isApplyingProgrammaticScroll = false
            }

            let anchorPage = lastReportedPageIndex >= 0 ? lastReportedPageIndex : parent.viewModel.currentPageIndex
            hasPendingDeferredLayout = false
            pendingDeferredLayoutPreservesAnchor = true
            recomputeLayout(scrollView: scrollView, preserveViewportAnchor: !widthChanged && !pageFrames.isEmpty)

            if widthChanged, parent.totalPages > 0, appliedResumeForChapterId == parent.chapterId {
                scrollToPage(anchorPage, in: scrollView, animated: false)
            } else {
                applyInitialResumeIfNeeded(scrollView: scrollView)
            }
            updateVisibleCells(in: scrollView, reportCurrentPage: false)
        }

        private func flushDeferredLayoutIfNeeded(
            in scrollView: VerticalStripScrollView,
            ignoreZoomingFlag: Bool = false,
            ignoreDeceleratingFlag: Bool = false
        ) {
            guard hasPendingDeferredLayout else { return }
            if !ignoreZoomingFlag, scrollView.isZooming { return }
            if !ignoreDeceleratingFlag, scrollView.isDecelerating { return }

            let preserveAnchor = pendingDeferredLayoutPreservesAnchor
            hasPendingDeferredLayout = false
            pendingDeferredLayoutPreservesAnchor = true
            recomputeLayout(scrollView: scrollView, preserveViewportAnchor: preserveAnchor)
            updateVisibleCells(in: scrollView, reportCurrentPage: false)
        }

        private func recomputeLayout(scrollView: VerticalStripScrollView, preserveViewportAnchor: Bool) {
            let viewportWidth = scrollView.bounds.width
            let viewportHeight = scrollView.bounds.height
            guard viewportWidth > 0, viewportHeight > 0 else { return }
            lastViewportWidth = viewportWidth

            let total = parent.totalPages
            guard total > 0 else {
                pageFrames = []
                parent.viewModel.updateMountedPageRange(nil)
                return
            }

            let scale = max(scrollView.zoomScale, 0.001)
            let visibleTopUnscaled = scrollView.contentOffset.y / scale
            let oldFrames = pageFrames

            var anchorIndex: Int?
            if preserveViewportAnchor, oldFrames.count == total, scrollView.contentOffset.y > 0.5 {
                anchorIndex = oldFrames.firstIndex { $0.maxY > visibleTopUnscaled + 1.0 }
            }

            var newFrames: [CGRect] = []
            newFrames.reserveCapacity(total)
            var cursorY: CGFloat = 0
            let spacing = max(0, parent.pageSpacing)

            for idx in 0..<total {
                let rawRatio = parent.viewModel.aspectRatio(for: idx)
                let clampedRatio = min(max(rawRatio, 0.2), 5.0)
                let height = max(48, (viewportWidth / clampedRatio).rounded(.toNearestOrAwayFromZero))
                newFrames.append(CGRect(x: 0, y: cursorY, width: viewportWidth, height: height))
                cursorY += height
                if idx + 1 < total {
                    cursorY += spacing
                }
            }

            let footerFrame = CGRect(
                x: 0,
                y: cursorY + Self.footerTopPadding,
                width: viewportWidth,
                height: Self.footerHeight
            )
            let bottomSafePad = max(scrollView.safeAreaInsets.bottom, 24)
            let totalContentHeight = max(footerFrame.maxY + bottomSafePad, viewportHeight)

            let targetBounds = CGRect(
                origin: .zero,
                size: CGSize(width: viewportWidth, height: totalContentHeight)
            )
            let targetContentSize = CGSize(
                width: viewportWidth * scale,
                height: totalContentHeight * scale
            )
            let targetCenter = CGPoint(
                x: max(viewportWidth * scale / 2.0, viewportWidth / 2.0),
                y: totalContentHeight * scale / 2.0
            )

            let framesUnchanged = (newFrames == oldFrames)
            let geometryUnchanged = framesUnchanged
                && abs(scrollView.contentContainerView.bounds.width - targetBounds.width) < 0.5
                && abs(scrollView.contentContainerView.bounds.height - targetBounds.height) < 0.5
                && abs(scrollView.contentContainerView.center.x - targetCenter.x) < 0.5
                && abs(scrollView.contentContainerView.center.y - targetCenter.y) < 0.5
                && abs(scrollView.contentSize.width - targetContentSize.width) < 0.5
                && abs(scrollView.contentSize.height - targetContentSize.height) < 0.5
                && footerView.frame == footerFrame

            if geometryUnchanged {
                return
            }

            pageFrames = newFrames

            if scrollView.contentContainerView.bounds != targetBounds {
                scrollView.contentContainerView.bounds = targetBounds
            }
            if abs(scrollView.contentContainerView.center.x - targetCenter.x) >= 0.5
                || abs(scrollView.contentContainerView.center.y - targetCenter.y) >= 0.5 {
                scrollView.contentContainerView.center = targetCenter
            }
            if abs(scrollView.contentSize.width - targetContentSize.width) >= 0.5
                || abs(scrollView.contentSize.height - targetContentSize.height) >= 0.5 {
                scrollView.contentSize = targetContentSize
            }
            if footerView.frame != footerFrame {
                footerView.frame = footerFrame
            }

            for (idx, cell) in activeCells where idx < newFrames.count {
                if cell.frame != newFrames[idx] {
                    cell.frame = newFrames[idx]
                }
            }

            if let anchorIndex,
               anchorIndex < oldFrames.count,
               anchorIndex < newFrames.count,
               !scrollView.isDecelerating {
                let deltaUnscaled = newFrames[anchorIndex].minY - oldFrames[anchorIndex].minY
                if abs(deltaUnscaled) > 0.5 {
                    let maxOffsetY = max(0, scrollView.contentSize.height - viewportHeight)
                    let adjustedY = min(max(0, scrollView.contentOffset.y + deltaUnscaled * scale), maxOffsetY)
                    isApplyingProgrammaticScroll = true
                    scrollView.contentOffset.y = adjustedY
                    isApplyingProgrammaticScroll = false
                }
            }
        }

        private func applyInitialResumeIfNeeded(scrollView: VerticalStripScrollView) {
            guard parent.totalPages > 0,
                  appliedResumeForChapterId != parent.chapterId,
                  !pageFrames.isEmpty else {
                return
            }

            appliedResumeForChapterId = parent.chapterId
            guard let resumePage = parent.initialResumePageIndex, resumePage > 0 else {
                return
            }

            scrollToPage(resumePage, in: scrollView, animated: false)
            let callback = parent.onInitialResumeApplied
            Task { @MainActor in
                callback()
            }
        }

        private func scrollToPage(_ pageIndex: Int, in scrollView: VerticalStripScrollView, animated: Bool) {
            guard !pageFrames.isEmpty else { return }
            let clamped = min(max(0, pageIndex), pageFrames.count - 1)
            let scale = max(scrollView.zoomScale, 0.001)
            let maxOffsetY = max(0, scrollView.contentSize.height - scrollView.bounds.height)
            let targetY = min(max(0, pageFrames[clamped].minY * scale), maxOffsetY)

            isApplyingProgrammaticScroll = true
            scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: targetY), animated: animated)
            isApplyingProgrammaticScroll = false
            lastReportedPageIndex = clamped
        }

        private func updateVisibleCells(in scrollView: VerticalStripScrollView, reportCurrentPage: Bool) {
            guard !pageFrames.isEmpty, scrollView.bounds.height > 0 else { return }

            let scale = max(scrollView.zoomScale, 0.001)
            let visibleMinY = scrollView.contentOffset.y / scale
            let visibleHeight = scrollView.bounds.height / scale
            let visibleMaxY = visibleMinY + visibleHeight

            let buffer = max(visibleHeight * 1.1, 600)
            let mountMinY = visibleMinY - buffer
            let mountMaxY = visibleMaxY + buffer

            let firstIdx = firstPageIndex(maxYGreaterThanOrEqualTo: mountMinY)
            let lastIdx = lastPageIndex(minYLessThanOrEqualTo: mountMaxY)

            let mountRange: ClosedRange<Int>? = (firstIdx <= lastIdx) ? (firstIdx...lastIdx) : nil
            parent.viewModel.updateMountedPageRange(mountRange)

            // Recycle offscreen cells
            let keysToRemove = activeCells.keys.filter { idx in
                guard let mountRange else { return true }
                return !mountRange.contains(idx)
            }
            for idx in keysToRemove {
                if let cell = activeCells.removeValue(forKey: idx) {
                    cell.prepareForReuse()
                    cell.removeFromSuperview()
                    recycledCells.append(cell)
                }
                requestedLoadIndices.remove(idx)
            }

            if let mountRange {
                for idx in mountRange {
                    let cell: VerticalPageCellView
                    if let existing = activeCells[idx] {
                        cell = existing
                    } else {
                        cell = dequeueCell()
                        cell.onRetry = { [weak self] pageIdx in
                            self?.requestedLoadIndices.remove(pageIdx)
                            self?.parent.onRetryPage(pageIdx)
                        }
                        cell.onCycleCDN = { [weak self] in
                            self?.parent.onCycleImageDomain()
                        }
                        scrollView.contentContainerView.insertSubview(cell, belowSubview: footerView)
                        activeCells[idx] = cell
                    }

                    if cell.frame != pageFrames[idx] {
                        cell.frame = pageFrames[idx]
                    }
                    let state = parent.viewModel.pageState(for: idx)
                    cell.configure(
                        index: idx,
                        state: state,
                        isOfflineChapter: parent.isOfflineChapter
                    )

                    if case .idle = state {
                        if requestedLoadIndices.insert(idx).inserted {
                            let requestLoad = parent.onRequestLoadPage
                            Task { @MainActor in
                                requestLoad(idx)
                            }
                        }
                    } else {
                        requestedLoadIndices.remove(idx)
                    }
                }
            }

            if reportCurrentPage, !isApplyingProgrammaticScroll {
                let referenceY = visibleMinY + min(visibleHeight * 0.22, 160)
                let currentIdx = pageIndex(atUnscaledY: referenceY)
                if currentIdx != lastReportedPageIndex {
                    lastReportedPageIndex = currentIdx
                    let notify = parent.onCurrentPageChanged
                    Task { @MainActor in
                        notify(currentIdx)
                    }
                }
            }
        }

        private func dequeueCell() -> VerticalPageCellView {
            if let recycled = recycledCells.popLast() {
                return recycled
            }
            return VerticalPageCellView(frame: .zero)
        }

        private func firstPageIndex(maxYGreaterThanOrEqualTo targetY: CGFloat) -> Int {
            var low = 0
            var high = pageFrames.count
            while low < high {
                let mid = (low + high) / 2
                if pageFrames[mid].maxY < targetY {
                    low = mid + 1
                } else {
                    high = mid
                }
            }
            return min(low, pageFrames.count - 1)
        }

        private func lastPageIndex(minYLessThanOrEqualTo targetY: CGFloat) -> Int {
            var low = 0
            var high = pageFrames.count
            while low < high {
                let mid = (low + high) / 2
                if pageFrames[mid].minY <= targetY {
                    low = mid + 1
                } else {
                    high = mid
                }
            }
            return max(0, low - 1)
        }

        private func pageIndex(atUnscaledY y: CGFloat) -> Int {
            guard !pageFrames.isEmpty else { return 0 }
            if y <= pageFrames[0].maxY {
                return 0
            }
            let last = pageFrames.count - 1
            if y >= pageFrames[last].minY {
                return last
            }
            var low = 0
            var high = last
            while low < high {
                let mid = (low + high) / 2
                if pageFrames[mid].maxY < y {
                    low = mid + 1
                } else {
                    high = mid
                }
            }
            return min(max(0, low), last)
        }

        // MARK: - Auto-Scroll (CADisplayLink)

        private func syncAutoScrollState() {
            let shouldRun = parent.isAutoScrollActive && parent.autoScrollSpeed > 0 && parent.totalPages > 0
            if shouldRun {
                startDisplayLinkIfNeeded()
            } else {
                stopDisplayLink()
            }
        }

        private func startDisplayLinkIfNeeded() {
            guard displayLink == nil, scrollView?.window != nil else { return }
            let proxy = DisplayLinkProxy()
            proxy.coordinator = self
            let link = CADisplayLink(target: proxy, selector: #selector(DisplayLinkProxy.handleTick(_:)))
            link.add(to: .main, forMode: .common)
            displayLinkProxy = proxy
            displayLink = link
            lastDisplayLinkTimestamp = 0
        }

        func stopDisplayLink() {
            displayLink?.invalidate()
            displayLink = nil
            displayLinkProxy = nil
            lastDisplayLinkTimestamp = 0
        }

        fileprivate func stepAutoScroll(_ link: CADisplayLink) {
            guard let scrollView,
                  parent.isAutoScrollActive,
                  parent.autoScrollSpeed > 0 else {
                stopDisplayLink()
                return
            }

            if scrollView.isDragging || scrollView.isTracking || scrollView.isZooming {
                interruptAutoScroll()
                return
            }

            if lastDisplayLinkTimestamp == 0 {
                lastDisplayLinkTimestamp = link.timestamp
                return
            }

            let dt = min(max(link.timestamp - lastDisplayLinkTimestamp, 0), 0.1)
            lastDisplayLinkTimestamp = link.timestamp

            let maxOffsetY = max(0, scrollView.contentSize.height - scrollView.bounds.height)
            let nextY = scrollView.contentOffset.y + CGFloat(parent.autoScrollSpeed) * CGFloat(dt)

            if nextY >= maxOffsetY - 0.5 {
                scrollView.contentOffset.y = maxOffsetY
                interruptAutoScroll()
            } else {
                scrollView.contentOffset.y = nextY
            }
        }

        private func handleUserTouchDown() {
            if parent.isAutoScrollActive || displayLink != nil {
                interruptAutoScroll()
            }
        }

        private func interruptAutoScroll() {
            let wasRunning = displayLink != nil || parent.isAutoScrollActive
            stopDisplayLink()
            guard wasRunning else { return }
            let notify = parent.onAutoScrollInterrupted
            Task { @MainActor in
                notify()
            }
        }

        // MARK: - UIScrollViewDelegate

        private func canArmPullNextChapter(in scrollView: UIScrollView) -> Bool {
            scrollView.zoomScale <= scrollView.minimumZoomScale + 0.05 && !scrollView.isZooming
        }

        private func disarmPullNextChapter() {
            if isPullNextArmed {
                isPullNextArmed = false
                footerView.setPullArmed(false)
            }
        }

        public func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            (scrollView as? VerticalStripScrollView)?.contentContainerView
        }

        public func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            if parent.isAutoScrollActive || displayLink != nil {
                interruptAutoScroll()
            }
        }

        public func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) {
            disarmPullNextChapter()
            if parent.isAutoScrollActive || displayLink != nil {
                interruptAutoScroll()
            }
        }

        public func scrollViewDidScroll(_ scrollView: UIScrollView) {
            guard let stripScrollView = scrollView as? VerticalStripScrollView else { return }
            updateVisibleCells(in: stripScrollView, reportCurrentPage: true)

            if parent.hasNextChapter,
               !hasTriggeredNextChapterForChapter,
               canArmPullNextChapter(in: scrollView) {
                if scrollView.isDragging {
                    let maxOffsetY = max(0, scrollView.contentSize.height - scrollView.bounds.height)
                    let overscroll = scrollView.contentOffset.y - maxOffsetY
                    let armed = overscroll >= Self.pullNextThreshold
                    if armed != isPullNextArmed {
                        isPullNextArmed = armed
                        footerView.setPullArmed(armed)
                        if armed {
                            let generator = UIImpactFeedbackGenerator(style: .medium)
                            generator.impactOccurred()
                        }
                    }
                }
            } else {
                disarmPullNextChapter()
            }
        }

        public func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if isPullNextArmed,
               parent.hasNextChapter,
               !hasTriggeredNextChapterForChapter,
               canArmPullNextChapter(in: scrollView) {
                isPullNextArmed = false
                hasTriggeredNextChapterForChapter = true
                footerView.setPullArmed(false)
                stopDisplayLink()
                parent.onTriggerNextChapter()
            } else {
                disarmPullNextChapter()
            }
            if !decelerate, let stripScrollView = scrollView as? VerticalStripScrollView {
                flushDeferredLayoutIfNeeded(in: stripScrollView)
            }
        }

        public func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            if let stripScrollView = scrollView as? VerticalStripScrollView {
                flushDeferredLayoutIfNeeded(in: stripScrollView, ignoreDeceleratingFlag: true)
            }
        }

        public func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
            if let stripScrollView = scrollView as? VerticalStripScrollView {
                flushDeferredLayoutIfNeeded(in: stripScrollView)
            }
        }

        public func scrollViewDidZoom(_ scrollView: UIScrollView) {
            guard let stripScrollView = scrollView as? VerticalStripScrollView else { return }
            if !canArmPullNextChapter(in: scrollView) {
                disarmPullNextChapter()
            }
            stripScrollView.contentContainerView.center.x = max(
                scrollView.contentSize.width / 2.0,
                scrollView.bounds.width / 2.0
            )
            updateVisibleCells(in: stripScrollView, reportCurrentPage: false)
        }

        public func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
            if let stripScrollView = scrollView as? VerticalStripScrollView {
                stripScrollView.contentContainerView.center.x = max(
                    scrollView.contentSize.width / 2.0,
                    scrollView.bounds.width / 2.0
                )
                flushDeferredLayoutIfNeeded(in: stripScrollView, ignoreZoomingFlag: true)
            }
            if scale < 1.03, abs(scale - 1.0) > 0.001 {
                scrollView.setZoomScale(1.0, animated: true)
            }
        }

        // MARK: - Gestures

        public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            var current = touch.view
            while let view = current {
                if view is UIControl {
                    return false
                }
                current = view.superview
            }
            return true
        }

        @objc private func handleSingleTap(_ recognizer: UITapGestureRecognizer) {
            guard let scrollView, scrollView.bounds.width > 0 else {
                parent.onToggleHUD()
                return
            }

            if parent.isAutoScrollActive || displayLink != nil {
                interruptAutoScroll()
            }

            let location = recognizer.location(in: scrollView)
            let visualX = location.x - scrollView.contentOffset.x
            let normalizedX = min(max(visualX / scrollView.bounds.width, 0.0), 1.0)

            let action = JMReaderPreferences.resolveTapZone(
                normalizedX: normalizedX,
                isRTL: false,
                isTapZoneEnabled: parent.isTapZoneEnabled
            )

            switch action {
            case .toggleHUD:
                parent.onToggleHUD()

            case .previousPage:
                let step = scrollView.bounds.height * 0.75
                let targetY = max(0, scrollView.contentOffset.y - step)
                scrollView.setContentOffset(
                    CGPoint(x: scrollView.contentOffset.x, y: targetY),
                    animated: true
                )

            case .nextPage:
                let step = scrollView.bounds.height * 0.75
                let maxOffsetY = max(0, scrollView.contentSize.height - scrollView.bounds.height)
                let targetY = min(maxOffsetY, scrollView.contentOffset.y + step)
                scrollView.setContentOffset(
                    CGPoint(x: scrollView.contentOffset.x, y: targetY),
                    animated: true
                )
            }
        }

        @objc private func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
            guard let scrollView else { return }

            if parent.isAutoScrollActive || displayLink != nil {
                interruptAutoScroll()
            }

            if scrollView.zoomScale > scrollView.minimumZoomScale + 0.05 {
                scrollView.setZoomScale(scrollView.minimumZoomScale, animated: true)
                return
            }

            let targetScale = min(2.0, scrollView.maximumZoomScale)
            let boundsSize = scrollView.bounds.size
            let containerSize = scrollView.contentContainerView.bounds.size
            guard boundsSize.width > 0, boundsSize.height > 0, containerSize.width > 0, containerSize.height > 0 else {
                return
            }

            let tapInContainer = recognizer.location(in: scrollView.contentContainerView)
            let zoomWidth = boundsSize.width / targetScale
            let zoomHeight = boundsSize.height / targetScale
            let maxOriginX = max(0, containerSize.width - zoomWidth)
            let maxOriginY = max(0, containerSize.height - zoomHeight)
            let originX = min(max(0, tapInContainer.x - zoomWidth / 2.0), maxOriginX)
            let originY = min(max(0, tapInContainer.y - zoomHeight / 2.0), maxOriginY)

            let zoomRect = CGRect(x: originX, y: originY, width: zoomWidth, height: zoomHeight)
            scrollView.zoom(to: zoomRect, animated: true)
        }
    }
}
