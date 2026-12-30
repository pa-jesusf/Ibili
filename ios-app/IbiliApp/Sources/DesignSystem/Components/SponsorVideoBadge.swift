import SwiftUI

struct SponsorVideoBadge: UIViewRepresentable {
    let key: SponsorVideoKey

    func makeUIView(context: Context) -> SponsorVideoBadgeView { SponsorVideoBadgeView() }
    func updateUIView(_ view: SponsorVideoBadgeView, context: Context) { view.configure(key) }
    static func dismantleUIView(_ view: SponsorVideoBadgeView, coordinator: ()) { view.configure(nil) }
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: SponsorVideoBadgeView, context: Context) -> CGSize? {
        uiView.intrinsicContentSize
    }
}

final class SponsorVideoBadgeView: UIView {
    private let material = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterialDark))
    private let label = UILabel()
    private var key: SponsorVideoKey?
    private var task: Task<Void, Never>?
    private var enabled = true
    private var sourceKey = ""

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        clipsToBounds = true
        layer.cornerRadius = 9
        layer.cornerCurve = .continuous
        label.font = .systemFont(ofSize: 10, weight: .semibold)
        label.textColor = .white
        label.textAlignment = .center
        material.contentView.backgroundColor = IbiliTheme.accentUIColor.withAlphaComponent(0.22)
        addSubview(material)
        material.contentView.addSubview(label)
        NotificationCenter.default.addObserver(self, selector: #selector(settingsChanged),
                                               name: UserDefaults.didChangeNotification, object: nil)
        isHidden = true
        accessibilityLabel = "社区整条视频标记"
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    deinit { task?.cancel(); NotificationCenter.default.removeObserver(self) }

    override var intrinsicContentSize: CGSize { CGSize(width: 66, height: 22) }
    override func layoutSubviews() {
        super.layoutSubviews()
        material.frame = bounds
        label.frame = bounds.insetBy(dx: 5, dy: 0)
    }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { task?.cancel(); task = nil } else { load() }
    }
    func configure(_ key: SponsorVideoKey?) {
        guard self.key != key else { return }
        task?.cancel(); task = nil
        self.key = key
        show(nil)
        load()
    }
    @objc private func settingsChanged() {
        let configuration = AppSettings.shared.sponsorConfiguration
        let newValue = configuration.enabled
        let newKey = configuration.sourceServers.joined(separator: "\n")
        guard enabled != newValue || sourceKey != newKey else { return }
        enabled = newValue
        sourceKey = newKey
        task?.cancel(); task = nil
        show(nil)
        load()
    }
    private func load() {
        let configuration = AppSettings.shared.sponsorConfiguration
        sourceKey = configuration.sourceServers.joined(separator: "\n")
        enabled = configuration.enabled
        guard window != nil, enabled, task == nil,
              let key, key.hasValidBVID else { return }
        let repo = SponsorBlockRepository.forServers(configuration.sourceServers)
        task = Task { [weak self] in
            // Recycled cards that fly past the viewport need no lookup.
            do { try await Task.sleep(nanoseconds: 180_000_000) } catch { return }
            let category = await repo.label(for: key)
            guard !Task.isCancelled, let self, self.key == key, self.enabled else { return }
            self.task = nil
            self.show(category)
        }
    }
    private func show(_ value: SponsorCategory?) {
        label.text = value == .sponsor ? "商业推广" : "自我推广"
        isHidden = value == nil
        accessibilityLabel = value.map { "社区标记：\($0 == .sponsor ? "整条视频为商业推广" : "整条视频为自我推广")" }
    }
}
