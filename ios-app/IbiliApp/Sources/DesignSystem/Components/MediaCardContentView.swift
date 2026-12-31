import UIKit

final class MediaCardContentView: UIView {
    private let coverImageView = UIImageView()
    private let backdropImageView = UIImageView()
    private let durationBadge = MediaCardDurationLabel()
    private var pendingCoverFade: CAGradientLayer?
    private let titleLabel = UILabel()
    private let authorIcon = UIImageView()
    private let authorLabel = UILabel()
    private let metaLabel = UILabel()
    private let publicationMetaLabel = UILabel()
    private let menuButton = UIButton(type: .system)
    private let liveBadge = UILabel()
    private let sponsorBadge = SponsorVideoBadgeView()
    private let summaryLabel = UILabel()
    private let secondaryMetaLabel = UILabel()
    private var imageTask: Task<Void, Never>?
    private var representedRequest: ImageRequestKey?
    private var representedBackdrop: ExtendedCoverBackdrop.Configuration?
    private var model: MediaCardRenderModel?
    private var configuredWidth: CGFloat = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = true
        backgroundColor = IbiliTheme.surfaceUIColor
        layer.cornerCurve = .continuous
        layer.masksToBounds = true
        layer.borderWidth = 1 / UIScreen.main.scale

        coverImageView.contentMode = .scaleAspectFit
        coverImageView.clipsToBounds = true
        coverImageView.backgroundColor = .tertiarySystemFill
        coverImageView.isOpaque = true
        backdropImageView.contentMode = .scaleToFill
        backdropImageView.clipsToBounds = true

        titleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        titleLabel.textColor = .label
        titleLabel.numberOfLines = 2
        titleLabel.lineBreakMode = .byTruncatingTail

        authorIcon.image = UIImage(systemName: "person.crop.circle")
        authorIcon.contentMode = .scaleAspectFit
        authorLabel.font = .preferredFont(forTextStyle: .caption1)
        authorLabel.numberOfLines = 1
        authorLabel.lineBreakMode = .byTruncatingTail

        metaLabel.font = .preferredFont(forTextStyle: .caption2)
        metaLabel.textColor = IbiliTheme.cardMetadataUIColor
        metaLabel.numberOfLines = 1
        metaLabel.lineBreakMode = .byTruncatingTail
        metaLabel.adjustsFontSizeToFitWidth = true
        metaLabel.minimumScaleFactor = 0.9
        publicationMetaLabel.font = .preferredFont(forTextStyle: .caption2)
        publicationMetaLabel.textColor = IbiliTheme.cardMetadataUIColor
        publicationMetaLabel.numberOfLines = 1
        publicationMetaLabel.lineBreakMode = .byTruncatingTail
        durationBadge.backgroundColor = .clear
        durationBadge.textColor = IbiliTheme.cardMetadataUIColor
        durationBadge.adjustsFontSizeToFitWidth = true
        durationBadge.minimumScaleFactor = 0.85

        VideoCardOverflowMenuBuilder.configureButton(menuButton)
        liveBadge.text = "LIVE"
        liveBadge.font = .systemFont(ofSize: 10, weight: .bold)
        liveBadge.textColor = .white
        liveBadge.textAlignment = .center
        liveBadge.backgroundColor = IbiliTheme.accentUIColor
        liveBadge.layer.cornerRadius = 10
        liveBadge.clipsToBounds = true
        summaryLabel.font = .preferredFont(forTextStyle: .caption1)
        summaryLabel.textColor = IbiliTheme.cardMetadataUIColor
        summaryLabel.numberOfLines = 2
        secondaryMetaLabel.font = .preferredFont(forTextStyle: .caption2)
        secondaryMetaLabel.textColor = IbiliTheme.cardMetadataUIColor

        [coverImageView, backdropImageView, durationBadge, titleLabel, authorIcon, authorLabel, metaLabel, publicationMetaLabel, menuButton, liveBadge, summaryLabel, secondaryMetaLabel].forEach {
            addSubview($0)
        }
        updateSurfaceAppearance()
        addSubview(sponsorBadge)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit { imageTask?.cancel() }

    func reset() {
        sponsorBadge.configure(nil)
        imageTask?.cancel()
        imageTask = nil
        representedRequest = nil
        representedBackdrop = nil
        coverImageView.image = nil
        backdropImageView.image = nil
        pendingCoverFade?.isHidden = true
        menuButton.menu = nil
        model = nil
        configuredWidth = 0
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let model else { return }
        let width = bounds.width
        let layout = Self.layout(width: width, model: model)
        layer.cornerRadius = layout.cornerRadius
        coverImageView.frame = layout.coverFrame
        liveBadge.frame = CGRect(x: 8, y: 8, width: 40, height: 20)
        sponsorBadge.frame = CGRect(x: 8, y: 8, width: 66, height: 22)
        backdropImageView.frame = layout.extendedBackdropFrame
        if let fade = pendingCoverFade {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            fade.frame = layout.coverTransitionFrame
            CATransaction.commit()
        }

        durationBadge.sizeToFit()
        let durationWidth = min(durationBadge.bounds.width, layout.durationAvailableWidth)
        durationBadge.frame = CGRect(x: width - layout.durationTrailingInset - durationWidth,
                                     y: layout.durationY, width: durationWidth, height: 22)

        titleLabel.font = .systemFont(ofSize: layout.titleFontSize, weight: .semibold)
        titleLabel.frame = layout.titleFrame
        summaryLabel.frame = layout.summaryFrame
        secondaryMetaLabel.frame = layout.secondaryMetadataFrame
        publicationMetaLabel.numberOfLines = layout.publicationMetadataLines
        publicationMetaLabel.frame = layout.pubdateFrame

        if model.meta.showAuthor {
            let iconSize: CGFloat = 13
            authorIcon.frame = CGRect(x: layout.horizontalInset, y: layout.authorFrame.minY + 1,
                                      width: iconSize, height: iconSize)
            authorLabel.frame = layout.authorFrame
        } else {
            authorIcon.frame = .zero
            authorLabel.frame = .zero
        }

        if !metaLabel.isHidden {
            metaLabel.numberOfLines = layout.metadataLines
            metaLabel.frame = layout.metadataFrame
            if !durationBadge.isHidden, !layout.durationUsesSeparateLine {
                metaLabel.frame.size.width = max(1, durationBadge.frame.minX - 6 - metaLabel.frame.minX)
            }
        } else {
            metaLabel.frame = .zero
        }
        let menuHitSize = VideoCardOverflowButtonMetrics.hitSize
        let menuCenterInset = VideoCardOverflowButtonMetrics.cardEdgeInset + menuHitSize / 2
        menuButton.bounds = CGRect(x: 0, y: 0, width: menuHitSize, height: menuHitSize)
        menuButton.center = CGPoint(
            x: width - menuCenterInset,
            y: bounds.height - menuCenterInset
        )
    }

    func configure(
        model: MediaCardRenderModel,
        targetWidth: CGFloat,
        menu: UIMenu? = nil
    ) {
        menuButton.menu = menu
        menuButton.isHidden = menu == nil
        isUserInteractionEnabled = menu != nil
        guard self.model != model || configuredWidth != targetWidth else { return }
        self.model = model
        sponsorBadge.configure(SponsorVideoKey(bvid: model.identity.bvid, cid: model.identity.cid))
        configuredWidth = targetWidth
        titleLabel.text = model.title
        authorLabel.text = model.author
        updateSurfaceAppearance()
        authorIcon.isHidden = !model.meta.showAuthor
        authorLabel.isHidden = !model.meta.showAuthor

        durationBadge.isHidden = !model.meta.showDuration || model.durationSec <= 0
        durationBadge.text = BiliFormat.duration(model.durationSec)
        metaLabel.isHidden = !Self.showsMetadata(model)
        liveBadge.isHidden = model.liveInfo == nil
        coverImageView.isHidden = model.articleInfo != nil && model.cover.isEmpty
        publicationMetaLabel.isHidden = publicationMetaLabel.attributedText?.length == 0
        summaryLabel.text = model.articleInfo?.description
        summaryLabel.isHidden = model.articleInfo?.description.isEmpty != false
        secondaryMetaLabel.text = model.articleInfo.map { article in
            [article.categoryName, BiliFormat.relativeDate(model.pubdate)].filter { !$0.isEmpty }.joined(separator: " · ")
        }
        secondaryMetaLabel.isHidden = model.articleInfo == nil

        accessibilityLabel = [model.title, model.author].filter { !$0.isEmpty }.joined(separator: "，")
        accessibilityTraits = .button
        loadImage(model.cover, targetWidth: targetWidth, quality: model.imageQuality)
        setNeedsLayout()
    }

    static func preferredHeight(width: CGFloat, meta: FeedCardMetaConfig) -> CGFloat {
        MediaCardLayout(width: width, showsAuthor: meta.showAuthor,
                        showsMetadata: meta.showPlay || (!meta.statOnPublicationRow && meta.stat != .none),
                        coverAspectRatio: meta.coverAspectRatio, showsDuration: meta.showDuration,
                        showsPubdate: meta.showPubdate,
                        showsStatWithPubdate: meta.statOnPublicationRow && meta.stat != .none,
                        compactMetadataLines: metadataLines(meta), playbackOnCover: meta.playbackOnCover).height
    }

    static func preferredHeight(width: CGFloat, model: MediaCardRenderModel) -> CGFloat {
        layout(width: width, model: model).height
    }

    private static func layout(width: CGFloat, model: MediaCardRenderModel) -> MediaCardLayout {
        MediaCardLayout(width: width, showsAuthor: model.meta.showAuthor,
                        showsMetadata: model.liveInfo != nil || showsMetadata(model),
                        coverAspectRatio: model.meta.coverAspectRatio, showsDuration: model.meta.showDuration,
                        showsOverflowMenu: model.liveInfo == nil && model.articleInfo == nil,
                        showsCover: model.articleInfo == nil || !model.cover.isEmpty,
                        showsSummary: model.articleInfo?.description.isEmpty == false,
                        showsSecondaryMetadata: model.articleInfo != nil,
                        showsPubdate: model.articleInfo == nil && model.meta.showPubdate,
                        showsStatWithPubdate: model.meta.statOnPublicationRow && model.meta.stat != .none,
                        compactMetadataLines: model.articleInfo != nil ? 3 : metadataLines(model.meta),
                        playbackOnCover: model.meta.playbackOnCover)
    }

    private static func metadataLines(_ meta: FeedCardMetaConfig) -> Int {
        meta.statOnPublicationRow ? 1 : max(2, (meta.showPlay ? 1 : 0) + (meta.stat != .none ? 1 : 0))
    }

    private static func showsMetadata(_ model: MediaCardRenderModel) -> Bool {
        if let live = model.liveInfo { return !live.watchedLabel.isEmpty || !live.areaName.isEmpty }
        if model.articleInfo != nil { return true }
        return model.meta.showPlay || (!model.meta.statOnPublicationRow && model.meta.stat != .none)
    }

    private static func metaText(_ model: MediaCardRenderModel, font: UIFont,
                                 traits: UITraitCollection, compact: Bool, publicationRow: Bool = false,
                                 ink: UIColor = IbiliTheme.cardMetadataUIColor) -> NSAttributedString {
        let text = NSMutableAttributedString()
        let color = ink.resolvedColor(with: traits)
        func append(_ value: String, symbol: String? = nil) {
            if text.length > 0 { text.append(NSAttributedString(string: compact ? "\n" : "  ·  ")) }
            if let symbol {
                let attachment = NSTextAttachment()
                attachment.image = UIImage(systemName: symbol)?.withTintColor(color, renderingMode: .alwaysOriginal)
                attachment.bounds = CGRect(x: 0, y: -1, width: 10, height: 10)
                text.append(NSAttributedString(attachment: attachment))
                text.append(NSAttributedString(string: " "))
            }
            text.append(NSAttributedString(string: value))
        }
        if publicationRow {
            if model.liveInfo == nil, model.articleInfo == nil, model.meta.showPubdate, model.pubdate > 0 {
                append(BiliFormat.relativeDate(model.pubdate))
            }
        } else if let live = model.liveInfo {
            if !live.watchedLabel.isEmpty { append(live.watchedLabel, symbol: "eye") }
            if !live.areaName.isEmpty { append(live.areaName) }
        } else if model.articleInfo != nil {
            append(BiliFormat.compactCount(model.play), symbol: "eye")
            append(BiliFormat.compactCount(model.danmaku), symbol: "bubble.left")
            append(BiliFormat.compactCount(model.like), symbol: "hand.thumbsup")
        } else {
            if model.meta.showPlay {
                append(BiliFormat.compactCount(model.play), symbol: "play.fill")
            }
        }
        if model.liveInfo == nil, model.articleInfo == nil, model.meta.statOnPublicationRow == publicationRow {
            switch model.meta.stat {
            case .none:
                break
            case .danmaku:
                append(BiliFormat.compactCount(model.danmaku), symbol: "text.bubble")
            case .like:
                append(BiliFormat.compactCount(model.like), symbol: "hand.thumbsup")
            }
        }
        text.addAttributes([.font: font, .foregroundColor: ink], range: NSRange(location: 0, length: text.length))
        return text
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection) {
            updateSurfaceAppearance()
            if let model, configuredWidth > 0 {
                loadImage(model.cover, targetWidth: configuredWidth, quality: model.imageQuality)
            }
        }
    }

    private func updateSurfaceAppearance() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let dark = traitCollection.userInterfaceStyle == .dark
        layer.borderColor = (dark ? UIColor.white.withAlphaComponent(0.12) : UIColor.black.withAlphaComponent(0.08)).cgColor
        CATransaction.commit()
        let authorColor = model?.isAuthorFollowed == true ? IbiliTheme.accentUIColor : IbiliTheme.cardMetadataUIColor
        authorLabel.textColor = authorColor
        authorIcon.tintColor = authorColor
        if let model {
            let layout = Self.layout(width: configuredWidth, model: model)
            let ink = layout.overlaysPlayback ? UIColor.label : IbiliTheme.cardMetadataUIColor
            durationBadge.textColor = ink
            durationBadge.textAlignment = layout.overlaysPlayback ? .right : .center
            metaLabel.attributedText = Self.metaText(model, font: metaLabel.font, traits: traitCollection,
                                                    compact: layout.metadataLines > 1, ink: ink)
            publicationMetaLabel.attributedText = Self.metaText(model, font: publicationMetaLabel.font, traits: traitCollection,
                                                               compact: configuredWidth < 150, publicationRow: true)
            updatePendingCoverFade(layout: layout)
        }
    }

    // Keep the text readable while the image pipeline prepares the blurred
    // extension off the main thread, including a cached cover on a reused cell.
    private func updatePendingCoverFade(layout: MediaCardLayout) {
        guard layout.overlaysPlayback else {
            pendingCoverFade?.removeFromSuperlayer()
            pendingCoverFade = nil
            return
        }
        let fade = pendingCoverFade ?? CAGradientLayer()
        if fade.superlayer == nil { coverImageView.layer.addSublayer(fade) }
        let color = panelColor
        fade.colors = [color.withAlphaComponent(0).cgColor, color.withAlphaComponent(0.56).cgColor,
                       color.withAlphaComponent(0.64).cgColor]
        fade.locations = [0, 0.46, 1]
        pendingCoverFade = fade
    }

    private var panelColor: UIColor {
        let surface = traitCollection.userInterfaceStyle == .dark ? IbiliTheme.backgroundUIColor : IbiliTheme.surfaceUIColor
        return surface.resolvedColor(with: traitCollection)
    }

    private func loadImage(_ rawURL: String, targetWidth: CGFloat, quality: Int?) {
        guard let model, targetWidth > 0 else { return }
        let layout = Self.layout(width: targetWidth, model: model)
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        panelColor.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        let configuration = layout.backdropConfiguration(red: red, green: green, blue: blue)
        let targetSize = CGSize(width: targetWidth, height: targetWidth / model.meta.coverAspectRatio)
        let resolved = BiliImageURL.resized(rawURL, pointSize: targetSize, quality: quality)
        guard !resolved.isEmpty, let url = URL(string: resolved) else {
            imageTask?.cancel()
            pendingCoverFade?.isHidden = true
            representedRequest = nil
            representedBackdrop = nil
            coverImageView.image = nil
            backdropImageView.image = nil
            return
        }
        let maxPixelDimension = ImagePipeline.displayPixelDimension(for: targetSize)
        let request = ImageRequestKey(url: url, maxPixelDimension: maxPixelDimension)
        if representedRequest == request, representedBackdrop == configuration,
           imageTask != nil || backdropImageView.image != nil { return }
        imageTask?.cancel()
        pendingCoverFade?.isHidden = false
        representedRequest = request
        representedBackdrop = configuration
        backdropImageView.image = nil
        coverImageView.image = ImageCache.shared.image(for: url, maxPixelDimension: maxPixelDimension)
        imageTask = Task { [weak self] in
            let image = await ImagePipeline.shared.image(for: url, maxPixelDimension: maxPixelDimension)
            guard !Task.isCancelled,
                  let self,
                  self.representedRequest == request, self.representedBackdrop == configuration else { return }
            self.coverImageView.image = image
            if let bitmap = image?.cgImage {
                let backdrop = try? await BlockingWorkQueue.images.run(priority: .utility) {
                    ExtendedCoverBackdrop.image(for: bitmap, cacheKey: request.cacheKey as String, configuration: configuration)
                }
                guard !Task.isCancelled, self.representedRequest == request,
                      self.representedBackdrop == configuration else { return }
                self.backdropImageView.image = backdrop.map { UIImage(cgImage: $0) }
                self.pendingCoverFade?.isHidden = backdrop != nil
            }
            self.imageTask = nil
        }
    }
}

private final class MediaCardDurationLabel: UILabel {
    override init(frame: CGRect) {
        super.init(frame: frame)
        font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        textAlignment = .center
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let base = super.sizeThatFits(size)
        return CGSize(width: base.width + (textAlignment == .right ? 0 : 12), height: 22)
    }

}
